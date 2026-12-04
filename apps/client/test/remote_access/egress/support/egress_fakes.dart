// Test support for the egress slice: two channel multiplexers joined by an
// in-memory wire (with credit accounting), a fake requester and directory.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:aterm_client/remote_access/contracts.dart';
import 'package:aterm_client/remote_access/core/channel_mux.dart';
import 'package:aterm_client/remote_access/core/link_frames.dart';
import 'package:flutter/foundation.dart';

/// A requester and a target [ChannelMux] joined by an asynchronous wire.
/// Counts the DATA bytes each side has in flight (sent minus WINDOW
/// credit returned) and the maximum seen.
class MuxPair {
  MuxPair({RemoteChannelHandler? handler}) {
    requester = ChannelMux(
      isRequester: true,
      send: (type, channel, body) => _deliver(true, type, channel, body),
      failLink: requesterFailures.add,
    );
    target = ChannelMux(
      isRequester: false,
      send: (type, channel, body) => _deliver(false, type, channel, body),
      failLink: targetFailures.add,
    );
    if (handler != null) serve(handler);
  }

  late final ChannelMux requester;
  late final ChannelMux target;
  final requesterFailures = <String>[];
  final targetFailures = <String>[];
  final closeCodes = <(bool fromRequester, String code)>[];
  final controls = <(bool fromRequester, String text)>[];
  final runs = <Future<void>>[];
  int requesterInFlight = 0;
  int targetInFlight = 0;
  int maxRequesterInFlight = 0;
  int maxTargetInFlight = 0;

  /// Serves OPEN with [handler] as the C2 dispatcher would: accept, then
  /// run, then close the channel when run returns.
  void serve(RemoteChannelHandler handler, {bool serverTerminated = false}) {
    target.onOpen = (id, payload) => handler.accept(
      RemoteInboundOpen(
        linkId: 'link-1',
        grantId: 'grant-1',
        requesterDeviceId: 'dev-b',
        requesterPlatform: 'linux',
        tier: RemoteRequesterTier.strong,
        serverTerminated: serverTerminated,
        params: payload,
      ),
    );
    target.onAccepted = (channel, acceptance) {
      runs.add(
        acceptance.run(channel).catchError((Object _) {}).whenComplete(() {
          if (!channel.isClosed) unawaited(channel.close());
        }),
      );
    };
  }

  void _deliver(bool fromRequester, int type, int channel, Uint8List body) {
    final copy = Uint8List.fromList(body);
    if (type == LinkFrameType.data) {
      if (fromRequester) {
        requesterInFlight += copy.length;
        if (requesterInFlight > maxRequesterInFlight) {
          maxRequesterInFlight = requesterInFlight;
        }
      } else {
        targetInFlight += copy.length;
        if (targetInFlight > maxTargetInFlight) {
          maxTargetInFlight = targetInFlight;
        }
      }
    } else if (type == LinkFrameType.window) {
      final increment = ByteData.sublistView(copy).getUint32(0);
      if (fromRequester) {
        targetInFlight -= increment;
      } else {
        requesterInFlight -= increment;
      }
    } else if (type == LinkFrameType.close) {
      final body = jsonDecode(utf8.decode(copy)) as Map<String, Object?>;
      closeCodes.add((fromRequester, body['code'] as String));
    } else if (type == LinkFrameType.ctrl) {
      controls.add((fromRequester, String.fromCharCodes(copy)));
    }
    scheduleMicrotask(() {
      (fromRequester ? target : requester).handle(type, channel, copy);
    });
  }
}

class FakeDirectory extends ChangeNotifier implements RemoteDirectory {
  final Map<String, RemoteDeviceView> views = {};
  int refreshes = 0;
  @override
  DateTime? fetchedAt = DateTime.now();
  void Function()? onRefresh;

  @override
  bool get serverSupported => true;

  @override
  List<RemoteDeviceView> get devices => views.values.toList();

  @override
  RemoteDeviceView? device(String deviceId) => views[deviceId];

