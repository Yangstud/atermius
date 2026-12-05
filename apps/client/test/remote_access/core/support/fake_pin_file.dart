// A stand-in for C1's pin.json (enabled, PIN, generation), shared by every
// instance of a device: in memory within one process, or as a file under
// the `pin` ProcessFileLock so a second process can change it. Pure Dart.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:aterm_client/platform/process_file_lock.dart';

class FakePinRecord {
  const FakePinRecord({
    this.enabled = false,
    this.pin = '',
    this.generation = 0,
    this.lockedUntil,
  });

  final bool enabled;
  final String pin;
  final int generation;

  /// End of a temporary lockout (§7.11); it does not bump the generation.
  final DateTime? lockedUntil;

  /// Every set, change, disable and reset bumps the generation (§7.10).
  FakePinRecord copyWith({bool? enabled, String? pin}) => FakePinRecord(
    enabled: enabled ?? this.enabled,
    pin: pin ?? this.pin,
    generation: generation + 1,
  );

  /// The record locked until [until] after wrong PINs.
  FakePinRecord lockedTill(DateTime until) => FakePinRecord(
    enabled: enabled,
    pin: pin,
    generation: generation,
    lockedUntil: until,
  );

  Map<String, Object?> toJson() => {
    'enabled': enabled,
    'pin': pin,
    'generation': generation,
    if (lockedUntil != null)
      'locked_until': lockedUntil!.toUtc().toIso8601String(),
  };

  static FakePinRecord parse(String? text) {
    if (text == null || text.isEmpty) return const FakePinRecord();
    final json = jsonDecode(text) as Map<String, Object?>;
    final until = json['locked_until'];
    return FakePinRecord(
      enabled: json['enabled'] == true,
      pin: json['pin'] as String? ?? '',
      generation: json['generation'] as int? ?? 0,
      lockedUntil: until is String ? DateTime.tryParse(until) : null,
    );
  }
}

abstract class FakePinStore {
  factory FakePinStore.memory() = _MemoryPinStore;
  factory FakePinStore.file(String directory) = FilePinStore;

  Future<FakePinRecord> read();
  Future<void> update(FakePinRecord Function(FakePinRecord current) change);
  Stream<FakePinRecord> get changes;
}

class _MemoryPinStore implements FakePinStore {
  FakePinRecord _record = const FakePinRecord();
  final _changes = StreamController<FakePinRecord>.broadcast();

  @override
  Future<FakePinRecord> read() async => _record;

  @override
  Future<void> update(
    FakePinRecord Function(FakePinRecord current) change,
  ) async {
    _record = change(_record);
    _changes.add(_record);
  }

  @override
  Stream<FakePinRecord> get changes => _changes.stream;
}

class FilePinStore implements FakePinStore {
  FilePinStore(this.directory) : _lock = ProcessFileLock(Directory(directory));

  final String directory;
  final ProcessFileLock _lock;
  StreamController<FakePinRecord>? _controller;
  Timer? _poll;
  String? _last;

  File get _file => File('$directory/fake-pin.json');

  @override
  Future<FakePinRecord> read() async {
    final file = _file;
    return FakePinRecord.parse(
      await file.exists() ? await file.readAsString() : null,
    );
  }

  /// ProcessFileLock wants a local writer queue per directory.
  static final Map<String, Future<void>> _tails = {};

  @override
  Future<void> update(FakePinRecord Function(FakePinRecord current) change) {
    final previous = _tails[directory] ?? Future<void>.value();
    final result = previous.then((_) => _update(change));
    _tails[directory] = result.catchError((Object _) {});
    return result;
  }

  Future<void> _update(FakePinRecord Function(FakePinRecord current) change) =>
      _lock.run('pin', () async {
        final next = change(await read());
        final temp = File('${_file.path}.tmp');
        await temp.writeAsString(jsonEncode(next.toJson()), flush: true);
        await temp.rename(_file.path);
        _deliver(jsonEncode(next.toJson()));
      });

  void _deliver(String text) {
    if (text == _last) return;
    _last = text;
    _controller?.add(FakePinRecord.parse(text));
  }

  @override
  Stream<FakePinRecord> get changes {
    final controller = _controller ??= StreamController.broadcast(
      onListen: () {
        _poll = Timer.periodic(const Duration(milliseconds: 100), (_) async {
          final file = _file;
          if (!await file.exists()) return;
          try {
            _deliver(await file.readAsString());
          } on FileSystemException {
            // Mid-rename; the next poll reads it.
          }
        });
      },
      onCancel: () {
        _poll?.cancel();
        _poll = null;
      },
    );
    return controller.stream;
  }
}
