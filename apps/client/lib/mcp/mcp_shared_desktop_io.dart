import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:cryptography/cryptography.dart' as cryptography;
import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;

import '../platform/native_coordination.dart';
import 'mcp_listener.dart';
import 'mcp_listener_io.dart' show startDesktopWindowListener;
import 'mcp_protocol.dart';
import 'mcp_shared_desktop.dart';
import 'mcp_token_store.dart';

bool get supported =>
    !Platform.environment.containsKey('FLUTTER_TEST') &&
    (Platform.isWindows || Platform.isLinux || Platform.isMacOS);

const _probeTimeout = Duration(milliseconds: 700);
const _operationTimeout = Duration(seconds: 135);
const _maxMembers = 32;
const _maxDescriptorBytes = 8192;
const _maxReplyBytes = 32 * 1024 * 1024;
final _cipher = cryptography.AesGcm.with256bits();
const _nonceLifetime = Duration(minutes: 1);
const _requestContext = 'atermius/mcp/window/request/v1';
final _idPattern = RegExp(r'^[0-9a-f]{16}$');
final _scopePattern = RegExp(r'^[0-9a-f]{64}$');
const _forwardedHeaders = {
  'mcp-session-id',
  'mcp-protocol-version',
  'mcp-method',
  'mcp-name',
};

Future<SharedDesktopMcpListener> start({
  required int port,
  required McpBind bind,
  required String token,
  required String scope,
  required McpRequestHandler handler,
  required McpWindowTargets Function(String? runId) targets,
  required McpDesktopSessions listSessions,
  required int Function() lastFocused,
  required void Function() onChanged,
}) async => await joinDesktopMcp(
  directory: Directory(p.join((await coordinationDirectory()).path, 'mcp-v1')),
  port: port,
  bind: bind,
  token: token,
  scope: scope,
  handler: handler,
  targets: targets,
  listSessions: listSessions,
  lastFocused: lastFocused,
  onChanged: onChanged,
);

@visibleForTesting
Future<SharedDesktopMcpListener> joinDesktopMcp({
  required Directory directory,
  required int port,
  required McpBind bind,
  required String token,
  required String scope,
  required McpRequestHandler handler,
  required McpWindowTargets Function(String? runId) targets,
  required McpDesktopSessions listSessions,
  required int Function() lastFocused,
  required void Function() onChanged,
  Duration interval = const Duration(milliseconds: 500),
}) async {
  await directory.create(recursive: true);
  if (await FileSystemEntity.type(directory.path, followLinks: false) !=
      FileSystemEntityType.directory) {
    throw StateError('MCP coordination directory is unavailable.');
  }
  if (!Platform.isWindows &&
      (await Process.run('chmod', ['700', directory.path])).exitCode != 0) {
    throw StateError('MCP coordination directory could not be secured.');
  }

  final member = _Member(
    directory,
    sha256.convert(utf8.encode(scope)).toString(),
    handler,
    targets,
    listSessions,
    lastFocused,
    onChanged,
    port,
    bind,
    token,
  );
  try {
    await member.join(interval);
    return member;
  } catch (_) {
    await member.close();
    rethrow;
  }
}

/// Only the process holding the advisory lock binds the configured address.
/// Every window exposes a separate authenticated loopback dispatcher so the
/// public listener can reach the window that actually owns a session.
class _Member implements SharedDesktopMcpListener {
  _Member(
    this.directory,
    this.scope,
    this.handler,
    this.targets,
    this.listSessions,
    this.lastFocused,
    this.onChanged,
    this._port,
    this._bind,
    this._token,
  );

  final Directory directory;
  final String scope;
  final McpRequestHandler handler;
  final McpWindowTargets Function(String?) targets;
  final McpDesktopSessions listSessions;
  final int Function() lastFocused;
  final VoidCallback onChanged;

  // POSIX releases a process's locks when it closes any handle to that file.
  static final _localLocks = <String>{};
  final String _key = newMcpToken();
  final String _id = sha256
      .convert(utf8.encode(newMcpToken()))
      .toString()
      .substring(0, 16);
  final _done = Completer<void>();
  final _received = <String, DateTime>{};
  // Window to window on loopback: never through the system's HTTP proxy
  // (http_proxy without a no_proxy for 127.0.0.1 would send the calls, and
  // each window's bearer, to the proxy).
  final _client = HttpClient()
    ..connectionTimeout = _probeTimeout
    ..findProxy = (_) => 'DIRECT';
  Timer? _timer;
  McpListener? _private, _public;

