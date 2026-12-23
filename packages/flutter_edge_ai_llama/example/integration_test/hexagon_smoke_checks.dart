// Checks of hexagon_npu_smoke_test.dart that need no phone, so a VM test
// (test/hexagon_smoke_checks_test.dart) can hold them.

final _modelBuffer = RegExp(r'(\S+) model buffer size\s*=\s*([\d.]+) MiB');

// HTP0 itself, not HTP0-HOST: at debug level llama.cpp also reports the token
// embedding leaving the HTP0-HOST buffer type, which is expected on the CPU.
final _movedOffHtp0 = RegExp(r'preferred buffer type HTP0(?![-\w])');

/// What llama.cpp's log says about one load: the model buffers per backend
/// (MiB) and the lines of tensors it moved off HTP0.
final class HexagonPlacement {
  HexagonPlacement._(this.buffers, this.moved);

  /// Reads [lines] of llama.cpp's native log for one load.
  factory HexagonPlacement.read(List<String> lines) {
    final buffers = <String, double>{};
    for (final line in lines) {
      final match = _modelBuffer.firstMatch(line);
      if (match != null) {
        buffers[match[1]!] =
            (buffers[match[1]!] ?? 0) + double.parse(match[2]!);
      }
    }
    return HexagonPlacement._(buffers, [
      for (final line in lines)
        if (_movedOffHtp0.hasMatch(line)) line,
    ]);
  }

  final Map<String, double> buffers;
  final List<String> moved;
}

/// Why [placement] is not a load on HTP0: no model buffer at all (native
/// logging off), none on HTP, tensors moved to the CPU, or CPU model buffers
/// beyond the token embedding ([tokenEmbdMib], which llama.cpp keeps on the
/// CPU). Empty when the load ran on HTP0.
List<String> placementProblems(
  HexagonPlacement placement,
  double tokenEmbdMib,
) {
  final buffers = placement.buffers;
  if (buffers.isEmpty) {
    return ['llama.cpp reported no model buffer: native logging is off.'];
  }
  final cpu = buffers.entries
      .where((e) => e.key.startsWith('CPU'))
      .fold<double>(0, (sum, e) => sum + e.value);
  return [
    if (!buffers.keys.any((name) => name.startsWith('HTP')))
      'No model buffer on HTP0: $buffers',
    if (placement.moved.isNotEmpty)
      '${placement.moved.length} tensors fell back to the CPU.',
    if (cpu > tokenEmbdMib * 1.05 + 1)
      'CPU model buffers $cpu MiB exceed the token embedding '
          '($tokenEmbdMib MiB): $buffers',
  ];
}

/// The connector's error for a turn whose model or session closed under it
/// (`LlamaInferenceSession`); a StateError with any other message, such as a
/// failed runtime recovery, is a failure.
bool isClosedDuringGeneration(Object error) =>
    error is StateError &&
    error.message == 'The model/session closed during generation.';

final _profileOp = RegExp(r'profile-op .*\|usec \d+ cycles (\d+)');

/// The `profile-op` lines llama.cpp's Hexagon backend prints under
/// `GGML_HEXAGON_PROFILE=1` whose cycle count is above zero: operations the
/// DSP ran. Empty when profiling is off or the DSP ran nothing.
List<String> profiledDspOps(List<String> lines) => [
  for (final line in lines)
    if ((int.tryParse(_profileOp.firstMatch(line)?[1] ?? '') ?? 0) > 0) line,
];
