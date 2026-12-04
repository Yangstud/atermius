// Target side of `list.serial_ports` (protocol §14.6): this device's serial
// ports with `available` (Android: USB access already granted, never asked)
// and `busy` (open in a tab here), then CLOSE `closed`.
import 'dart:convert';

import '../contracts.dart';
import 'remote_tab_binding.dart';
import 'serial_access.dart';
import 'terminal_attach_handler.dart';

/// ACCEPT is one sealed frame; the list stays well inside it.
const _listBudgetBytes = 24 * 1024;

class SerialPortsHandler implements RemoteChannelHandler {
  SerialPortsHandler(this.attachments);

  final RemoteTerminalAttachments attachments;

  @override
  String get kind => RemoteChannelKind.listSerialPorts;

  @override
  Future<RemoteChannelAcceptance> accept(RemoteInboundOpen open) async {
    if (open.serverTerminated) {
      throw const RemoteAccessException(RemoteErrorCode.unsupportedKind);
    }
    final host = attachments.host;
    final ports = host.serialSupported
        ? await host.serialPorts()
        : const <RemoteSerialPort>[];
    final listed = <Map<String, Object?>>[];
    var used = 0;
    for (final port in ports.take(remoteSerialPortLimit)) {
      final entry = {
        'path': port.path,
        'label': _clip(port.label, 64),
        'available': port.available,
        'busy': port.busy,
      };
      used += utf8.encode(jsonEncode(entry)).length + 1;
      if (port.path.length > 512 || used > _listBudgetBytes) break;
      listed.add(entry);
    }
    return RemoteChannelAcceptance(
      info: {'ports': listed},
      window: 65536,
      run: (channel) async {
        if (!channel.isClosed) {
          await channel.close(RemoteAttachCloseCode.closed);
        }
      },
    );
  }

  static String _clip(String text, int max) {
    final runes = text.runes.toList();
    return runes.length <= max ? text : String.fromCharCodes(runes.take(max));
  }
}