  /// What [_public] was bound with. [_port] and [_bind] are the saved
  /// settings a takeover would use, and can be ahead of it.
  int? _boundPort;
  McpBind? _boundBind;
  RandomAccessFile? _lock;
  _Peer? _owner;
  int _port;
  McpBind _bind;
  String _token;
  DateTime? _touchedAt;
  List<Uri> _endpoints = const [];
  Future<void>? _update;
  Future<void> _configQueue = Future.value();
  bool _closed = false;
  bool _joined = false;

  File get _record => File(p.join(directory.path, 'window-$_id.json'));
  File get _ownerRecord => File(p.join(directory.path, 'owner.json'));
  String get _lockPath => p.join(directory.absolute.path, 'owner.lock');
  _Peer get _self => _Peer(_id, scope, _private!.endpoint.port, _key);

  @override
  bool get ownsEndpoint => _lock != null;
  @override
  Uri get endpoint => _endpoints.first;
  @override
  List<Uri> get endpoints => _endpoints;
  @override
  bool get closed => _closed;
  @override
  Future<void> get done => _done.future;

  Future<void> join(Duration interval) async {
    _private = await startDesktopWindowListener(
      token: _transportToken(_key),
      handler: _handlePrivate,
    );
    await _write(_record, _self.toJson());
    final deadline = DateTime.now().add(const Duration(seconds: 4));
    do {
      await _refresh();
      if (_endpoints.isNotEmpty) break;
      await Future<void>.delayed(interval);
    } while (DateTime.now().isBefore(deadline));
    if (_endpoints.isEmpty) {
      throw StateError('The shared MCP listener is unavailable.');
    }
    _joined = true;
    _timer = Timer.periodic(interval, (_) {
      if (_closed || _update != null) return;
      final update = _refresh().catchError((Object _) {});
      _update = update;
      unawaited(update.whenComplete(() => _update = null));
    });
  }

  Future<void> _refresh() async {
    if (_closed) return;
    final now = DateTime.now();
    if (_touchedAt == null ||
        now.difference(_touchedAt!) >= const Duration(seconds: 2)) {
      try {
        if (!await _record.exists()) await _write(_record, _self.toJson());
        await _record.setLastModified(now);
        _touchedAt = now;
      } on FileSystemException {
        // A process exit can leave a stale registry entry; the next tick retries.
      }
    }
    if (ownsEndpoint) return;
    final previous = _endpoints;
    if (await _tryOwn()) {
      try {
        final port = _port == 0 && previous.isNotEmpty
            ? previous.first.port
            : _port;
        await _bindPublic(port, _bind);
        return;
      } catch (_) {
        await _release();
        if (!_joined) rethrow;
      }
    }
    final owner = await _read(_ownerRecord);
    final peer = owner == null ? null : _Peer.parse(owner);
    final urls = owner?['endpoints'];
    if (peer == null || urls is! List) return;
    final endpointList = urls
        .whereType<String>()
        .map(Uri.tryParse)
        .whereType<Uri>()
        .where(
          (uri) =>
              uri.scheme == 'http' &&
              InternetAddress.tryParse(uri.host) != null &&
              uri.path == '/mcp' &&
              !uri.hasQuery &&
              !uri.hasFragment &&
              uri.userInfo.isEmpty,
        )
        .toList(growable: false);
    if (endpointList.isEmpty) return;
    _owner = peer;
    _setEndpoints(endpointList);
  }

  Future<bool> _tryOwn() async {
    final path = _lockPath;
    if (!_localLocks.add(path)) return false;
    RandomAccessFile? file;
    try {
      final type = await FileSystemEntity.type(path, followLinks: false);
      if (type != FileSystemEntityType.notFound &&
          type != FileSystemEntityType.file) {
        return false;
      }
      file = await File(path).open(mode: FileMode.append);
      await file.lock(FileLock.exclusive);
      if (_closed) return false;
      _lock = file;
      return true;
    } on FileSystemException catch (error) {
      if (![11, 13, 33, 35].contains(error.osError?.errorCode)) rethrow;
      return false;
    } finally {
      if (_lock == null) {
        await file?.close();
        _localLocks.remove(path);
      }
    }
  }

