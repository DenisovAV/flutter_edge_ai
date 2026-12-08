// `loadWithProviders` and `deviceType` are members of `GenAiClient` itself
// (exported natively through the barrel's `native_exports.dart`): code that
// holds only that type selects providers and reads the device type.
import 'package:flutter_edge_ai_onnx/src/ffi/gen_ai_client.dart';
import 'package:flutter_test/flutter_test.dart';

import 'fakes/fake_gen_ai_client.dart';

void main() {
  test('GenAiClient selects providers and reports the device type', () async {
    final GenAiClient client = FakeGenAiClient(reportedDeviceType: 'WebGPU');
    expect(client.deviceType, isNull, reason: 'nothing is loaded yet');
    await client.loadWithProviders('/model', providers: const ['WebGPU']);
    expect(client.deviceType, 'WebGPU');
  });
}
