import 'dart:async';

import 'package:flutter/material.dart';

import '../app_controller.dart';
import '../domain/models.dart';
import '../l10n/l10n.dart';
import '../ssh/cloud_ssh.dart';
import 'app_notice.dart';
import 'app_motion.dart';

Future<void> connectHostWithCloudChoice(
  BuildContext context,
  AppController app,
  HostRecord host,
) async {
  if (!app.cloudSshAvailable ||
      host.protocol != HostProtocol.ssh ||
      host.jumpHostId != null ||
      host.portForwardProfiles.isNotEmpty) {
    await app.openTerminalTab(host);
    return;
  }
  final vaultId = app.currentVaultId;
  final accountId = app.session?.accountId;
  final cloud = await showAppDialog<bool>(
    context: context,
    builder: (context) => AlertDialog(
      title: Text(context.l10n.cloudSshConnectTitle),
      content: Text(context.l10n.cloudSshTrustNotice),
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
  if (cloud == null ||
      !context.mounted ||
      app.workspaceLocked ||
      app.currentVaultId != vaultId ||
      app.session?.accountId != accountId) {
    return;
  }
  if (cloud) {
    await app.openCloudSshTab(host);
  } else {
    await app.openTerminalTab(host);
  }
}

/// True only when a cloud window was explicitly closed. Cancel and repeated
/// close clicks share a single dialog in the owning shell.
Future<bool> closeCloudSshTab(
  BuildContext context,
  AppController app,
  String id,
) async {
  final tab = app.terminalTabFor(id);
  if (tab?.cloudSession == null || tab!.cloudEnded) return true;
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
        TextButton(
          key: const ValueKey('cloud-ssh-end'),
          onPressed: () => Navigator.pop(context, true),
          child: Text(context.l10n.cloudSshEnd),
        ),
        FilledButton(
          key: const ValueKey('cloud-ssh-keep'),
          onPressed: () => Navigator.pop(context, false),
          child: Text(context.l10n.cloudSshKeepRunning),
        ),
      ],
    ),
  );
  if (end == null ||
      !context.mounted ||
      !identical(app.terminalTabFor(id), tab)) {
    return false;
  }
  if (end) {
    await app.endCloudSshTab(id);
  } else {
    await app.closeTerminalTab(id);
  }
  return false; // Already handled; the caller must not close a second time.
}

class CloudSshRunningSection extends StatefulWidget {
  const CloudSshRunningSection({super.key, required this.app});
  final AppController app;
  @override
  State<CloudSshRunningSection> createState() => _CloudSshRunningSectionState();
}

class _CloudSshRunningSectionState extends State<CloudSshRunningSection> {
  List<CloudSshSession> _sessions = [];
  String? _error;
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
    try {
      final sessions = await CloudSshApi(app.api!, vault).list();
      if (mounted &&
          app.currentVaultId == vault &&
          app.session?.accountId == account) {
        setState(() {
          _sessions = sessions;
          _error = null;
        });
      }
    } catch (error) {
      if (mounted &&
          app.currentVaultId == vault &&
          app.session?.accountId == account) {
        setState(() => _error = app.friendlyError(error));
      }
    } finally {
      _loading = false;
    }
  }

  Future<void> _enter(CloudSshSession session) async {
    try {
      await widget.app.joinCloudSshSession(session);
    } catch (error) {
      if (mounted) AppNotices.of(context).show(widget.app.friendlyError(error));
    }
  }

  Future<void> _choose(List<CloudSshSession> windows) async {
    final host = widget.app.hosts
        .where((h) => h.id == windows.first.hostId)
        .firstOrNull;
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
          if (host != null)
            FilledButton(
              onPressed: () => Navigator.pop(context, 'new'),
              child: Text(context.l10n.cloudSshNewWindow),
            ),
        ],
      ),
    );
    if (!mounted || selection == null) return;
    if (selection == 'new' && host != null) {
      try {
        await widget.app.openCloudSshTab(host);
      } catch (error) {
        if (mounted) {
          AppNotices.of(context).show(widget.app.friendlyError(error));
        }
      }
    } else {
      final session = windows.where((s) => s.id == selection).firstOrNull;
      if (session != null) await _enter(session);
    }
  }

  @override
  Widget build(BuildContext context) {
    if (!widget.app.cloudSshAvailable) return const SizedBox.shrink();
    final grouped = <String, List<CloudSshSession>>{};
    for (final session in _sessions) {
      (grouped[session.hostId] ??= []).add(session);
    }
    return Card(
      key: const ValueKey('cloud-ssh-running'),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                const Icon(Icons.cloud_outlined, size: 20),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    context.l10n.cloudSshRunning,
                    style: Theme.of(context).textTheme.titleSmall,
                  ),
                ),
                IconButton(
                  onPressed: _refresh,
                  tooltip: context.l10n.refresh,
                  icon: const Icon(Icons.refresh, size: 18),
                ),
              ],
            ),
            if (_error != null) Text(_error!),
            if (grouped.isEmpty && _error == null)
              Padding(
                padding: const EdgeInsets.only(bottom: 8),
                child: Text(context.l10n.cloudSshEmpty),
              ),
            for (final windows in grouped.values)
              ListTile(
                key: ValueKey('cloud-ssh-host-${windows.first.hostId}'),
                contentPadding: EdgeInsets.zero,
                title: Text(windows.first.hostName),
                subtitle: Text(
                  windows.length == 1
                      ? windows.first.windowName
                      : context.l10n.cloudSshChooseWindow,
                ),
                trailing: Text('${windows.length}'),
                onTap: () => windows.length == 1
                    ? _enter(windows.first)
                    : _choose(windows),
              ),
          ],
        ),
      ),
    );
  }
}
