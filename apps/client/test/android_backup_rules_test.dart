import 'dart:io';

import 'package:aterm_client/platform/app_background_store.dart';
import 'package:aterm_client/remote_access/contracts.dart';
import 'package:flutter_test/flutter_test.dart';

const _rules = 'android/app/src/main/res/xml';

/// The `<exclude>` entries of [xml] as `domain:path`, comments removed.
Set<String> _excludes(String xml) {
  final plain = xml.replaceAll(RegExp(r'<!--.*?-->', dotAll: true), '');
  return {
    for (final match in RegExp(r'<exclude\b([^>]*)/>').allMatches(plain))
      '${_attribute(match[1]!, 'domain')}:${_attribute(match[1]!, 'path')}',
  };
}

String? _attribute(String attributes, String name) =>
    RegExp('\\b$name="([^"]*)"').firstMatch(attributes)?[1];

String _section(String xml, String tag) {
  final match = RegExp(
    '<$tag>(.*?)</$tag>',
    dotAll: true,
  ).firstMatch(xml.replaceAll(RegExp(r'<!--.*?-->', dotAll: true), ''));
  expect(match, isNotNull, reason: tag);
  return match![1]!;
}

void main() {
  // Device-local files that must never reach another device through a
  // backup or a device transfer (design §16), and their lock files.
  final required = {
    'file:${RemoteAccessProtocol.storageDirectory}/',
    'file:$appBackgroundFileName',
    'file:$appBackgroundLockFileName',
    'file:app-background-resident-v1.lock',
    'file:connection-source-ack-v1.json',
    'file:connection-source-ack-v1.lock',
    // Background / Auto Start as mirrored for the boot receiver.
    'sharedpref:atermius_background.xml',
    // Unchanged MCP entries.
    'file:mcp-access-v1/',
    'file:mcp-token-v1.json',
    'file:mcp-listen-v1.json',
  };

  test('the storage names are the ones the rules exclude', () {
    expect(RemoteAccessProtocol.storageDirectory, 'remote-access-v1');
    expect(appBackgroundFileName, 'app-background-v1.json');
    expect(appBackgroundLockFileName, 'app-background-v1.lock');
  });

  test('full-backup rules (Android 11 and lower) exclude every device-local '
      'file and the mirrored preferences', () {
    final xml = File('$_rules/backup_rules.xml').readAsStringSync();
    expect(_excludes(xml), containsAll(required));
  });

  for (final section in ['cloud-backup', 'device-transfer']) {
    test('data-extraction rules ($section) exclude every device-local file '
        'and the mirrored preferences', () {
      final xml = File('$_rules/data_extraction_rules.xml').readAsStringSync();
      expect(_excludes(_section(xml, section)), containsAll(required));
    });
  }

  test('the manifest uses both rule files', () {
    final manifest = File('android/app/src/main/AndroidManifest.xml')
        .readAsStringSync();
    expect(manifest, contains('android:fullBackupContent="@xml/backup_rules"'));
    expect(
      manifest,
      contains('android:dataExtractionRules="@xml/data_extraction_rules"'),
    );
  });

  test('the boot receiver and the background agent are not exported', () {
    final manifest = File('android/app/src/main/AndroidManifest.xml')
        .readAsStringSync();
    for (final component in ['.BootReceiver', '.BackgroundAgentService']) {
      final declaration = RegExp(
        'android:name="${RegExp.escape(component)}"[^>]*>',
      ).firstMatch(manifest);
      expect(declaration, isNotNull, reason: component);
      expect(
        declaration![0],
        contains('android:exported="false"'),
        reason: component,
      );
    }
    expect(manifest, isNot(contains('McpForegroundService')));
    expect(manifest, contains('android.permission.RECEIVE_BOOT_COMPLETED'));
  });
}
