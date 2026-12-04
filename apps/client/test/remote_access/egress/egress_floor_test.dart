// The target's egress floor (design I13, protocol §14.1; gate G10).
import 'package:aterm_client/remote_access/egress/egress_floor.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('refused', () {
    for (final address in [
      '169.254.169.254', // AWS/GCP/Azure metadata
      '100.100.100.200', // Alibaba metadata
      'fd00:ec2::254', // AWS IPv6 metadata
      '::ffff:169.254.169.254', // IPv4-mapped metadata
      '::ffff:100.100.100.200',
      '::ffff:0:169.254.169.254', // IPv4-translated
      '64:ff9b::a9fe:a9fe', // NAT64 of 169.254.169.254
      '::169.254.169.254', // IPv4-compatible
      '224.0.0.1', // multicast
      '239.255.255.250',
      'ff02::1', // IPv6 multicast
      'ff05::1:3',
      '::ffff:224.0.0.1',
      '255.255.255.255', // broadcast
      '0.0.0.0', // unspecified
      '0.1.2.3',
      '::', // IPv6 unspecified
      '::ffff:0.0.0.0',
      '[fd00:ec2::254]',
    ]) {
      test(address, () {
        expect(remoteEgressLiteralForbidden(address), isTrue);
        expect(
          remoteEgressAddressForbidden(remoteEgressIpLiteral(address)!),
          isTrue,
        );
      });
    }

    test('port 0 and ports out of range', () {
      expect(remoteEgressPortAllowed(0), isFalse);
      expect(remoteEgressPortAllowed(-1), isFalse);
      expect(remoteEgressPortAllowed(65536), isFalse);
    });

    test('raw addresses of another length', () {
      expect(remoteEgressAddressForbidden(const [127, 0, 0]), isTrue);
      expect(remoteEgressAddressForbidden(const []), isTrue);
    });
  });

  group('allowed', () {
    for (final address in [
      '127.0.0.1', // loopback: services on the target itself
      '127.10.0.1',
      '::1',
      'fe80::1', // link-local LAN gear
      'fe80::1%eth0',
      '169.254.10.20',
      '10.0.0.5',
      '192.168.1.255',
      '8.8.8.8',
      '2001:db8::1',
      '::ffff:10.0.0.5',
      '::ffff:127.0.0.1',
    ]) {
      test(address, () {
        expect(remoteEgressLiteralForbidden(address), isFalse);
        expect(
          remoteEgressAddressForbidden(remoteEgressIpLiteral(address)!),
          isFalse,
        );
      });
    }

    test('ports 1 and 65535', () {
      expect(remoteEgressPortAllowed(1), isTrue);
      expect(remoteEgressPortAllowed(65535), isTrue);
    });

    test('host names are checked after resolution, not as literals', () {
      expect(remoteEgressIpLiteral('metadata.google.internal'), isNull);
      expect(remoteEgressLiteralForbidden('metadata.google.internal'), isFalse);
      expect(remoteEgressIpLiteral('1.2.3'), isNull);
    });
  });
}
