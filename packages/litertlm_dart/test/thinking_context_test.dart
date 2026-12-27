import 'dart:convert';

import 'package:litertlm_dart/src/ffi/thinking_context.dart';
import 'package:litertlm_dart/src/runtime/send_options.dart';
import 'package:test/test.dart';

void main() {
  // Native and web send one map under the key templates read. Off is an
  // explicit false: Qwen3's template thinks unless `enable_thinking` is false.
  test('thinking goes under the key templates read, both ways', () {
    expect(thinkingContext(true), {'enable_thinking': true});
    expect(thinkingContext(false), {'enable_thinking': false});
  });

  test('native sends the same map as JSON', () {
    for (final on in [true, false]) {
      expect(jsonDecode(sendExtraContext(on, null)), thinkingContext(on));
    }
  });
}
