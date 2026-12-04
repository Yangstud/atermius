// A socat pseudo-terminal pair standing in for a serial cable (design §23:
// "Linux termios open on a socat pty pair"). Skipped when socat is absent.
import 'dart:async';
import 'dart:io';

class SocatPtyPair {
  SocatPtyPair._(this._process, this._directory, this.first, this.second);

  final Process _process;
  final Directory _directory;

  /// `/dev/pts/N` of each end.
  final String first, second;

  static bool get available {
    if (!Platform.isLinux) return false;
    try {
      return Process.runSync('which', ['socat']).exitCode == 0;
    } catch (_) {
      return false;
    }
  }

  static Future<SocatPtyPair> start() async {
    final directory = await Directory.systemTemp.createTemp('ra-socat-');
    final a = '${directory.path}/a', b = '${directory.path}/b';
    final process = await Process.start('socat', [
      'pty,raw,echo=0,link=$a',
      'pty,raw,echo=0,link=$b',
    ]);
    unawaited(process.stdout.drain<void>());
    unawaited(process.stderr.drain<void>());
    final deadline = DateTime.now().add(const Duration(seconds: 10));
    while (!(Link(a).existsSync() && Link(b).existsSync())) {
      if (DateTime.now().isAfter(deadline)) {
        process.kill();
        throw StateError('socat did not create the pty pair');
      }
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    return SocatPtyPair._(
      process,
      directory,
      Link(a).resolveSymbolicLinksSync(),
      Link(b).resolveSymbolicLinksSync(),
    );
  }

  Future<void> close() async {
    _process.kill();
    await _process.exitCode.timeout(
      const Duration(seconds: 5),
      onTimeout: () => -1,
    );
    try {
      await _directory.delete(recursive: true);
    } catch (_) {}
  }
}

/// Every byte value once, in order.
List<int> allByteValues() => List<int>.generate(256, (i) => i);
