// Fixtures for the remote-access end-to-end test against the real server
// (design §23, slice T1): headless parties with their own remote-access
// storage and secure-store prefix, a socket wrapper that counts application
// frames and records the tickets it carries, a temporary sshd, an in-process
// Telnet server, a fake RFB server, a TCP echo server, and the sentinel
// scanner for the server log and database files.
import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

import 'package:aterm_client/api/api_client.dart';
import 'package:aterm_client/api/insecure_server.dart';
import 'package:aterm_client/app_controller.dart';
import 'package:aterm_client/remote_access/contracts.dart';
import 'package:aterm_client/remote_access/core/control_socket.dart';
import 'package:aterm_client/storage/client_database.dart';
import 'package:aterm_client/storage/secure_store.dart';
import 'package:drift/native.dart';
import 'package:sodium/sodium_sumo.dart';

import 'cloud_real_server.dart';

/// flutter_pty opens `libflutter_pty.so` by bare name, which a plain
/// `flutter test` process cannot find. A copy preloaded by absolute path
/// satisfies that bare-name open (the dynamic loader matches the SONAME of
/// libraries already loaded). Uses LD_LIBRARY_PATH when that already
/// works; otherwise compiles the plugin's C source with `cc` into [work].
/// Returns null once the library loads, else the reason it does not.
Future<String?> ensureFlutterPtyLoadable(Directory work) async {
  const name = 'libflutter_pty.so';
  try {
    DynamicLibrary.open(name);
    return null;
  } on Object {
    // Build it below.
  }
  // `flutter test` runs in the package directory; its package config says
  // where flutter_pty's sources are.
  final config = File('.dart_tool/package_config.json');
  if (!config.existsSync()) return 'no .dart_tool/package_config.json';
  final packages =
      (jsonDecode(config.readAsStringSync()) as Map)['packages'] as List;
  final entry = packages.cast<Map>().where((p) => p['name'] == 'flutter_pty');
  if (entry.isEmpty) return 'flutter_pty is not a dependency';
  final rootUri = config.absolute.uri.resolve(
    '${entry.first['rootUri'] as String}/',
  );
  final source = File.fromUri(rootUri.resolve('src/flutter_pty.c'));
  if (!source.existsSync()) return 'missing ${source.path}';
  final library = '${work.path}/$name';
  final ProcessResult built;
  try {
    built = await Process.run('cc', [
      '-shared',
      '-fPIC',
      '-O2',
      '-DDART_SHARED_LIB',
      '-Wl,-soname,$name',
      '-o',
      library,
      source.path,
    ]);
  } on ProcessException catch (error) {
    return 'cc is not available: $error';
  }
  if (built.exitCode != 0) return 'cc failed: ${built.stderr}';
  try {
    DynamicLibrary.open(library);
    DynamicLibrary.open(name);
    return null;
  } on Object catch (error) {
    return '$error';
  }
}

/// Polls [done] until it holds; fails with [what] after [timeout].
Future<Duration> waitUntil(
  String what,
  bool Function() done, {
  Duration timeout = const Duration(seconds: 15),
  Duration step = const Duration(milliseconds: 25),
}) async {
  final watch = Stopwatch()..start();
  while (!done()) {
    if (watch.elapsed > timeout) {
      throw TimeoutException('$what did not happen within $timeout');
    }
    await Future<void>.delayed(step);
  }
  return watch.elapsed;
}

/// One application frame seen on a remote-access WebSocket.
class RemoteFrameRecord {
  RemoteFrameRecord(this.path, this.outgoing, this.text, this.length);
  final String path;
  final bool outgoing;
  final String? text;
  final int length;
  final DateTime at = DateTime.now();

  bool get control => path.endsWith(RemoteAccessProtocol.controlPath);
  bool get link => path.endsWith(RemoteAccessProtocol.linkPath);

  String? get type {
    final value = text;
    if (value == null) return null;
    try {
      final decoded = jsonDecode(value);
      return decoded is Map ? decoded['type'] as String? : null;
    } on Object {
      return null;
    }
  }
}

