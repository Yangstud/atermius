import 'api_client.dart';

const _policyPath = '/api/v1/admin/security-policy';

class InstanceSecurityPolicy {
  const InstanceSecurityPolicy({
    required this.cliDeviceLoginEnabled,
    required this.deviceCodeTtlSeconds,
    required this.networkProtectionEnabled,
    required this.failureThreshold,
    required this.banDurationSeconds,
    required this.revision,
    required this.failureWindowSeconds,
  });

  static const deviceCodeTtlRange = (min: 30, max: 3600);
  static const failureThresholdRange = (min: 1, max: 1000);
  static const banDurationRange = (min: 60, max: 86400);

  final bool cliDeviceLoginEnabled;
  final int deviceCodeTtlSeconds;
  final bool networkProtectionEnabled;
  final int failureThreshold;
  final int banDurationSeconds;
  final int revision;
  final int failureWindowSeconds;

  factory InstanceSecurityPolicy.fromJson(Map<String, dynamic> json) =>
      InstanceSecurityPolicy(
        cliDeviceLoginEnabled: json['cli_device_login_enabled'] as bool,
        deviceCodeTtlSeconds: json['device_code_ttl_seconds'] as int,
        networkProtectionEnabled: json['network_protection_enabled'] as bool,
        failureThreshold: json['failure_threshold'] as int,
        banDurationSeconds: json['ban_duration_seconds'] as int,
        revision: json['revision'] as int,
        failureWindowSeconds: json['failure_window_seconds'] as int,
      );
}

typedef NetworkBan = ({String network, int failures, DateTime expires});
typedef NetworkBans = ({List<NetworkBan> items, bool truncated});

extension InstanceSecurityApi on ApiClient {
  Future<InstanceSecurityPolicy> instanceSecurityPolicy() async =>
      InstanceSecurityPolicy.fromJson(await get(_policyPath));

  Future<InstanceSecurityPolicy> updateInstanceSecurityPolicy({
    required int expectedRevision,
    required bool cliDeviceLoginEnabled,
    required int deviceCodeTtlSeconds,
    required bool networkProtectionEnabled,
    required int failureThreshold,
    required int banDurationSeconds,
  }) async => InstanceSecurityPolicy.fromJson(
    await put(_policyPath, {
      'expected_revision': expectedRevision,
      'cli_device_login_enabled': cliDeviceLoginEnabled,
      'device_code_ttl_seconds': deviceCodeTtlSeconds,
      'network_protection_enabled': networkProtectionEnabled,
      'failure_threshold': failureThreshold,
      'ban_duration_seconds': banDurationSeconds,
    }),
  );

  Future<NetworkBans> instanceNetworkBans() async {
    final response = await get('$_policyPath/bans');
    final items = (response['bans'] as List<dynamic>).map((value) {
      final row = value as Map<String, dynamic>;
      return (
        network: row['network'] as String,
        failures: row['failures'] as int,
        expires: DateTime.fromMillisecondsSinceEpoch(
          (row['blocked_until'] as int) * 1000,
          isUtc: true,
        ).toLocal(),
      );
    }).toList();
    return (items: items, truncated: response['truncated'] as bool);
  }

  Future<void> unblockInstanceNetwork(String network) async {
    await post('$_policyPath/bans/unblock', {'network': network});
  }
}
