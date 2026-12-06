import 'dart:convert';
import 'dart:io';

import 'package:path_provider/path_provider.dart';

import 'icloud_sync_store.dart';

class FileICloudSyncCheckpointStore implements ICloudSyncCheckpointStore {
  FileICloudSyncCheckpointStore({Future<Directory> Function()? directory})
    : _directory = directory ?? getApplicationSupportDirectory;

  final Future<Directory> Function() _directory;

  Future<File> _file() async =>
      File('${(await _directory()).path}/icloud-sync-checkpoint-v1.json');

  @override
  Future<ICloudSyncCheckpoint> read() async {
    try {
      final file = await _file();
      if (!await file.exists()) return const ICloudSyncCheckpoint();
      if (await file.length() > 8 * 1024 * 1024) {
        return const ICloudSyncCheckpoint();
      }
      final decoded = jsonDecode(await file.readAsString());
      if (decoded is! Map<String, dynamic>) {
        return const ICloudSyncCheckpoint();
      }
      return ICloudSyncCheckpoint.fromJson(decoded);
    } on Object {
      return const ICloudSyncCheckpoint();
    }
  }

  @override
  Future<void> write(ICloudSyncCheckpoint checkpoint) async {
    final file = await _file();
    await file.parent.create(recursive: true);
    final temporary = await file.parent.createTemp('.icloud-sync-checkpoint-');
    try {
      final candidate = File('${temporary.path}/value.json');
      await candidate.writeAsString(
        jsonEncode(checkpoint.toJson()),
        flush: true,
      );
      await candidate.rename(file.path);
    } finally {
      try {
        await temporary.delete(recursive: true);
      } on Object {
        // Best-effort cleanup of temp directory.
      }
    }
  }

  @override
  Future<void> clear() async {
    try {
      final file = await _file();
      if (await file.exists()) await file.delete();
    } on Object {
      // Ignore missing or concurrently removed file.
    }
  }
}

ICloudSyncCheckpointStore createCheckpointStore() =>
    FileICloudSyncCheckpointStore();
