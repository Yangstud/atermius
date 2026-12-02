import 'package:flutter/material.dart';

import '../domain/models.dart';
import '../l10n/l10n.dart';
import '../ssh/scp_transfer_types.dart';
import 'app_density.dart';
import 'host_search_palette.dart';
import 'host_system_icon.dart';
import 'page_kit.dart';

/// Home destination for launching the same file tabs as an SSH session.
class FilesHostPage extends StatefulWidget {
  const FilesHostPage({
    super.key,
    required this.hosts,
    required this.onOpen,
    required this.onShowHosts,
    required this.errorText,
  });

  final List<HostRecord> hosts;
  final Future<void> Function(HostRecord, SshTransferProtocol) onOpen;
  final VoidCallback onShowHosts;
  final String Function(Object) errorText;

  @override
  State<FilesHostPage> createState() => _FilesHostPageState();
}

class _FilesHostPageState extends State<FilesHostPage> {
  var _protocol = SshTransferProtocol.sftp;
  var _query = '';
  String? _opening;
  String? _error;

  Future<void> _open(HostRecord host) async {
    if (_opening != null) return;
    setState(() {
      _opening = host.id;
      _error = null;
    });
    try {
      await widget.onOpen(host, _protocol);
    } catch (error) {
      if (mounted) setState(() => _error = widget.errorText(error));
    } finally {
      if (mounted) setState(() => _opening = null);
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final padding = AppDensity.of(context).pagePadding;
    final sshHosts = widget.hosts.where(
      (host) => host.protocol == HostProtocol.ssh,
    );
    final matches = rankHostSearchMatches(
      sshHosts
          .where(
            (host) => [
              host.name,
              host.address,
              host.username,
              host.endpoint,
              ...host.tags,
            ].any((field) => field.toLowerCase().contains(_query)),
          )
          .toList(),
      _query,
    );
    return CustomScrollView(
      key: const PageStorageKey('files-host-page'),
      slivers: [
        SliverPadding(
          padding: padding.copyWith(bottom: 0),
          sliver: SliverList.list(
            children: [
              PageHeader(
                title: l10n.files,
                subtitle: l10n.chooseAHost,
                actions: [
                  SegmentedButton<SshTransferProtocol>(
                    showSelectedIcon: false,
                    segments: const [
                      ButtonSegment(
                        value: SshTransferProtocol.sftp,
                        label: Text('SFTP'),
                      ),
                      ButtonSegment(
                        value: SshTransferProtocol.scp,
                        label: Text('SCP'),
                      ),
                    ],
                    selected: {_protocol},
                    onSelectionChanged: _opening == null
                        ? (selection) =>
                              setState(() => _protocol = selection.single)
                        : null,
                  ),
                ],
              ),
              const SizedBox(height: 12),
              if (sshHosts.isNotEmpty)
                TextField(
                  key: const ValueKey('files-host-search'),
                  decoration: InputDecoration(
                    prefixIcon: const Icon(Icons.search),
                    hintText: l10n.temporaryJumpPickerSearch,
                  ),
                  onChanged: (value) =>
                      setState(() => _query = value.trim().toLowerCase()),
                ),
              if (_error case final error?)
                Padding(
                  padding: const EdgeInsets.symmetric(vertical: 8),
                  child: Text(
                    error,
                    style: TextStyle(
                      color: Theme.of(context).colorScheme.error,
                    ),
                  ),
                ),
              if (sshHosts.isEmpty) ...[
                Text(l10n.r7ForwardNoHosts),
                Align(
                  alignment: AlignmentDirectional.centerStart,
                  child: TextButton(
                    onPressed: widget.onShowHosts,
                    child: Text(l10n.hosts),
                  ),
                ),
              ] else if (matches.isEmpty)
                Padding(
                  padding: const EdgeInsets.only(top: 16),
                  child: Text(l10n.noMatchingHosts),
                ),
            ],
          ),
        ),
        SliverPadding(
          padding: padding.copyWith(
            top: 8,
            bottom: padding.bottom + MediaQuery.paddingOf(context).bottom,
          ),
          sliver: SliverList.builder(
            itemCount: matches.length,
            itemBuilder: (context, index) {
              final host = matches[index];
              return ListTile(
                key: ValueKey('files-host-${host.id}'),
                leading: HostSystemIcon(host: host),
                title: Text(
                  host.name,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
                subtitle: Text(
                  host.username.isEmpty
                      ? host.endpoint
                      : '${host.username}@${host.endpoint}',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
                trailing: _opening == host.id
                    ? const SizedBox.square(
                        dimension: 20,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      )
                    : const Icon(Icons.chevron_right),
                onTap: _opening == null ? () => _open(host) : null,
              );
            },
          ),
        ),
      ],
    );
  }
}