/// Wraps the platform connector: counts application frames (WebSocket
/// pings and pongs are not application frames and never surface here) and
/// keeps every `ticket` value sent in a first frame, so the test can look
/// for them in the server's log and database (G9).
class RecordingRemoteSockets {
  final List<RemoteFrameRecord> frames = [];
  final Set<String> tickets = {};
  final List<RecordingRemoteSocket> sockets = [];

  Future<RemoteSocket> connect(
    Uri uri, {
    InsecureServerPermission? insecure,
  }) async {
    final inner = await connectRemoteSocket(uri, insecure: insecure);
    final socket = RecordingRemoteSocket(inner, uri.path, this);
    sockets.add(socket);
    return socket;
  }

  Iterable<RemoteFrameRecord> since(DateTime start) =>
      frames.where((frame) => !frame.at.isBefore(start));

  int openSockets(String path) => sockets
      .where((socket) => socket.path.endsWith(path) && !socket.closed)
      .length;
}

class RecordingRemoteSocket implements RemoteSocket {
  RecordingRemoteSocket(this._inner, this.path, this._owner) {
    _stream = _inner.stream.transform(
      StreamTransformer<Object?, Object?>.fromHandlers(
        handleData: (event, sink) {
          _owner.frames.add(
            RemoteFrameRecord(
              path,
              false,
              event is String ? event : null,
              event is String
                  ? event.length
                  : event is List<int>
                  ? event.length
                  : 0,
            ),
          );
          sink.add(event);
        },
        handleError: (error, stackTrace, sink) {
          closed = true;
          sink.addError(error, stackTrace);
        },
        handleDone: (sink) {
          closed = true;
          sink.close();
        },
      ),
    );
    unawaited(_inner.ready.catchError((Object _) {}));
  }

  final RemoteSocket _inner;
  final String path;
  final RecordingRemoteSockets _owner;
  final DateTime openedAt = DateTime.now();
  late final Stream<Object?> _stream;
  bool closed = false;

  @override
  Future<void> get ready => _inner.ready;

  @override
  Stream<Object?> get stream => _stream;

  @override
  int? get closeCode => _inner.closeCode;

  @override
  String? get closeReason => _inner.closeReason;

  @override
  void sendText(String text) {
    try {
      final decoded = jsonDecode(text);
      if (decoded is Map && decoded['ticket'] is String) {
        _owner.tickets.add(decoded['ticket'] as String);
      }
    } on Object {
      // Not JSON: nothing to record.
    }
    _owner.frames.add(RemoteFrameRecord(path, true, text, text.length));
    _inner.sendText(text);
  }

  @override
  void sendBytes(Uint8List bytes) {
    _owner.frames.add(RemoteFrameRecord(path, true, null, bytes.length));
    _inner.sendBytes(bytes);
  }

  @override
  Future<void> close([int code = 1000, String? reason]) {
    closed = true;
    return _inner.close(code, reason);
  }
}

/// A headless device of an account: an [AppController] with its own
/// remote-access directory and secure-store prefix, whose prompts are
/// answered by the test.
class RemoteParty {
  RemoteParty._(this.name, this.app, this.database, this.storage, this.sockets);

  final String name;
  final AppController app;
  final ClientDatabase database;
  final Directory storage;
  final RecordingRemoteSockets sockets;

  /// Answers PIN and confirmation prompts (requester side). Records each
  /// request with the tab it was asked in.
  Future<String?> Function(String? tabId, RemotePinRequest request)? onPin;
  final List<(String?, RemotePinRequest)> pinRequests = [];

  /// Answers Allow/Deny prompts (target side).
  Future<bool?> Function(RemoteAllowRequest request)? onAllow;
  final List<RemoteAllowRequest> allowRequests = [];

  final List<HostRecordRef> serverSourceConfirms = [];

  String get deviceId => app.session!.deviceId;