  Future<void> _bindPublic(int port, McpBind bind) async {
    final listener = await startMcpListener(
      port: port,
      bind: bind,
      token: _token,
      handler: _route,
    );
    _public = listener;
    _boundPort = port == 0 ? listener.endpoint.port : port;
    _boundBind = bind;
    _owner = _self;
    final urls = listener is McpAddressedListener
        ? listener.endpoints
        : [listener.endpoint];
    try {
      await _write(_ownerRecord, {
        ..._self.toJson(),
        'endpoints': urls.map((uri) => uri.toString()).toList(),
      });
    } catch (_) {
      _public = null;
      await listener.close();
      rethrow;
    }
    _setEndpoints(urls);
    if (listener is McpObservableListener) {
      unawaited(
        listener.done
            .then((_) async {
              if (_closed || !identical(_public, listener)) return;
              _public = null;
              await _release();
            })
            .catchError((Object _) {}),
      );
    }
  }

  void _setEndpoints(List<Uri> endpoints) {
    if (listEquals(_endpoints, endpoints)) return;
    _endpoints = List.unmodifiable(endpoints);
    if (_joined && !_closed) onChanged();
  }

  Future<void> _write(File destination, Map<String, Object?> value) async {
    final temporary = await directory.createTemp('.mcp-');
    try {
      final file = File(p.join(temporary.path, 'record'));
      await file.writeAsString(jsonEncode(value), flush: true);
      if (!Platform.isWindows &&
          (await Process.run('chmod', ['600', file.path])).exitCode != 0) {
        throw StateError('MCP coordination file could not be secured.');
      }
      await file.rename(destination.path);
    } finally {
      await temporary.delete(recursive: true);
    }
  }

  Future<Map<String, dynamic>?> _read(File file) async {
    try {
      if (await FileSystemEntity.type(file.path, followLinks: false) !=
              FileSystemEntityType.file ||
          await file.length() > _maxDescriptorBytes) {
        return null;
      }
      final decoded = jsonDecode(await file.readAsString());
      return decoded is Map<String, dynamic> ? decoded : null;
    } on Object {
      return null;
    }
  }

  Future<List<_Peer>> _peers() async {
    final peers = <_Peer>[];
    await for (final entity in directory.list(followLinks: false)) {
      if (entity is! File || !p.basename(entity.path).startsWith('window-')) {
        continue;
      }
      try {
        final age = DateTime.now().difference(await entity.lastModified());
        if (age > const Duration(seconds: 30)) {
          try {
            await entity.delete();
          } on FileSystemException {
            // Removed by another reader.
          }
          continue;
        }
      } on FileSystemException {
        continue;
      }
      final value = await _read(entity);
      final peer = value == null ? null : _Peer.parse(value);
      if (peer != null && peer.id != _id) {
        peers.add(peer);
        if (peers.length >= _maxMembers - 1) break;
      }
    }
    return peers..sort((a, b) => a.id.compareTo(b.id));
  }

  Future<Map<String, dynamic>?> _rpc(
    _Peer peer,
    Map<String, Object?> body,
    Duration timeout,
  ) async {
    try {
      final uri = Uri(
        scheme: 'http',
        host: InternetAddress.loopbackIPv4.address,
        port: peer.port,
        path: '/mcp',
      );
      final box = await _seal(peer.key, _requestContext, {
        ...body,
        'sent_at': DateTime.now().millisecondsSinceEpoch,
      });
      final replyContext = _replyContext(box);
      final request = await _client.postUrl(uri).timeout(_probeTimeout);
      request.followRedirects = false;
      request.headers
        ..set(
          HttpHeaders.authorizationHeader,
          'Bearer ${_transportToken(peer.key)}',
        )
        ..set(HttpHeaders.acceptHeader, 'application/json, text/event-stream')
        ..contentType = ContentType.json;
      request.write(jsonEncode(_encoded(box)));
      final response = await request.close().timeout(
        timeout,
        onTimeout: () {
          request.abort();
          throw TimeoutException('MCP window did not reply.');
        },
      );
      if (response.statusCode != 200) {
        await response.drain<void>().timeout(_probeTimeout);
        return null;
      }
      final bytes = <int>[];
      await for (final chunk in response.timeout(_probeTimeout)) {
        if (bytes.length + chunk.length > _maxReplyBytes) return null;
        bytes.addAll(chunk);
      }
      final reply = _decodeBox(jsonDecode(utf8.decode(bytes)));
      return await _unseal(peer.key, replyContext, reply);
    } on Object {
      return null;
    }
  }

