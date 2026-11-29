import 'dart:async';
import 'dart:convert';

import '../domain/host_operating_system.dart';
import 'ssh_service.dart';

/// Fixed, read-only commands. No host properties, user text, or remote output
/// are ever interpolated into a command, and os-release is read, never sourced.
const hostOperatingSystemUnixCommand =
    "uname -s; printf '\\n__ATERMIUS_RELEASE__\\n'; "
    "if [ -r /etc/os-release ]; then cat /etc/os-release; fi; "
    "printf '\\n__ATERMIUS_KERNEL__\\n'; uname -r; "
    "printf '\\n__ATERMIUS_MACOS__\\n'; sw_vers -productVersion 2>/dev/null; "
    // Products built on a general system, told apart by a file they install.
    "printf '\\n__ATERMIUS_PRODUCT__\\n'; "
    "test -x /usr/bin/pveversion && echo proxmox; "
    "test -x /usr/sbin/proxmox-backup-manager && echo proxmox-backup; "
    "test -e /etc/synoinfo.conf && echo synology; "
    "test -e /data/freenas-v1.db && echo truenas; "
    "test -e /etc/unraid-version && echo unraid; "
    "test -d /etc/openmediavault && echo openmediavault; "
    "test -e /etc/config/qpkg.conf && echo qnap; "
    "test -e /etc/inc/pfsense-utils.inc && echo pfsense; "
    "test -d /usr/local/opnsense && echo opnsense; "
    "test -e /system/build.prop && echo android";
const hostOperatingSystemWindowsCommand = 'cmd /c ver';

typedef HostOperatingSystemExecutor = Future<SshExecResult> Function(
  String command, {
  required SshExecCancellation cancellation,
  required Duration timeout,
  required int maxOutputBytes,
});

/// Outcome of [HostOperatingSystemProbe.detect].
///
/// A [fromBanner] observation is a low-confidence fallback: the SSH
/// identification names the server software, not the whole host system.
class HostOperatingSystemObservation {
  const HostOperatingSystemObservation(this.system, {this.fromBanner = false});
  final HostOperatingSystem? system;
  final bool fromBanner;
}

class HostOperatingSystemProbe {
  HostOperatingSystemProbe({this.timeout = deadline}) {
    if (timeout <= Duration.zero || timeout > deadline) {
      throw ArgumentError.value(timeout, 'timeout');
    }
  }
  final Duration timeout;
  static const maxOutputBytes = 8192;
  static const deadline = Duration(seconds: 6);

  Future<HostOperatingSystemObservation> detect(
    SshConnection connection,
  ) async {
    final observed = await detectWithExecutor(
      (
        command, {
        required cancellation,
        required timeout,
        required maxOutputBytes,
      }) => connection.executeRemoteCommand(
        command,
        cancellation: cancellation,
        timeout: timeout,
        maxOutputBytes: maxOutputBytes,
      ),
    );
    if (observed != null) return HostOperatingSystemObservation(observed);
    // Network gear (Cisco/Juniper/Arista) and other devices without a
    // working exec shell still name themselves in the SSH identification
    // exchanged before authentication. Used only when the exec probe
    // observed nothing.
    return HostOperatingSystemObservation(
      parseHostOperatingSystemBanner(connection.client.remoteVersion ?? ''),
      fromBanner: true,
    );
  }

  /// Invoke only after SSH authentication succeeds. Failure remains local and
  /// never prevents the terminal or file workspace from opening.
  Future<HostOperatingSystem?> detectWithExecutor(
    HostOperatingSystemExecutor execute,
  ) async {
    final cancellation = SshExecCancellation();
    final elapsed = Stopwatch()..start();
    final timer = Timer(timeout, cancellation.cancel);
    try {
      for (final command in [
        hostOperatingSystemUnixCommand,
        hostOperatingSystemWindowsCommand,
      ]) {
        final remaining = timeout - elapsed.elapsed;
        if (cancellation.isCancelled || remaining <= Duration.zero) return null;
        final result =
            await execute(
              command,
              cancellation: cancellation,
              timeout: const Duration(seconds: 3),
              maxOutputBytes: maxOutputBytes,
            ).timeout(
              remaining,
              onTimeout: () {
                cancellation.cancel();
                throw TimeoutException('OS observation deadline');
              },
            );
        if (result.cancelled || result.timedOut || result.execOpenPending) {
          return null;
        }
        if (result.outputTruncated) continue;
        final parsed = parseHostOperatingSystem(result.stdout);
        if (parsed != null) return parsed;
      }
    } on Object {
      /* Informational probe failures are deliberately ignored. */
    } finally {
      timer.cancel();
      cancellation.cancel();
    }
    return null;
  }
}