  static Future<RemoteParty> create(
    SodiumSumo sodium,
    String name,
    Directory root,
  ) async {
    final storage = Directory('${root.path}/$name')
      ..createSync(recursive: true);
    final database = ClientDatabase.forTesting(NativeDatabase.memory());
    final sockets = RecordingRemoteSockets();
    final app = AppController(
      sodium: sodium,
      database: database,
      secureStore: ClientSecureStore(PrefixedStorage('$name.')),
      apiClientFactoryForTesting: (baseUrl) =>
          ApiClient(baseUrl: baseUrl, client: RecordingClient()),
      remoteAccessStoragePathForTesting: () async => storage.path,
      remoteSocketConnectorForTesting: sockets.connect,
    );
    final party = RemoteParty._(name, app, database, storage, sockets);
    app
      ..askRemotePin = (tabId, request) async {
        party.pinRequests.add((tabId, request));
        final answer = party.onPin;
        if (answer == null) return null;
        return answer(tabId, request);
      }
      ..askRemoteAllow = (request) async {
        party.allowRequests.add(request);
        final answer = party.onAllow;
        if (answer == null) return null;
        return answer(request);
      }
      // SSH host keys of the temporary servers are new to every party.
      ..askTrustHostApproval = (_) async => true;
    return party;
  }

  /// Registers the first account of the instance (bootstrap) or an invited
  /// one.
  Future<void> register(
    String url, {
    required String username,
    String? bootstrap,
    String? invitation,
  }) async {
    await app.configureServer(url);
    await app.register(
      username: username,
      password: realServerPassword,
      bootstrapToken: bootstrap,
      instanceInvitationToken: invitation,
    );
    await idle(app);
  }

  /// Enrolls this party as a new device of [approver]'s account (device
  /// approval, so both sides seed each other's key pins).
  Future<void> enrollThrough(
    RemoteParty approver,
    String url, {
    required String username,
  }) async {
    await app.configureServer(url);
    final request = await app.createDeviceEnrollmentRequest(
      username: username,
      name: '$name device',
    );
    final approval = await approver.app.approveDeviceEnrollment(request);
    await app.importDeviceApproval(approval);
    await app.login(username: username, password: realServerPassword);
    await idle(app);
  }

  Future<void> dispose() async {
    try {
      await app.disconnectAllTerminalTabs();
    } on Object {
      // Best effort.
    }
    await app.remoteAccess.stop();
    app.dispose();
    await database.close();
  }
}

/// A host record id plus name, for confirm prompts.
typedef HostRecordRef = ({String id, String name});

/// A temporary OpenSSH server on 127.0.0.1 accepting one user key.
class TemporarySshd {
  TemporarySshd._(
    this._root,
    this._process,
    this.port,
    this.user,
    this.userPrivateKey,
  );

  final Directory _root;
  final Process _process;
  final int port;
  final String user;
  final String userPrivateKey;

  static bool get available =>
      Platform.isLinux &&
      File('/usr/sbin/sshd').existsSync() &&
      Process.runSync('which', ['ssh-keygen']).exitCode == 0;