  /// Asks [peer] something that changes nothing. A window that is busy for
  /// a moment gets a second chance before it counts as not answering.
  Future<Map<String, dynamic>?> _ask(
    _Peer peer,
    Map<String, Object?> body,
  ) async =>
      await _rpc(peer, body, _probeTimeout) ??
      await _rpc(peer, body, _probeTimeout);

  Future<McpReply> _handlePrivate(
    Object? value, {
    Map<String, String> headers = const {},
  }) async {
    if (_closed) return const McpReply(503);
    try {
      final request = _decodeBox(value);
      final body = await _unseal(_key, _requestContext, request);
      final sent = body['sent_at'];
      final now = DateTime.now();
      final nonce = base64UrlEncode(request.nonce);
      _received.removeWhere((_, time) => now.difference(time) > _nonceLifetime);
      if (body['scope'] != scope ||
          sent is! int ||
          (now.millisecondsSinceEpoch - sent).abs() >
              _nonceLifetime.inMilliseconds ||
          _received.containsKey(nonce) ||
          _received.length >= 4096) {
        return const McpReply(403);
      }
      _received[nonce] = now;
      final response = await _handlePeer(body);
      if (response.status != 200) return response;
      return McpReply(
        200,
        _encoded(
          await _seal(_key, _replyContext(request), response.body ?? const {}),
        ),
      );
    } on cryptography.SecretBoxAuthenticationError {
      return const McpReply(403);
    } on FormatException {
      return const McpReply(400);
    } on ArgumentError {
      return const McpReply(400);
    }
  }

  Future<McpReply> _handlePeer(Map<String, dynamic> value) async {
    switch (value['op']) {
      case 'targets':
        final runId = value['run_id'];
        final state = targets(runId is String ? runId : null);
        return McpReply(200, {
          'sessions': state.sessions.toList(),
          'owns_run': state.ownsRun,
          'focus': lastFocused(),
        });
      case 'sessions':
        final host = value['host_id'];
        return McpReply(200, {
          'items': await listSessions(host is String ? host : null),
        });
      case 'call':
        final forwarded = value['headers'];
        final reply = await handler(
          value['body'],
          headers: {
            if (forwarded is Map)
              for (final key in _forwardedHeaders)
                if (forwarded[key] case final String header) key: header,
          },
        );
        return McpReply(200, {
          'status': reply.status,
          'body': reply.body,
          'headers': reply.headers,
        });
      case 'rekey':
        final token = value['token'];
        if (!ownsEndpoint || token is! String || !mcpTokenValid(token)) {
          return const McpReply(409);
        }
        await _serialize(() async => _rekey(token));
        return const McpReply(200, {});
      case 'configure':
        final port = value['port'];
        final bind = _parseBind(value['bind'], value['address']);
        if (!ownsEndpoint ||
            port is! int ||
            port < 0 ||
            port > 65535 ||
            bind == null) {
          return const McpReply(409);
        }
        await _serialize(() => _rebind(port, bind));
        return const McpReply(200, {});
      default:
        return const McpReply(404);
    }
  }

  // The loopback port may be reused after a crash. Even a process already
  // listening there receives neither the window's secret nor the payload.
  static String _transportToken(String key) => sha256
      .convert(utf8.encode('atermius/mcp/window/auth/v1/$key'))
      .toString();

  static cryptography.SecretKey _secret(String key) =>
      cryptography.SecretKey(base64Url.decode(base64Url.normalize(key)));

  static String _replyContext(cryptography.SecretBox request) =>
      'atermius/mcp/window/reply/v1/${base64UrlEncode(request.nonce)}';

  static Future<cryptography.SecretBox> _seal(
    String key,
    String context,
    Map<String, Object?> data,
  ) => _cipher.encrypt(
    utf8.encode(jsonEncode(data)),
    secretKey: _secret(key),
    aad: utf8.encode(context),
  );

