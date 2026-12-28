import 'dart:convert';
import 'dart:typed_data';

import 'package:litertlm_dart/internal_io.dart';
import 'package:test/test.dart';

/// A length-delimited protobuf field.
List<int> _field(int number, List<int> bytes) => [
  (number << 3) | 2,
  bytes.length,
  ...bytes,
];

void main() {
  test('reads the model type, the template and the tool_call_config', () {
    final metadata = Uint8List.fromList([
      ..._field(6, _field(11, const [])), // llm_model_type { lfm2 {} }
      ..._field(7, utf8.encode('{{ tools }}')),
      ..._field(15, _field(1, utf8.encode('<tool_call>'))),
    ]);
    final calling = llmMetadataToolCalling(metadata);
    expect(calling.modelType, 'lfm2');
    expect(calling.jinjaTemplate, '{{ tools }}');
    expect(calling.hasToolCallConfig, isTrue);
    expect(calling.supportsFunctionCalling, isNull);
  });

  test('reads supports_function_calling (field 12)', () {
    for (final (value, expected) in [(0, false), (1, true)]) {
      final calling = llmMetadataToolCalling(
        Uint8List.fromList([
          ..._field(6, _field(11, const [])),
          12 << 3, // varint
          value,
        ]),
      );
      expect(calling.supportsFunctionCalling, expected);
    }
  });

  test('names a model type it does not know by its case', () {
    final calling = llmMetadataToolCalling(
      Uint8List.fromList(_field(6, _field(10, const []))),
    );
    expect(calling.modelType, 'case_10');
    expect(calling.jinjaTemplate, isNull);
    expect(calling.hasToolCallConfig, isFalse);
  });

  test('a bundle with no model type', () {
    final calling = llmMetadataToolCalling(
      Uint8List.fromList(_field(7, utf8.encode('x'))),
    );
    expect(calling.modelType, isNull);
  });

  test('a truncated proto is a FormatException', () {
    expect(
      () => llmMetadataToolCalling(Uint8List.fromList([(6 << 3) | 2, 9, 1])),
      throwsFormatException,
    );
  });
}
