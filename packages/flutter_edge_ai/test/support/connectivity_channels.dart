import 'package:flutter/services.dart' show MethodChannel;
import 'package:flutter_test/flutter_test.dart';

/// Answers connectivity_plus's channels, which background_downloader (from
/// 9.6) listens to when it is created: online, on Wi-Fi.
void mockConnectivityChannels() {
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  messenger.setMockMethodCallHandler(
    const MethodChannel('dev.fluttercommunity.plus/connectivity'),
    (call) async => call.method == 'check' ? <String>['wifi'] : null,
  );
  // The event channel's listen/cancel calls.
  messenger.setMockMethodCallHandler(
    const MethodChannel('dev.fluttercommunity.plus/connectivity_status'),
    (call) async => null,
  );
}
