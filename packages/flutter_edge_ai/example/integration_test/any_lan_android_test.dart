// flutter_edge_ai_any's Android LAN discovery in an app (design §6.4): one
// account with LAN p2p on, over the app's own libany_shim. The account
// info must name the shim's own mDNS driver, find discovery possible, and
// show the Wi-Fi multicast lock held while the driver browses (the lock's
// permission comes from the package's Android library), and released once
// the account is closed. Android only, on API 31 (Android 12) or later:
// below it the lock reads `unavailable: …` (no JNI_GetCreatedJavaVMs) and
// this test fails.
//
// The account info is not part of the package's public API, so this test
// opens the account through the package's FFI wrapper.
//
// Everything that can fail runs inside the test body (no setUp), so a
// failure is a failed test on every runner.
//
// Run: flutter test integration_test/any_lan_android_test.dart -d <android>
// While it waits, `adb shell dumpsys wifi` lists the lock under the tag
// flutter_edge_ai_any.
library;

import 'dart:io';
import 'dart:math' as math;

// ignore: implementation_imports — opens accounts and reads info().p2p through the native layer, which the Dart API does not expose
import 'package:flutter_edge_ai_any/src/ffi/any_shim.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:path_provider/path_provider.dart';

/// A nodeconf whose nodes are all unreachable (127.0.0.1:9), as in
/// any_vectors_test.dart: nothing leaves the LAN.
const _deadNodeConf = '''
id: 64384a038e697b7fce2f447e
networkId: N4N1wDHFpFpovXBqdbq2TDXE9tXdXbtV1eTJFpKJW4YeaJqR
fileNetworkId: N94J2dKztjLWR3RM3nkmWg7Qp1KgCL49qKKgJ8XSyD3LpfBN
nodes:
- peerId: 12D3KooWKLCajM89S8unbt3tgGbRLgmiWnFZT3adn9A5pQciBSLa
  addresses:
  - 127.0.0.1:9
  types:
  - coordinator
- peerId: 12D3KooWKnXTtbveMDUFfeSqR5dt9a4JW66tZQXG7C7PdDh3vqGu
  addresses:
  - 127.0.0.1:9
  types:
  - tree
- peerId: 12D3KooWKgVN2kW8xw5Uvm2sLUnkeUNQYAvcWvF58maTzev7FjPi
  addresses:
  - 127.0.0.1:9
  types:
  - tree
- peerId: 12D3KooWCUPYuMnQhu9yREJgQyjcz8zWY83rZGmDLwb9YR6QkbZX
  addresses:
  - 127.0.0.1:9
  types:
  - tree
- peerId: 12D3KooWALugeH6MKUszcqczFTdHjL22YvGW3wsRDHkb6C2Pgtgk
  addresses:
  - 127.0.0.1:9
  types:
  - file
- peerId: 12D3KooWCZ6ECPTSNz5ibuVg2qNYfkV6VFDkAqDRXMJcDfBiMsMK
  addresses:
  - 127.0.0.1:9
  types:
  - fileV2
- peerId: 12D3KooWNT4hbNKXeFuDtdQ13ZbhQ1oJJ2AVWgAQVRrCj6Zb5wxk
  addresses:
  - 127.0.0.1:9
  types:
  - consensus
- peerId: 12D3KooWJBKizwWxARVadgUcpXa4TthFTtKJQYECGFFrfpqyZ3t9
  addresses:
  - 127.0.0.1:9
  types:
  - paymentProcessingNode
creationTime: '2023-04-13T20:29:23+02:00'
''';

Map<String, Object?> _waitOp(int op, Duration max) {
  final end = DateTime.now().add(max);
  while (DateTime.now().isBefore(end)) {
    final p = AnyShim.opWait(op, 250);
    if (p.done) return p.result!;
  }
  AnyShim.opCancel(op);
  throw StateError('op $op did not finish in $max');
}

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('LAN on: android-mdns, discovery possible, multicast lock held', (
    tester,
  ) async {
    final root = Directory(
      '${(await getApplicationSupportDirectory()).path}/'
      'any_lan_${DateTime.now().microsecondsSinceEpoch}',
    );
    addTearDown(() async {
      if (await root.exists()) await root.delete(recursive: true);
    });
    final service =
        '_fea${math.Random().nextInt(1 << 30).toRadixString(16)}._tcp';
    final account = AnyShimAccount.fromOpenResult(
      _waitOp(
        AnyShimAccount.openStart({
          'dataDir': '${root.path}/sdk',
          'indexDir': '${root.path}/index',
          'ownerToken': 'any-lan-android',
          'mnemonic': AnyShim.newMnemonic(),
          'deviceKeyHex': AnyShim.newDeviceKey(),
          'nodeConfYaml': _deadNodeConf,
          'p2p': {'enabled': true, 'serviceName': service},
        }),
        const Duration(seconds: 60),
      ),
    );
    var closed = false;
    Future<void> close() async {
      if (closed) return;
      closed = true;
      _waitOp(account.closeStart(), const Duration(seconds: 30));
    }

    addTearDown(close);

    Map<String, Object?> p2p() =>
        (account.info()['p2p']! as Map).cast<String, Object?>();

    expect(p2p()['discovery'], 'android-mdns');
    // The SDK starts a browse session once its probe says possible.
    final end = DateTime.now().add(const Duration(seconds: 30));
    while (p2p()['multicastLock'] != 'held' && DateTime.now().isBefore(end)) {
      await Future<void>.delayed(const Duration(milliseconds: 250));
    }
    final during = p2p();
    // ignore: avoid_print
    print('any_lan_android: p2p during the session: $during');
    expect(during['possibility'], 'possible');
    expect(during['multicastLock'], 'held');
    expect(during['rxFromOthers'], isA<int>());
    // Time for `adb shell dumpsys wifi` to see the lock.
    await Future<void>.delayed(const Duration(seconds: 15));
    expect(p2p()['multicastLock'], 'held');

    // Closing the account ends the session: the lock goes back. The lock
    // and its state are process-wide, so a second account with LAN off
    // (no session of its own) reads them after the first one is closed.
    final info = account.info()['p2p'];
    await close();
    // ignore: avoid_print
    print('any_lan_android: closed (was $info)');
    final off = AnyShimAccount.fromOpenResult(
      _waitOp(
        AnyShimAccount.openStart({
          'dataDir': '${root.path}/sdk_off',
          'indexDir': '${root.path}/index_off',
          'ownerToken': 'any-lan-android-off',
          'mnemonic': AnyShim.newMnemonic(),
          'deviceKeyHex': AnyShim.newDeviceKey(),
          'nodeConfYaml': _deadNodeConf,
          'p2p': {'enabled': false},
        }),
        const Duration(seconds: 60),
      ),
    );
    addTearDown(() => _waitOp(off.closeStart(), const Duration(seconds: 30)));
    Map<String, Object?> offP2p() =>
        (off.info()['p2p']! as Map).cast<String, Object?>();
    final released = DateTime.now().add(const Duration(seconds: 10));
    while (offP2p()['multicastLock'] != 'released' &&
        DateTime.now().isBefore(released)) {
      await Future<void>.delayed(const Duration(milliseconds: 250));
    }
    // ignore: avoid_print
    print('any_lan_android: after close: ${offP2p()}');
    expect(offP2p()['multicastLock'], 'released');
  }, skip: !Platform.isAndroid);
}
