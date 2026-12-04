import 'dart:async';

import 'package:flutter/material.dart';

import '../app_controller.dart';
import '../domain/models.dart';
import '../l10n/l10n.dart';
import '../ssh/cloud_ssh.dart';
import '../platform/server_hosted.dart';
import 'app_motion.dart';
import 'app_notice.dart';

Future<void> connectHostWithCloudChoice(
  BuildContext context,
  AppController app,
  HostRecord host,
) async {
  host = app.hosts.where((saved) => saved.id == host.id).firstOrNull ?? host;
  if (!app.canStartCloudSsh(host)) {
    await app.openTerminalTab(host);
    return;
  }
  if (serverHostedClient) {
    await app.openServerSyncTab(host);
    return;
  }
  final vaultId = app.currentVaultId;
  final accountId = app.session?.accountId;
  final api = app.api;
  final generation = app.vaultSelectionGeneration;
  bool current() =>
      !app.workspaceLocked &&
      app.currentVaultId == vaultId &&
      app.session?.accountId == accountId &&
      app.vaultSelectionGeneration == generation &&
      identical(app.api, api);

  if (host.prefersCloudSsh case final cloud?) {
    if (cloud) {
      await app.openServerSyncTab(host);
    } else {
      await app.openTerminalTab(host);
    }
    return;
  }
  final preferCloud = await app.prefersCloudSsh();
  if (!context.mounted || !current()) return;
  if (preferCloud && app.canStartCloudSsh(host)) {
    await app.openServerSyncTab(host);
    return;
  }
  final cloud = await showAppDialog<bool>(
    context: context,
    builder: (context) => AlertDialog(
      title: Text(context.l10n.cloudSshConnectTitle),
      content: Text(
        '${context.l10n.cloudSshTrustNotice}\n\n${context.l10n.cloudSshRememberChoice}',
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: Text(context.l10n.cancel),
        ),
        TextButton(
          key: const ValueKey('ssh-connect-device'),
          onPressed: () => Navigator.pop(context, false),
          child: Text(context.l10n.cloudSshDirect),
        ),
        FilledButton(
          key: const ValueKey('ssh-connect-cloud'),
          onPressed: () => Navigator.pop(context, true),
          child: Text(context.l10n.cloudSshStart),
        ),
      ],
    ),
  );
  if (cloud == null || !context.mounted || !current()) return;
  await app.rememberHostCloudSshChoice(host, cloud);
  if (!context.mounted || !current()) return;
  if (cloud) {
    await app.openServerSyncTab(host);
  } else {
    await app.openTerminalTab(host);
  }
}

Future<void> confirmEndCloudSshTab(
  BuildContext context,
  AppController app,
  String id,
) async {
  final tab = app.terminalTabFor(id);
  if (tab?.canEndCloudSsh != true) return;
  final end = await showAppDialog<bool>(
    context: context,
    builder: (context) => AlertDialog(
      title: Text(context.l10n.cloudSshCloseTitle),
      content: Text(context.l10n.cloudSshCloseNotice),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: Text(context.l10n.cancel),
        ),
        FilledButton(
          key: const ValueKey('cloud-ssh-end'),
          onPressed: () => Navigator.pop(context, true),
          style: FilledButton.styleFrom(
            backgroundColor: Theme.of(context).colorScheme.error,
            foregroundColor: Theme.of(context).colorScheme.onError,
          ),
          child: Text(context.l10n.cloudSshCloseWindow),
        ),
      ],
    ),
  );
  if (end != true ||
      !context.mounted ||
      !identical(app.terminalTabFor(id), tab)) {
    return;
  }
  await app.endCloudSshTab(id);
}

class CloudSshConnectionSetting extends StatefulWidget {
  const CloudSshConnectionSetting({super.key, required this.app});

  final AppController app;

  @override
  State<CloudSshConnectionSetting> createState() =>
      _CloudSshConnectionSettingState();
}

class _CloudSshConnectionSettingState extends State<CloudSshConnectionSetting> {
  late final _initialValue = widget.app.prefersCloudSsh();
  bool? _savedValue;
  bool _saving = false;