  static Future<Map<String, dynamic>> _unseal(
    String key,
    String context,
    cryptography.SecretBox box,
  ) async {
    final decoded = jsonDecode(
      utf8.decode(
        await _cipher.decrypt(
          box,
          secretKey: _secret(key),
          aad: utf8.encode(context),
        ),
      ),
    );
    if (decoded is! Map<String, dynamic>) throw const FormatException();
    return decoded;
  }

  static Map<String, String> _encoded(cryptography.SecretBox box) => {
    'sealed': base64UrlEncode(box.concatenation()),
  };

  static cryptography.SecretBox _decodeBox(Object? value) {
    if (value is! Map || value['sealed'] is! String) {
      throw const FormatException();
    }
    return cryptography.SecretBox.fromConcatenation(
      base64Url.decode(value['sealed'] as String),
      nonceLength: _cipher.nonceLength,
      macLength: _cipher.macAlgorithm.macLength,
    );
  }

  static McpBind? _parseBind(Object? mode, Object? address) => switch (mode) {
    'loopback' => const McpBind.loopback(),
    'lan' => const McpBind.lan(),
    'custom' when address is String && normalizeMcpAddress(address) != null =>
      McpBind.custom(normalizeMcpAddress(address)!),
    _ => null,
  };

  Future<McpReply> _route(
    Object? body, {
    Map<String, String> headers = const {},
  }) async {
    if (body is! Map ||
        (body['method'] != 'tools/call' &&
            body['method'] != 'notifications/cancelled')) {
      return handler(body, headers: headers);
    }
    final peers = await _peers();
    Object? routedBody = body;
    Map<String, Object?> command(_Peer peer) => {
      'op': 'call',
      'scope': peer.scope,
      'body': routedBody,
      'headers': {
        for (final key in _forwardedHeaders)
          if (headers[key] case final String value) key: value,
      },
    };

    if (body['method'] == 'notifications/cancelled') {
      await Future.wait([
        handler(body, headers: headers),
        for (final peer in peers) _rpc(peer, command(peer), _probeTimeout),
      ]);
      return const McpReply(202);
    }
    final params = body['params'];
    final name = params is Map ? params['name'] : null;
    final args = params is Map ? params['arguments'] : null;
    final windowTool =
        name is String && name.startsWith('ui_') && name != 'ui_notify';
    final ref = windowTool && args is Map && args['ref'] is String
        ? args['ref'] as String
        : null;
    final session = args is Map && args['session_id'] is String
        ? args['session_id'] as String
        : null;
    final run = args is Map && args['run_id'] is String
        ? args['run_id'] as String
        : null;
    final local = targets(run);
    var focus = lastFocused();
    int? focusedPeer;
    final remote = await Future.wait([
      for (final peer in peers)
        _ask(peer, {'op': 'targets', 'scope': peer.scope, 'run_id': ?run}),
    ]);
    for (var i = 0; i < peers.length; i++) {
      if (remote[i]?['focus'] case final int value when value > focus) {
        focusedPeer = i;
        focus = value;
      }
    }
    final activeScope = focusedPeer == null ? scope : peers[focusedPeer].scope;
    _Peer? destination = focusedPeer == null ? null : peers[focusedPeer];
    if (ref != null) {
      final separator = ref.lastIndexOf('@');
      final originalRef = separator > 0 ? ref.substring(0, separator) : '';
      final windowId = separator > 0 ? ref.substring(separator + 1) : '';
      final target = peers.where((peer) => peer.id == windowId).firstOrNull;
      final targetScope = windowId == _id ? scope : target?.scope;
      if (targetScope != activeScope ||
          !RegExp(r'^s\d+e\d+$').hasMatch(originalRef)) {
        return _windowUnavailable(body);
      }
      destination = target;
      routedBody = <String, dynamic>{
        ...body.cast<String, dynamic>(),
        'params': <String, dynamic>{
          ...(params as Map).cast<String, dynamic>(),
          'arguments': <String, dynamic>{
            ...(args as Map).cast<String, dynamic>(),
            'ref': originalRef,
          },
        },
      };
    } else if (session != null || run != null) {
      final localMatch =
          activeScope == scope &&
          (session == null ? local.ownsRun : local.sessions.contains(session));
      _Peer? match;
      for (var i = 0; i < peers.length; i++) {
        if (peers[i].scope != activeScope) continue;
        final state = remote[i];
        final ids = state?['sessions'];
        final found = session == null
            ? (state?['owns_run'] == true)
            : ids is List && ids.contains(session);
        if (!found) continue;
        if (localMatch || match != null) return _windowUnavailable(body);
        match = peers[i];
      }
      if (!localMatch && match == null) {
        // The session may be in a window that did not answer. Saying
        // "no such session" would be wrong, and would invite the client
        // to connect a second time.
        for (var i = 0; i < peers.length; i++) {
          if (peers[i].scope == activeScope && remote[i] == null) {
            return _windowUnavailable(body);
          }
        }
      }
      destination = localMatch ? null : match ?? destination;
    }
    final McpReply reply;
    if (destination == null) {
      reply = await handler(routedBody, headers: headers);
    } else {
      final value = await _rpc(
        destination,
        command(destination),
        _operationTimeout,
      );
      final status = value?['status'];
      final response = value?['body'];
      if (status is! int ||
          (response != null && response is! Map<String, dynamic>)) {
        // Never retry in another window: a side effect may already have run.
        return _windowUnavailable(body);
      }
      reply = McpReply(status, response as Map<String, dynamic>?);
    }
    final output = reply.body?['result'];
    if (name == 'sessions_list' &&
        output is Map &&
        output['isError'] == false) {
      return _mergeSessions(reply, activeScope, peers, args);
    }
    return _windowReply(reply, destination?.id ?? _id, windowTool);
  }