HostOperatingSystem? parseHostOperatingSystem(
  String output, {
  DateTime? detectedAt,
}) {
  if (output.length > HostOperatingSystemProbe.maxOutputBytes ||
      utf8.encode(output).length > HostOperatingSystemProbe.maxOutputBytes ||
      RegExp(r'[\x00-\x08\x0b\x0c\x0e-\x1f\x7f-\x9f]').hasMatch(output)) {
    return null;
  }
  final now = detectedAt ?? DateTime.now().toUtc();
  final normalized = output.replaceAll('\r\n', '\n');
  final lines = normalized.split('\n').map((s) => s.trim()).toList();
  if (lines.isEmpty) return null;
  final kernel = lines.first;
  HostOperatingSystemFamily? family;
  String? name;
  switch (kernel) {
    case 'Linux':
      family = HostOperatingSystemFamily.linux;
      name = 'Linux';
    case 'Darwin':
      family = HostOperatingSystemFamily.macos;
      name = 'macOS';
    case 'FreeBSD':
      family = HostOperatingSystemFamily.freebsd;
      name = 'FreeBSD';
    case 'OpenBSD':
      family = HostOperatingSystemFamily.openbsd;
      name = 'OpenBSD';
    case 'NetBSD':
      family = HostOperatingSystemFamily.netbsd;
      name = 'NetBSD';
    case 'DragonFly':
      family = HostOperatingSystemFamily.dragonfly;
      name = 'DragonFly BSD';
    case 'SunOS':
      family = HostOperatingSystemFamily.solaris;
      name = 'Solaris';
    case 'AIX':
      family = HostOperatingSystemFamily.aix;
      name = 'AIX';
    case 'VMkernel':
      family = HostOperatingSystemFamily.unix;
      name = 'VMware ESXi';
  }
  if (family == null) {
    final windows = RegExp(
      r'^Microsoft Windows \[[^0-9\]\r\n]{0,32}([0-9][0-9.]{0,63})\]$',
      caseSensitive: false,
    ).firstMatch(normalized.trim());
    if (windows == null) return null;
    return HostOperatingSystem(
      family: HostOperatingSystemFamily.windows,
      displayName: 'Windows',
      version: windows.group(1),
      detectedAt: now,
    );
  }
  String? version;
  String? distribution = kernel == 'VMkernel' ? 'esxi' : null;
  final like = <String>[];
  final idPattern = RegExp(r'^[a-z0-9][a-z0-9._-]{0,63}$');
  final releaseStart = lines.indexOf('__ATERMIUS_RELEASE__');
  final kernelStart = lines.indexOf('__ATERMIUS_KERNEL__');
  final macStart = lines.indexOf('__ATERMIUS_MACOS__');
  final productStart = lines.indexOf('__ATERMIUS_PRODUCT__');
  if (family == HostOperatingSystemFamily.linux &&
      releaseStart >= 0 &&
      kernelStart > releaseStart) {
    final values = <String, String>{};
    for (final line in lines.sublist(releaseStart + 1, kernelStart)) {
      final match = RegExp(r'^(ID|ID_LIKE|PRETTY_NAME|NAME|VERSION_ID)=(.*)$')
          .firstMatch(line);
      if (match == null) continue;
      var value = match.group(2)!;
      if (value.length >= 2 &&
          ((value.startsWith('"') && value.endsWith('"')) ||
              (value.startsWith("'") && value.endsWith("'")))) {
        value = value.substring(1, value.length - 1);
      }
      if (value.isNotEmpty && value.length <= 128 && !value.contains('\\')) {
        values[match.group(1)!] = value;
      }
    }
    final id = values['ID'];
    if (id != null && idPattern.hasMatch(id)) {
      distribution = id;
    }
    for (final base in (values['ID_LIKE'] ?? '').split(' ')) {
      if (idPattern.hasMatch(base) &&
          base != distribution &&
          !like.contains(base) &&
          like.length < HostOperatingSystem.maxDistributionLike) {
        like.add(base);
      }
    }
    name = values['PRETTY_NAME'] ?? values['NAME'] ?? name;
    version = values['VERSION_ID'];
  } else {
    final start = family == HostOperatingSystemFamily.macos
        ? macStart
        : kernelStart;
    if (start >= 0 &&
        start + 1 < lines.length &&
        RegExp(r'^[a-zA-Z0-9][a-zA-Z0-9._+ -]{0,127}$')
            .hasMatch(lines[start + 1])) {
      version = lines[start + 1];
    }
  }
  // A product names the system; what it is built on moves to the bases.
  final product = productStart < 0
      ? null
      : lines
            .skip(productStart + 1)
            .where(hostSystemProducts.containsKey)
            .firstOrNull;
  if (product != null &&
      (productStart > macStart && productStart > kernelStart)) {
    final label = hostSystemProducts[product]!;
    final base = name!;
    if (distribution != null) like.insert(0, distribution);
    if (like.length > HostOperatingSystem.maxDistributionLike) {
      like.removeLast();
    }
    distribution = product;
    name = base == 'Linux' || base == 'FreeBSD' || base.length > 96
        ? label
        : '$label ($base)';
    version = null;
  }
  try {
    return HostOperatingSystem(
      family: family,
      displayName: name!,
      distributionId: distribution,
      distributionLike: like,
      version: version,
      detectedAt: now,
    );
  } on Object {
    return null;
  }
}