  Future<void> _save(bool value) async {
    setState(() => _saving = true);
    try {
      await widget.app.setPrefersCloudSsh(value);
      if (mounted) setState(() => _savedValue = value);
    } catch (error) {
      if (mounted) AppNotices.of(context).show(widget.app.friendlyError(error));
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  @override
  Widget build(BuildContext context) => FutureBuilder<bool>(
    future: _initialValue,
    builder: (context, snapshot) => SwitchListTile(
      key: const ValueKey('cloud-ssh-default-switch'),
      contentPadding: EdgeInsets.zero,
      title: Text(context.l10n.cloudSshDefaultTitle),
      subtitle: Text(context.l10n.cloudSshDefaultDescription),
      value: _savedValue ?? snapshot.data ?? false,
      onChanged: snapshot.hasData && !_saving ? _save : null,
    ),
  );
}

/// Supplies running cloud windows to the ordinary Host list.
class CloudSshHostList extends StatefulWidget {
  const CloudSshHostList({super.key, required this.app, required this.builder});
  final AppController app;
  final Widget Function(BuildContext, List<CloudSshSession>) builder;

  @override
  State<CloudSshHostList> createState() => _CloudSshHostListState();
}

class _CloudSshHostListState extends State<CloudSshHostList> {
  List<CloudSshSession> _sessions = [];
  Timer? _timer;
  bool _loading = false;

  @override
  void initState() {
    super.initState();
    unawaited(_refresh());
    _timer = Timer.periodic(
      const Duration(seconds: 5),
      (_) => unawaited(_refresh()),
    );
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  Future<void> _refresh() async {
    final app = widget.app;
    if (_loading || app.workspaceLocked || !app.cloudSshAvailable) return;
    _loading = true;
    final vault = app.currentVaultId;
    final account = app.session?.accountId;
    final generation = app.vaultSelectionGeneration;
    final api = app.api!;
    bool current() =>
        mounted &&
        !app.workspaceLocked &&
        app.currentVaultId == vault &&
        app.session?.accountId == account &&
        app.vaultSelectionGeneration == generation &&
        identical(app.api, api);
    try {
      final sessions = await CloudSshApi(api, vault).list();
      if (current()) {
        setState(
          () => _sessions = sessions
              .where((session) => session.state == 'running')
              .toList(),
        );
      }
    } catch (_) {
      // Keep the last successful snapshot during a temporary network outage.
    } finally {
      _loading = false;
    }
  }

  @override
  Widget build(BuildContext context) => widget.builder(context, _sessions);
}

/// Re-enters the window behind an ordinary Host card. Multiple windows keep
/// their existing chooser, including the action to create another window.
Future<void> openRunningCloudSshHost(
  BuildContext context,
  AppController app,
  HostRecord host,
  List<CloudSshSession> windows,
) async {
  if (windows.isEmpty) return;
  if (windows.length == 1) {
    await app.joinCloudSshSession(windows.single);
    return;
  }
  final vault = app.currentVaultId;
  final account = app.session?.accountId;
  final generation = app.vaultSelectionGeneration;
  final api = app.api;
  final selection = await showAppDialog<String>(
    context: context,
    builder: (context) => AlertDialog(
      title: Text(context.l10n.cloudSshChooseWindow),
      content: SizedBox(
        width: 420,
        child: ListView(
          shrinkWrap: true,
          children: [
            for (final window in windows)
              ListTile(
                key: ValueKey('cloud-ssh-window-${window.id}'),
                leading: const Icon(Icons.terminal),
                title: Text(window.windowName),
                onTap: () => Navigator.pop(context, window.id),
              ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: Text(context.l10n.cancel),
        ),
        if (app.canStartCloudSsh(host))
          FilledButton(
            onPressed: () => Navigator.pop(context, 'new'),
            child: Text(context.l10n.cloudSshNewWindow),
          ),
      ],
    ),
  );
  if (!context.mounted ||
      selection == null ||
      app.workspaceLocked ||
      app.currentVaultId != vault ||
      app.session?.accountId != account ||
      app.vaultSelectionGeneration != generation ||
      !identical(app.api, api)) {
    return;
  }
  if (selection == 'new') {
    await app.openCloudSshTab(host);
  } else {
    final session = windows.where((s) => s.id == selection).firstOrNull;
    if (session != null) await app.joinCloudSshSession(session);
  }
}