  Future<McpReply> _mergeSessions(
    McpReply reply,
    String activeScope,
    List<_Peer> peers,
    Object? arguments,
  ) async {
    final args = arguments is Map ? arguments : const {};
    final host = args['host_id'];
    final hostId = host is String ? host : null;
    final offset = args['offset'] as int? ?? 0;
    final limit = args['limit'] as int? ?? 100;
    final pages = await Future.wait([
      if (scope == activeScope) listSessions(hostId),
      for (final peer in peers)
        if (peer.scope == activeScope)
          _ask(peer, {
            'op': 'sessions',
            'scope': peer.scope,
            'host_id': hostId,
          }).then((value) => value?['items']),
    ]);
    final sessions = <String, Map>{};
    for (final page in pages) {
      if (page is! List) continue;
      for (final row in page) {
        if (row is Map && row['id'] is String) {
          sessions.putIfAbsent(row['id'] as String, () => row);
        }
      }
    }
    return _replaceContent(reply, {
      'items': sessions.values.skip(offset).take(limit).toList(),
      'total': sessions.length,
      if (offset + limit < sessions.length) 'next_offset': offset + limit,
    });
  }

  /// A semantics reference belongs to the window that issued it, even after
  /// focus changes. The original ref is validated again in that window.
  McpReply _windowReply(McpReply reply, String windowId, bool windowTool) {
    if (!windowTool) return reply;
    final body = reply.body;
    final result = body?['result'];
    if (body == null ||
        result is! Map ||
        result['structuredContent'] is! Map ||
        result['isError'] != false) {
      return reply;
    }
    Object? scopeRefs(Object? value) => switch (value) {
      final Map map => {
        for (final entry in map.entries)
          entry.key: entry.key == 'ref' && entry.value is String
              ? '${entry.value}@$windowId'
              : scopeRefs(entry.value),
      },
      final List list => list.map(scopeRefs).toList(),
      _ => value,
    };
    return _replaceContent(reply, scopeRefs(result['structuredContent']));
  }

  McpReply _replaceContent(McpReply reply, Object? output) {
    final body = reply.body!;
    final result = body['result'] as Map;
    return McpReply(reply.status, {
      ...body,
      'result': {
        ...result,
        'structuredContent': output,
        'content': [
          {'type': 'text', 'text': jsonEncode(output)},
        ],
      },
    }, reply.headers);
  }

  McpReply _windowUnavailable(Map body) => McpReply(503, {
    'jsonrpc': '2.0',
    'id': body['id'],
    'error': {'code': -32000, 'message': 'The Atermius window is unavailable.'},
  });

