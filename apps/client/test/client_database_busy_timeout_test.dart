import 'dart:async';
import 'dart:io';

import 'package:aterm_client/storage/client_database_connection_native.dart';
import 'package:drift/drift.dart' hide isNull, isNotNull;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';

class _Db extends GeneratedDatabase {
  _Db(super.executor);

  @override
  Iterable<TableInfo<Table, Object?>> get allTables => const [];

  @override
  int get schemaVersion => 1;
}

_Db _open(File file, {required bool withHandler}) => _Db(
  NativeDatabase.createInBackground(
    file,
    setup: withHandler
        ? (database) => database.busyHandler = clientDatabaseBusyHandler()
        : null,
  ),
);

/// Two windows: one holds the write lock for a while, the other writes.
Future<Object?> _writeWhileOtherHoldsTheLock(File file, bool withHandler) async {
  final holder = _open(file, withHandler: withHandler);
  final other = _open(file, withHandler: withHandler);
  try {
    await holder.customStatement('CREATE TABLE IF NOT EXISTS t (x INTEGER)');
    await other.customSelect('SELECT count(*) FROM t').get();
    final locked = Completer<void>();
    final hold = holder.transaction(() async {
      await holder.customStatement('INSERT INTO t VALUES (1)');
      locked.complete();
      await Future<void>.delayed(const Duration(milliseconds: 1500));
    });
    await locked.future;
    Object? error;
    try {
      await other.customStatement('INSERT INTO t VALUES (2)');
    } catch (e) {
      error = e;
    }
    await hold;
    return error;
  } finally {
    await holder.close();
    await other.close();
  }
}

void main() {
  late Directory dir;
  setUp(() => dir = Directory.systemTemp.createTempSync('busy-handler'));
  tearDown(() => dir.deleteSync(recursive: true));

  test('a second window waits for the write lock instead of failing', () async {
    final file = File('${dir.path}/client.sqlite');
    expect(await _writeWhileOtherHoldsTheLock(file, true), isNull);
    final check = _open(file, withHandler: true);
    final rows = await check.customSelect('SELECT x FROM t ORDER BY x').get();
    await check.close();
    expect(rows.map((r) => r.read<int>('x')), [1, 2]);
  });

  test('without the handler the same write fails with "database is locked"', () async {
    final error = await _writeWhileOtherHoldsTheLock(
      File('${dir.path}/plain.sqlite'),
      false,
    );
    expect('$error', contains('database is locked'));
  });

  test('the handler keeps retrying within the timeout', () {
    final handler = clientDatabaseBusyHandler();
    expect(handler(0), isTrue);
    expect(handler(1), isTrue);
  });
}