  static Future<TemporarySshd> start(Directory parent) async {
    final root = await parent.createTemp('sshd-');
    Future<void> keygen(String name) async {
      final result = await Process.run('ssh-keygen', [
        '-q',
        '-t',
        'ed25519',
        '-N',
        '',
        '-f',
        '${root.path}/$name',
      ]);
      if (result.exitCode != 0) throw StateError('ssh-keygen failed');
    }

    await keygen('user');
    await keygen('host');
    await File('${root.path}/authorized_keys')
        .writeAsString(await File('${root.path}/user.pub').readAsString());
    final user = await _currentUser();
    final lease = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final port = lease.port;
    await lease.close();
    await File('${root.path}/sshd_config').writeAsString('''
ListenAddress 127.0.0.1
Port $port
HostKey ${root.path}/host
PidFile ${root.path}/sshd.pid
AuthorizedKeysFile ${root.path}/authorized_keys
AuthenticationMethods publickey
PermitRootLogin prohibit-password
AllowUsers $user
StrictModes no
UsePAM no
UseDNS no
PermitTTY yes
PrintMotd no
ClientAliveInterval 0
MaxStartups 100
PerSourcePenalties no
Subsystem sftp internal-sftp
LogLevel ERROR
''');
    final process = await Process.start('/usr/sbin/sshd', [
      '-D',
      '-e',
      '-f',
      '${root.path}/sshd_config',
    ]);
    final stderr = StringBuffer();
    unawaited(process.stdout.drain<void>());
    process.stderr.transform(utf8.decoder).listen(stderr.write);
    for (var i = 0; ; i++) {
      try {
        final probe = await ServerSocket.bind(
          InternetAddress.loopbackIPv4,
          port,
        );
        await probe.close();
      } on SocketException {
        break;
      }
      if (i > 200) throw StateError('sshd did not start: $stderr');
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
    return TemporarySshd._(
      root,
      process,
      port,
      user,
      await File('${root.path}/user').readAsString(),
    );
  }

  Future<void> stop() async {
    _process.kill();
    await _process.exitCode.timeout(
      const Duration(seconds: 5),
      onTimeout: () => -1,
    );
    try {
      await _root.delete(recursive: true);
    } on Object {
      // Best effort.
    }
  }

  static Future<String> _currentUser() async {
    final fromEnvironment = Platform.environment['USER'];
    if (fromEnvironment != null && fromEnvironment.isNotEmpty) {
      return fromEnvironment;
    }
    final result = await Process.run('id', ['-un']);
    if (result.exitCode != 0) throw StateError('Could not determine user.');
    return (result.stdout as String).trim();
  }
}

/// A loopback TCP server with a per-connection handler.
class LoopbackTcpServer {
  LoopbackTcpServer._(this._server);
  final ServerSocket _server;
  final List<Socket> clients = [];
  int accepted = 0;

  int get port => _server.port;

  static Future<LoopbackTcpServer> start(
    void Function(Socket client) onClient,
  ) async {
    final server = LoopbackTcpServer._(
      await ServerSocket.bind(InternetAddress.loopbackIPv4, 0),
    );
    server._server.listen((client) {
      server.accepted++;
      server.clients.add(client);
      onClient(client);
    });
    return server;
  }

  /// Echoes every byte back.
  static Future<LoopbackTcpServer> echo() => start((client) {
    client.listen(
      client.add,
      onError: (Object _) {},
      onDone: () {
        client.destroy();
      },
    );
  });

  /// A minimal Telnet service: a banner and a login prompt, then every
  /// line it receives is answered with `got: <line>`.
  static Future<LoopbackTcpServer> telnet({
    required String banner,
    required StringBuffer received,
  }) => start((client) {
    client.add(latin1.encode('$banner\r\nlogin: '));
    final line = <int>[];
    client.listen(
      (bytes) {
        for (final byte in bytes) {
          received.writeCharCode(byte);
          if (byte == 13 || byte == 10) {
            if (line.isNotEmpty) {
              client.add(latin1.encode('\r\ngot: ${latin1.decode(line)}\r\n'));
              line.clear();
            }
          } else if (byte >= 32 && byte < 127) {
            line.add(byte);
          }
        }
      },
      onError: (Object _) {},
      onDone: client.destroy,
    );
  });

  Future<void> close() async {
    for (final client in clients) {
      client.destroy();
    }
    await _server.close();
  }
}

/// A fake RFB 3.8 server: security "None", a 2×2 framebuffer, and one raw
/// rectangle for every FramebufferUpdateRequest.
class FakeRfbServer {
  FakeRfbServer._(this._server);
  final LoopbackTcpServer _server;
  final Completer<List<int>> clientVersion = Completer();
  int updatesSent = 0;

  int get port => _server.port;

  static Future<FakeRfbServer> start() async {
    late FakeRfbServer fake;
    final server = await LoopbackTcpServer.start((client) {
      fake._serve(client);
    });
    return fake = FakeRfbServer._(server);
  }