  Future<void> _serialize(Future<void> Function() operation) {
    final next = _configQueue.then((_) => operation());
    _configQueue = next.catchError((Object _) {});
    return next;
  }

  @override
  Future<void> reconfigure({required int port, required McpBind bind}) async {
    if (ownsEndpoint) {
      await _serialize(() => _rebind(port, bind));
    } else {
      final owner = _owner;
      if (owner == null ||
          await _rpc(owner, {
                'op': 'configure',
                'scope': owner.scope,
                'port': port,
                'bind': bind.mode.code,
                'address': bind.address,
              }, const Duration(seconds: 5)) ==
              null) {
        throw StateError('The shared MCP listener could not move.');
      }
      await _refresh();
    }
    _port = port;
    _bind = bind;
  }

  Future<void> _rebind(int port, McpBind bind) async {
    if (_closed) throw StateError('MCP stopped.');
    // Compared with what is bound: a port saved from a window that was not
    // listening is already in [_port] here, and the listener still has to
    // move to it.
    final boundPort = _boundPort, boundBind = _boundBind;
    if (_public != null && port == boundPort && bind == boundBind) {
      _port = port;
      _bind = bind;
      return;
    }
    final old = _public;
    _public = null;
    await old?.close();
    try {
      await _bindPublic(port, bind);
      _port = port;
      _bind = bind;
    } catch (_) {
      if (!_closed) {
        try {
          await _bindPublic(
            boundPort ?? old?.endpoint.port ?? _port,
            boundBind ?? _bind,
          );
        } catch (_) {
          await _release();
        }
      }
      rethrow;
    }
  }

  @override
  Future<void> rekey(String token) async {
    if (ownsEndpoint) {
      await _serialize(() async => _rekey(token));
    } else {
      final owner = _owner;
      if (owner == null ||
          await _rpc(owner, {
                'op': 'rekey',
                'scope': owner.scope,
                'token': token,
              }, const Duration(seconds: 5)) ==
              null) {
        throw StateError('The shared MCP listener could not reload its token.');
      }
    }
    _token = token;
  }

  @override
  void rememberConfiguration({
    required int port,
    required McpBind bind,
    required String? token,
  }) {
    _port = port;
    _bind = bind;
    if (mcpTokenValid(token)) _token = token!;
  }

  void _rekey(String token) {
    final listener = _public;
    if (listener is! McpRekeyableListener) throw StateError('MCP stopped.');
    listener.replaceToken(token);
    _token = token;
  }

  Future<void> _release() async {
    final lock = _lock;
    if (lock == null) return;
    try {
      if ((await _read(_ownerRecord))?['id'] == _id) {
        await _ownerRecord.delete();
      }
    } on FileSystemException {
      // The next owner replaces any stale record under the lock.
    } finally {
      _lock = null;
      try {
        await lock.close();
      } finally {
        _localLocks.remove(_lockPath);
      }
    }
  }

  @override
  Future<void> close() async {
    if (_closed) return done;
    _closed = true;
    _timer?.cancel();
    _client.close(force: true);
    try {
      await _update;
      await _configQueue;
      await Future.wait([
        if (_public case final listener?) listener.close(),
        if (_private case final listener?) listener.close(),
      ]);
    } finally {
      try {
        await _release();
        try {
          await _record.delete();
        } on FileSystemException {
          // A failed join may not have written it.
        }
      } finally {
        _done.complete();
      }
    }
  }
}

class _Peer {
  const _Peer(this.id, this.scope, this.port, this.key);
  final String id, scope, key;
  final int port;

  Map<String, Object?> toJson() => {
    'v': 1,
    'id': id,
    'scope': scope,
    'port': port,
    'key': key,
  };

  static _Peer? parse(Map<String, dynamic> data) {
    final id = data['id'];
    final scope = data['scope'];
    final key = data['key'];
    final port = data['port'];
    if (data['v'] != 1 ||
        id is! String ||
        !_idPattern.hasMatch(id) ||
        scope is! String ||
        !_scopePattern.hasMatch(scope) ||
        key is! String ||
        !mcpTokenValid(key) ||
        port is! int ||
        port < 1 ||
        port > 65535) {
      return null;
    }
    return _Peer(id, scope, port, key);
  }
}