  @override
  Future<void> refresh() async {
    refreshes++;
    onRefresh?.call();
    fetchedAt = DateTime.now();
  }

  @override
  RemoteDirectorySubscription subscribe() => _Subscription();
}

class _Subscription implements RemoteDirectorySubscription {
  @override
  void cancel() {}
}

RemoteDeviceView deviceView(
  String deviceId, {
  String name = 'Office PC',
  bool online = true,
  bool remoteAccessEnabled = true,
  bool locked = false,
  bool pinLocked = false,
  Set<String> features = const {RemoteFeature.egress},
  String platform = 'linux',
}) => RemoteDeviceView(
  deviceId: deviceId,
  name: name,
  platform: platform,
  online: online,
  remoteAccessEnabled: remoteAccessEnabled,
  locked: locked,
  sessionSync: false,
  pinRequired: false,
  pinLocked: pinLocked,
  features: features,
  sessions: const [],
  isSelf: false,
  keyFingerprint: 'SHA256:test',
);

/// Records every request; channels come from [open] (default: a fresh
/// [MuxPair] served by [handler]).
class FakeSourceRequester implements RemoteAccessRequester {
  FakeSourceRequester({this.handler});

  RemoteChannelHandler? handler;
  final FakeDirectory fakeDirectory = FakeDirectory();
  final opens = <(String deviceId, Map<String, Object?> open)>[];
  final grants = <(String deviceId, String protocol, String host, int port)>[];
  final pairs = <MuxPair>[];
  Future<RemoteChannel> Function(String deviceId, Map<String, Object?> open)?
  open;
  String grantToken = 'A' * 43;
  Object? grantError;

  @override
  RemoteDirectory get directory => fakeDirectory;

  @override
  Future<RemoteChannel> openChannel(
    RemoteTargetRef target,
    Map<String, Object?> open, {
    RemotePinPrompt? pinPrompt,
    Future<void>? cancel,
  }) async {
    opens.add((target.deviceId, Map.of(open)));
    final custom = this.open;
    if (custom != null) return custom(target.deviceId, open);
    final handler = this.handler;
    if (handler == null) {
      throw const RemoteAccessException(RemoteErrorCode.targetUnreachable);
    }
    final pair = MuxPair(handler: handler);
    pairs.add(pair);
    return pair.requester.open(open, cancel: cancel);
  }

  @override
  Future<String> requestServerGrant(
    RemoteTargetRef target, {
    required String protocol,
    required String host,
    required int port,
    RemotePinPrompt? pinPrompt,
  }) async {
    grants.add((target.deviceId, protocol, host, port));
    final error = grantError;
    if (error != null) throw error;
    return grantToken;
  }
}

/// A loopback TCP server; [onClient] drives each accepted socket.
class LoopbackServer {
  LoopbackServer._(this.socket);

  final ServerSocket socket;
  final clients = <Socket>[];

  int get port => socket.port;

  static Future<LoopbackServer> start(
    void Function(Socket client) onClient,
  ) async {
    final server = LoopbackServer._(
      await ServerSocket.bind(InternetAddress.loopbackIPv4, 0),
    );
    server.socket.listen((client) {
      server.clients.add(client);
      onClient(client);
    });
    return server;
  }

  /// Echoes every byte back, half-closing after the client's EOF.
  static Future<LoopbackServer> echo() => start((client) {
    client.listen(
      client.add,
      onDone: () => client.close(),
      onError: (Object _) => client.destroy(),
    );
  });

  Future<void> close() async {
    for (final client in clients) {
      client.destroy();
    }
    await socket.close();
  }
}

Future<void> waitFor(
  bool Function() condition, {
  Duration timeout = const Duration(seconds: 10),
  String reason = 'condition',
}) async {
  final deadline = DateTime.now().add(timeout);
  while (!condition()) {
    if (DateTime.now().isAfter(deadline)) {
      throw TimeoutException('timed out waiting for $reason');
    }
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
}

Uint8List pattern(int length, [int seed = 0]) =>
    Uint8List.fromList(List.generate(length, (i) => (i * 31 + seed) & 0xff));