  void _serve(Socket client) {
    client.add(ascii.encode('RFB 003.008\n'));
    final buffer = <int>[];
    var stage = 0;
    client.listen(
      (bytes) {
        buffer.addAll(bytes);
        while (true) {
          if (stage == 0) {
            if (buffer.length < 12) return;
            final version = buffer.sublist(0, 12);
            buffer.removeRange(0, 12);
            if (!clientVersion.isCompleted) clientVersion.complete(version);
            client.add([1, 1]); // one security type: None
            stage = 1;
          } else if (stage == 1) {
            if (buffer.isEmpty) return;
            buffer.removeAt(0); // chosen security type
            client.add([0, 0, 0, 0]); // SecurityResult OK
            stage = 2;
          } else if (stage == 2) {
            if (buffer.isEmpty) return;
            buffer.removeAt(0); // ClientInit shared flag
            final init = ByteData(24 + 3)
              ..setUint16(0, 2)
              ..setUint16(2, 2)
              ..setUint8(4, 32)
              ..setUint8(5, 24)
              ..setUint8(6, 0)
              ..setUint8(7, 1)
              ..setUint16(8, 255)
              ..setUint16(10, 255)
              ..setUint16(12, 255)
              ..setUint8(14, 16)
              ..setUint8(15, 8)
              ..setUint8(16, 0)
              ..setUint32(20, 3);
            final name = init.buffer.asUint8List();
            name.setAll(24, ascii.encode('ra2'));
            client.add(name);
            stage = 3;
          } else {
            if (buffer.isEmpty) return;
            final type = buffer[0];
            int? size;
            switch (type) {
              case 0:
                size = 20;
              case 2:
                if (buffer.length < 4) return;
                size = 4 + 4 * ((buffer[2] << 8) | buffer[3]);
              case 3:
                size = 10;
              case 4:
                size = 8;
              case 5:
                size = 6;
              case 6:
                if (buffer.length < 8) return;
                size =
                    8 +
                    ((buffer[4] << 24) |
                        (buffer[5] << 16) |
                        (buffer[6] << 8) |
                        buffer[7]);
              default:
                // Unknown message: the stream cannot be parsed further.
                client.destroy();
                return;
            }
            if (buffer.length < size) return;
            buffer.removeRange(0, size);
            if (type == 3) {
              final rect = ByteData(4 + 12)
                ..setUint8(0, 0)
                ..setUint16(2, 1)
                ..setUint16(4, 0)
                ..setUint16(6, 0)
                ..setUint16(8, 2)
                ..setUint16(10, 2)
                ..setInt32(12, 0);
              client.add([
                ...rect.buffer.asUint8List(),
                for (var i = 0; i < 4; i++) ...[0x20, 0x40, 0x80, 0],
              ]);
              updatesSent++;
            }
          }
        }
      },
      onError: (Object _) {},
      onDone: client.destroy,
    );
  }

  Future<void> close() => _server.close();
}

/// Looks for secrets in the server's log and database files (G9).
class SentinelScan {
  SentinelScan(this.files);
  final List<File> files;

  /// For each file that exists: its size; the scan reads every byte.
  final Map<String, int> scanned = {};

  /// The secrets found, as `<file>: <label>`.
  List<String> find(Map<String, String> sentinels) {
    final hits = <String>[];
    for (final file in files) {
      if (!file.existsSync()) continue;
      final bytes = file.readAsBytesSync();
      scanned[file.path] = bytes.length;
      for (final entry in sentinels.entries) {
        if (entry.value.isEmpty) continue;
        for (final encoded in {
          utf8.encode(entry.value),
          // UTF-16LE as some SQLite text encodings would store it.
          [
            for (final unit in entry.value.codeUnits) ...[
              unit & 0xff,
              unit >> 8,
            ],
          ],
        }) {
          if (_indexOf(bytes, encoded) >= 0) {
            hits.add('${file.path}: ${entry.key}');
            break;
          }
        }
      }
    }
    return hits;
  }

  static bool contains(File file, String text) =>
      file.existsSync() &&
      _indexOf(file.readAsBytesSync(), utf8.encode(text)) >= 0;

  static int _indexOf(List<int> haystack, List<int> needle) {
    if (needle.isEmpty || needle.length > haystack.length) return -1;
    final first = needle[0];
    final last = haystack.length - needle.length;
    outer:
    for (var i = 0; i <= last; i++) {
      if (haystack[i] != first) continue;
      for (var j = 1; j < needle.length; j++) {
        if (haystack[i + j] != needle[j]) continue outer;
      }
      return i;
    }
    return -1;
  }
}
