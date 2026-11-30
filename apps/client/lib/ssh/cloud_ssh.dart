import 'dart:async';
import 'dart:convert';

import 'package:web_socket_channel/web_socket_channel.dart';

import '../api/api_client.dart';
import '../api/server_transport.dart';
import '../domain/models.dart';

/// One independent PTY, owned by the signed-in account on the cloud server.
class CloudSshSession {
  CloudSshSession.fromJson(Map<String, dynamic> json)
    : id = json['session_id'] as String,
      hostId = json['host_id'] as String,
      hostName = json['host_name'] as String,
      windowName = json['window_name'] as String,
      state = json['state'] as String,
      attachedDevices = json['attached_devices'] as int;

  final String id;
  final String hostId;
  final String hostName;
  final String windowName;
  final String state;
  final int attachedDevices;
}

class CloudSshApi {
  CloudSshApi(this.api, this.vaultId);
  final ApiClient api;
  final String vaultId;
  String get _path => '/api/v1/vaults/$vaultId/cloud-ssh';

  Uri get socketUri {
    // Reuse the account transport's HTTPS/development-origin policy and
    // preserve a deployment's URL prefix.
    final relay = api.relayUri();
    final segments = relay.pathSegments.toList();
    segments.replaceRange(segments.length - 3, segments.length, [
      'cloud-ssh',
      'v1',
      'connect',
    ]);
    return relay.replace(pathSegments: segments);
  }

  Future<List<CloudSshSession>> list() async {
    final response = await api.get(_path);
    return (response['sessions'] as List)
        .map(
          (j) => CloudSshSession.fromJson(Map<String, dynamic>.from(j as Map)),
        )
        .toList();
  }

  Future<Map<String, dynamic>> probe(HostRecord host) {
    socketUri; // Reject an insecure endpoint before sending any login data.
    return api.post('$_path/probe', {
      'target_host': host.address,
      'target_port': host.port,
    });
  }

  Future<CloudSshSession> start({
    required String id,
    required HostRecord host,
    required CredentialRecord credential,
    required String fingerprint,
    required String windowName,
  }) async {
    socketUri;
    final json = await api.post(_path, {
      'session_id': id,
      'host_id': host.id,
      'host_name': host.name,
      'window_name': windowName,
      'target_host': host.address,
      'target_port': host.port,
      'username': credential.username.isEmpty
          ? host.username
          : credential.username,
      'fingerprint': fingerprint,
      if (credential.kind == AuthKind.password) 'password': credential.secret,
      if (credential.kind == AuthKind.privateKey) ...{
        'private_key': credential.privateKey,
        'passphrase': credential.passphrase,
      },
      'columns': 80,
      'rows': 24,
    });
    return CloudSshSession.fromJson(json);
  }

  Future<void> stop(String id) async {
    await api.delete('$_path/$id');
  }

  Future<CloudSshAttachment> attach(
    String id, {
    required void Function(int, int) onResize,
  }) async {
    final uri = socketUri;
    final response = await api.post('$_path/$id/ticket', {});
    final ticket = response['ticket'];
    if (ticket is! String || !RegExp(r'^[A-Za-z0-9_-]{43}$').hasMatch(ticket)) {
      throw const FormatException('Invalid cloud SSH ticket.');
    }
    final attachment = CloudSshAttachment._(
      connectServerWebSocket(uri, insecure: api.insecureServer),
      onResize,
    );
    try {
      await attachment._channel.ready.timeout(const Duration(seconds: 15));
      attachment._channel.sink.add(ticket);
      await attachment._ready.future.timeout(const Duration(seconds: 15));
      return attachment;
    } catch (_) {
      await attachment.close();
      rethrow;
    }
  }
}

/// Closing an attachment only leaves the window. Ending the PTY is an
/// explicit, separately authenticated HTTP operation on [CloudSshApi].
class CloudSshAttachment {
  CloudSshAttachment._(this._channel, this._onResize) {
    _ready.future.ignore();
    output = _bytes.stream.transform(const Utf8Decoder(allowMalformed: true));
    _subscription = _channel.stream.listen(
      _receive,
      onError: (Object error) {
        _fail(error);
      },
      onDone: () {
        _fail(StateError('Cloud SSH attachment disconnected.'));
      },
    );
  }

  final WebSocketChannel _channel;
  final void Function(int, int) _onResize;
  final _bytes = StreamController<List<int>>();
  final _ready = Completer<void>();
  final _done = Completer<void>();
  late final StreamSubscription<dynamic> _subscription;
  late final Stream<String> output;
  bool _closed = false;
  bool remoteEnded = false;
  int columns = 80, rows = 24;
  int? _sequence;
  Future<void> get done => _done.future;

  void _receive(dynamic raw) {
    if (_closed) return;
    try {
      if (raw is! String) {
        throw const FormatException('Invalid cloud SSH frame.');
      }
      final frame = jsonDecode(raw) as Map<String, dynamic>;
      final type = frame['type'];
      if (type == 'ended') {
        remoteEnded = true;
        unawaited(close());
        return;
      }
      final sequence = frame['sequence'] as int;
      if (_sequence == null) {
        if (type != 'snapshot') {
          throw const FormatException('Missing cloud SSH snapshot.');
        }
      } else if (sequence != _sequence! + 1) {
        throw const FormatException('Cloud SSH output sequence interrupted.');
      }
      _sequence = sequence;
      if (type == 'snapshot' || type == 'resize') {
        columns = frame['columns'] as int;
        rows = frame['rows'] as int;
        _onResize(columns, rows);
      }
      if (type == 'snapshot' || type == 'output') {
        _bytes.add(base64Decode(frame['data'] as String));
      } else if (type != 'resize') {
        throw const FormatException('Unknown cloud SSH frame.');
      }
      if (!_ready.isCompleted) _ready.complete();
    } catch (error) {
      _fail(error);
    }
  }

  void _fail(Object error) {
    if (!_ready.isCompleted) _ready.completeError(error);
    unawaited(close());
  }

  void input(String text, {bool automatic = false}) {
    if (_closed || !_ready.isCompleted || text.isEmpty) return;
    final data = utf8.encode(text);
    // Bound pastes, preserving UTF-8 across frames on the byte stream.
    for (var offset = 0; offset < data.length; offset += 16 * 1024) {
      final end = (offset + 16 * 1024).clamp(0, data.length);
      _channel.sink.add(
        jsonEncode({
          'type': 'input',
          'automatic': automatic,
          'data': base64Encode(data.sublist(offset, end)),
        }),
      );
    }
  }

  void resize(int width, int height) {
    width = width.clamp(1, 300);
    height = height.clamp(1, 200);
    if (_closed || (width == columns && height == rows)) return;
    columns = width;
    rows = height;
    _channel.sink.add(
      jsonEncode({'type': 'resize', 'columns': width, 'rows': height}),
    );
  }

  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    if (!_ready.isCompleted) {
      _ready.completeError(
        StateError('Cloud SSH window closed before attachment.'),
      );
    }
    // Cleanup must complete even if the peer never answers the close frame.
    unawaited(
      _channel.sink
          .close()
          .timeout(const Duration(seconds: 2))
          .catchError((Object _) {}),
    );
    await _subscription.cancel();
    unawaited(_bytes.close());
    if (!_done.isCompleted) _done.complete();
  }
}
