// AnySyncP2p.lan(serviceName:) must be a DNS-SD service type every
// platform's discovery can carry: Apple's dns_sd refuses anything else,
// so a device opened with another name could never see the account's
// iPhones and Macs.
import 'package:flutter_edge_ai_any/flutter_edge_ai_any.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/harness.dart';

void main() {
  late World w;
  setUp(() => w = World());
  tearDown(() => w.dispose());

  for (final bad in [
    'any',
    '_any._udp',
    '_Any._tcp',
    '__tcp',
    '._tcp',
    '_any_x._tcp',
    '_abcdefghijklmnop._tcp', // 16 characters
    '_any._tcp.local.',
    // dns_sd refuses a hyphen first or last (-65540, measured on macOS).
    '_-ab._tcp',
    '_ab-._tcp',
    '_-._tcp',
  ]) {
    test('refuses serviceName "$bad"', () async {
      await expectLater(
        w.open('a', p2p: AnySyncP2p.lan(serviceName: bad)),
        throwsA(
          isA<ArgumentError>().having((e) => e.name, 'name', 'serviceName'),
        ),
      );
    });
  }

  for (final good in [
    '_any._tcp',
    '_a._tcp',
    '_abcdefghijklmno._tcp',
    '_fea-1._tcp',
  ]) {
    test('accepts serviceName "$good"', () async {
      final a = await w.open('a', p2p: AnySyncP2p.lan(serviceName: good));
      expect(a, isNotNull);
    });
  }

  test('no serviceName is the default type', () async {
    expect(await w.open('a'), isNotNull);
  });
}
