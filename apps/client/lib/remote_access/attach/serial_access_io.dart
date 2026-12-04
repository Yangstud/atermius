import 'dart:io';

import '../../console/local_console_contract.dart';
import '../../console/serial_console_io.dart' as serial;
import '../../console/usb_serial_console.dart';
import '../../console/usb_serial_port_id.dart';
import 'serial_access.dart';

RemoteSerialAccess platformRemoteSerialAccess() => const _IoSerialAccess();

class _IoSerialAccess implements RemoteSerialAccess {
  const _IoSerialAccess();

  @override
  Future<List<RemoteSerialCandidate>> ports() async {
    if (Platform.isAndroid) return _usbPorts();
    if (!Platform.isWindows && !Platform.isMacOS && !Platform.isLinux) {
      return const [];
    }
    final paths = await serial.availableDesktopSerialPorts();
    return [
      for (final path in paths.take(remoteSerialPortLimit))
        RemoteSerialCandidate(path, _desktopLabel(path)),
    ];
  }

  @override
  Future<bool> usable(String path) async {
    if (Platform.isWindows) {
      return normalizeWindowsSerialPort(path) != null;
    }
    if (Platform.isLinux) {
      return isLinuxSerialDevicePath(
            path,
            includePseudoTerminals: serial.serialPseudoTerminalsListed,
          ) &&
          serial.probeSerialDevice(path);
    }
    if (Platform.isMacOS) {
      return path.startsWith('/dev/cu.') && serial.probeSerialDevice(path);
    }
    if (Platform.isAndroid) {
      for (final port in await _usbPorts()) {
        if (port.path == path) return port.available;
      }
    }
    return false;
  }

  @override
  LocalConsole open(String path, int baudRate) => serial.openSerialConsole(
    path,
    baudRate: baudRate,
    allowPermissionPrompt: false,
  );

  static String _desktopLabel(String path) {
    if (path.startsWith('/dev/serial/by-id/')) {
      return path.substring('/dev/serial/by-id/'.length);
    }
    if (path.startsWith('/dev/')) return path.substring(5);
    return path;
  }

  static Future<List<RemoteSerialCandidate>> _usbPorts() async {
    final UsbSerialAdapterList list;
    try {
      list = await UsbSerialBridge.instance.list();
    } catch (_) {
      return const [];
    }
    final out = <RemoteSerialCandidate>[];
    for (final adapter in list.adapters) {
      final name =
          adapter.product ??
          adapter.manufacturer ??
          '${adapter.vendorId.toRadixString(16).padLeft(4, '0')}:'
              '${adapter.productId.toRadixString(16).padLeft(4, '0')}';
      for (var port = 0; port < adapter.ports; port++) {
        final UsbSerialPortId id;
        try {
          id = adapter.portId(port);
        } on FormatException {
          continue;
        }
        out.add(
          RemoteSerialCandidate(
            id.toString(),
            adapter.ports > 1 ? '$name #$port' : name,
            available: adapter.permission,
          ),
        );
        if (out.length >= remoteSerialPortLimit) return out;
      }
    }
    return out;
  }
}
