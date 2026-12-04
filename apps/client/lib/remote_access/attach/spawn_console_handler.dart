// Target side of `spawn.console` (protocol §14.5, design §7.7): a shell or
// a serial port opened on this device for a `strong` requester, added to
// the tab bar without activation (I17), then attached exactly like
// `attach.terminal` in control mode.
import 'dart:async';

import '../contracts.dart';
import 'attach_host.dart';
import 'terminal_attach_handler.dart';

class SpawnConsoleHandler implements RemoteChannelHandler {
  SpawnConsoleHandler(this.attachments);

  final RemoteTerminalAttachments attachments;

  /// Spawns being opened right now: they count against the spawn cap, and
  /// their ports count as busy, so two requesters never race to one port.
  int _opening = 0;
  final Set<String> _openingPorts = {};

  @override
  String get kind => RemoteChannelKind.spawnConsole;

  @override
  Future<RemoteChannelAcceptance> accept(RemoteInboundOpen open) async {
    if (open.serverTerminated) {
      throw const RemoteAccessException(RemoteErrorCode.unsupportedKind);
    }
    // Shell or serial, either gives standing power over this device: never
    // for a `limited` (Web) grant (design §7.13).
    if (open.tier != RemoteRequesterTier.strong) {
      throw const RemoteAccessException(RemoteErrorCode.featureOff);
    }
    final request = _parse(open);
    final host = attachments.host;
    if (attachments.spawnedCount + _opening >= attachments.maxSpawned) {
      throw const RemoteAccessException(RemoteErrorCode.channelLimit);
    }
    final port = request.serialPort;
    if (port == null) {
      if (!host.shellSupported) {
        throw const RemoteAccessException(RemoteErrorCode.consoleUnsupported);
      }
    } else {
      if (!host.serialSupported) {
        throw const RemoteAccessException(RemoteErrorCode.consoleUnsupported);
      }
      if (_openingPorts.contains(port)) {
        throw const RemoteAccessException(RemoteErrorCode.serialBusy);
      }
    }
    _opening++;
    if (port != null) _openingPorts.add(port);
    final String sessionId;
    try {
      if (port != null) await _checkPort(port);
      sessionId = await host.openSpawnedConsole(request);
    } finally {
      _opening--;
      if (port != null) _openingPorts.remove(port);
    }
    attachments.registerSpawned(sessionId, open.requesterDeviceId);
    final session = host.terminal(sessionId);
    if (session == null) {
      // Closed again before it could be attached.
      throw const RemoteAccessException(RemoteErrorCode.consoleUnsupported);
    }
    return attachments.attach(
      open: open,
      session: session,
      control: true,
      raw: port != null && session.raw != null,
      size: (columns: request.columns, rows: request.rows),
      extraInfo: {'session_id': sessionId},
    );
  }

  /// The port must be exactly one of this device's current ports, available
  /// and not open in a tab, and must still be a serial device (protocol
  /// §14.5). A requester-supplied path is never followed otherwise.
  Future<void> _checkPort(String port) async {
    final host = attachments.host;
    final ports = await host.serialPorts();
    final match = ports.where((candidate) => candidate.path == port);
    if (match.isEmpty || !match.first.available) {
      throw const RemoteAccessException(RemoteErrorCode.serialUnavailable);
    }
    if (match.first.busy) {
      throw const RemoteAccessException(RemoteErrorCode.serialBusy);
    }
    if (!await host.serialDeviceUsable(port)) {
      throw const RemoteAccessException(RemoteErrorCode.serialUnavailable);
    }
  }

  static RemoteSpawnRequest _parse(RemoteInboundOpen open) {
    final params = open.params;
    final hasShell = params.containsKey('shell');
    final hasSerial = params.containsKey('serial');
    if (hasShell == hasSerial) {
      throw const RemoteAccessException(RemoteErrorCode.protocolError);
    }
    var columns = 80, rows = 24;
    if (params.containsKey('columns') || params.containsKey('rows')) {
      final size = remoteTerminalSize(params['columns'], params['rows']);
      if (size == null) {
        throw const RemoteAccessException(RemoteErrorCode.protocolError);
      }
      columns = size.columns;
      rows = size.rows;
    }
    if (hasShell) {
      if (params['shell'] != true) {
        throw const RemoteAccessException(RemoteErrorCode.protocolError);
      }
      return RemoteSpawnRequest(
        spawnedBy: open.requesterDeviceId,
        columns: columns,
        rows: rows,
      );
    }
    final serial = params['serial'];
    if (serial is! Map) {
      throw const RemoteAccessException(RemoteErrorCode.protocolError);
    }
    final port = serial['port'];
    final baud = serial['baud'];
    if (port is! String ||
        port.isEmpty ||
        port.length > 512 ||
        baud is! int ||
        baud < 50 ||
        baud > 4000000) {
      throw const RemoteAccessException(RemoteErrorCode.protocolError);
    }
    return RemoteSpawnRequest(
      spawnedBy: open.requesterDeviceId,
      columns: columns,
      rows: rows,
      serialPort: port,
      baudRate: baud,
    );
  }
}