/// Identifies a host from the SSH identification string (RFC 4253), the
/// low-confidence fallback when the exec probe yields nothing. The banner
/// names the SSH server software, so only unambiguous device markers and
/// the Debian/Ubuntu/OpenSSH_for_Windows packaging suffixes are trusted;
/// a plain `OpenSSH_…` banner identifies nothing. The SSH software version
/// is deliberately not reported as an operating-system version.
HostOperatingSystem? parseHostOperatingSystemBanner(
  String identification, {
  DateTime? detectedAt,
}) {
  final text = identification.trim();
  if (text.isEmpty ||
      text.length > 255 ||
      RegExp(r'[\x00-\x1f\x7f-\x9f]').hasMatch(text)) {
    return null;
  }
  final lower = text.toLowerCase();
  final hasJuniper = lower.contains('juniper') || lower.contains('junos');
  final hasCisco =
      lower.contains('cisco') ||
      RegExp(r'\b(?:bssh|ios_sshd)\b').hasMatch(lower);
  final hasArista = lower.contains('arista');
  if ((hasJuniper ? 1 : 0) + (hasCisco ? 1 : 0) + (hasArista ? 1 : 0) > 1) {
    // Conflicting device markers: trust none of them.
    return null;
  }
  final now = detectedAt ?? DateTime.now().toUtc();
  HostOperatingSystem system(
    HostOperatingSystemFamily family,
    String name, [
    String? distribution,
  ]) => HostOperatingSystem(
    family: family,
    displayName: name,
    distributionId: distribution,
    detectedAt: now,
  );
  if (hasJuniper) return system(HostOperatingSystemFamily.juniper, 'Junos');
  if (hasCisco) return system(HostOperatingSystemFamily.cisco, 'Cisco');
  if (hasArista) {
    return system(HostOperatingSystemFamily.arista, 'Arista EOS');
  }
  if (lower.contains('openssh_for_windows')) {
    return system(HostOperatingSystemFamily.windows, 'Windows');
  }
  // `SSH-2.0-OpenSSH_8.9p1 Ubuntu-3ubuntu0.10`: the packaging comment names
  // the distribution. Only OpenSSH servers carry these Debian/Ubuntu tags.
  final stripped = text.replaceFirst(RegExp(r'^SSH-[0-9.]+-'), '');
  final space = stripped.indexOf(' ');
  final software = (space < 0 ? stripped : stripped.substring(0, space))
      .toLowerCase();
  final comment = space < 0 ? '' : stripped.substring(space + 1).toLowerCase();
  if (!software.startsWith('openssh')) return null;
  if (comment.contains('ubuntu')) {
    return system(HostOperatingSystemFamily.linux, 'Ubuntu', 'ubuntu');
  }
  if (comment.contains('debian')) {
    return system(HostOperatingSystemFamily.linux, 'Debian', 'debian');
  }
  return null;
}
