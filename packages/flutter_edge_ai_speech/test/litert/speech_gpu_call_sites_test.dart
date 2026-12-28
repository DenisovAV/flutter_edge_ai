// The two places speech compiles a LiteRT graph (SttCore.load and
// loadLiteRtGraph, which every TTS core goes through) need a real native
// library to run, so a VM test cannot load a model through them. This holds
// their source to the rules that the GPU-options tests rely on (#747): every
// set of compilation options gets its accelerator through
// configureSpeechAccelerator (which adds the fp32 GPU options for
// speech-to-text, for Matcha's text encoder, decoder and vocoder and for
// Inflect's fixed-length set), never through a direct setOptionsHardwareAccelerators call, every compile failure is
// taken through takeCompiledModel, and the seq2seq decoder is runGreedyDecode
// over a native step that only copies its output row, unlocked on every path.
@TestOn('vm')
library;

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

int _count(String source, String pattern) =>
    RegExp(pattern).allMatches(source).length;

/// Where [pattern] first matches in [source], or -1.
int _at(String source, String pattern) =>
    RegExp(pattern).firstMatch(source)?.start ?? -1;

/// Where [pattern] first matches in [source]; fails, naming [pattern], when
/// it does not match at all.
int _find(String source, String pattern) {
  final at = _at(source, pattern);
  expect(at, isNonNegative, reason: 'anchor $pattern not found');
  return at;
}

/// [source] from its one match of [start] up to the first match of [end]
/// after it; fails when [start] does not match exactly once or [end] does
/// not follow it.
String _slice(String source, String start, String end) {
  expect(_count(source, start), 1, reason: 'anchor $start');
  final rest = source.substring(_find(source, start));
  final to = _at(rest, end);
  expect(to, isPositive, reason: 'anchor $end');
  return rest.substring(0, to);
}

/// [source] without its `//` comments (doc comments included), so a
/// commented-out copy of a line never satisfies a check. A `//` counts as a
/// comment at the start of a line or after a space or tab, and only the
/// comment goes: the indentation or the code before it stays. The `//` of
/// `https://` in a string is not a comment. `/* */` comments are not
/// stripped.
String _withoutComments(String source) => source.replaceAllMapped(
  RegExp(r'(^|[ \t])//.*$', multiLine: true),
  (m) => m[1]!,
);

void main() {
  // Keyed with '/' on every host and read with '\n' line ends and no
  // comments, so the paths and patterns below match on a Windows or CRLF
  // checkout too.
  final sources = {
    for (final file in Directory(
      'lib',
    ).listSync(recursive: true).whereType<File>())
      if (file.path.endsWith('.dart'))
        file.path.replaceAll(r'\', '/'): _withoutComments(
          file.readAsStringSync().replaceAll('\r\n', '\n'),
        ),
  };

  test('only configureSpeechAccelerator sets the accelerator', () {
    final direct = {
      for (final MapEntry(:key, :value) in sources.entries)
        if (_count(value, r'setOptionsHardwareAccelerators') > 0)
          key: _count(value, r'setOptionsHardwareAccelerators'),
    };
    // The one tear-off inside configureSpeechAccelerator itself.
    expect(direct, {'lib/src/litert/litert_graph.dart': 1});
    expect(
      sources['lib/src/litert/litert_graph.dart'],
      contains('setAccelerators: bindings.setOptionsHardwareAccelerators,'),
    );
  });

  test('every createOptions is followed by configureSpeechAccelerator', () {
    final checked = <String>[];
    for (final MapEntry(:key, :value) in sources.entries) {
      final created = _count(value, r'\.createOptions\(');
      if (created == 0) continue;
      checked.add(key);
      expect(
        _count(value, r'configureSpeechAccelerator\(\s*bindings,'),
        created,
        reason: '$key creates options without configureSpeechAccelerator',
      );
    }
    expect(
      checked,
      unorderedEquals([
        'lib/src/litert/litert_graph.dart',
        'lib/src/litert/stt_core.dart',
      ]),
    );
  });

  test('speech-to-text, Matcha and Inflect on the GPU ask for the fp32 GPU '
      'options', () {
    // SttCore.load compiles the speech-to-text graph; loadLiteRtGraph compiles
    // every text-to-speech graph, which keeps LiteRT's GPU defaults unless its
    // caller asks: TtsCore (Matcha) does for three graphs, InflectTtsCore for
    // its fixed-length GPU set.
    expect(
      _count(
        sources['lib/src/litert/stt_core.dart']!,
        r'configureSpeechAccelerator\([^;]*fp32OnGpu: true,',
      ),
      1,
    );
    final graph = sources['lib/src/litert/litert_graph.dart']!;
    final load = graph.substring(
      _find(graph, r'LoadedGraph loadLiteRtGraph\('),
    );
    expect(_count(load, r'bool fp32OnGpu = false,'), 1);
    expect(
      _count(load, r'configureSpeechAccelerator\([^;]*fp32OnGpu: fp32OnGpu,'),
      1,
    );
    // Inflect's neural G2P runs on the CPU when the rest runs on the GPU: its
    // graph has INT64 ops the Metal and Adreno GPU delegates refuse (504).
    expect(
      _count(
        sources['lib/src/litert/inflect_tts_core.dart']!,
        r'gpu \? kLiteRtHwAcceleratorCpu : accelerator,',
      ),
      1,
    );
    final callers = {
      for (final MapEntry(:key, :value) in sources.entries)
        if (_count(value, r'loadLiteRtGraph\([^;]*fp32OnGpu:') > 0) key,
    };
    expect(
      callers,
      unorderedEquals([
        'lib/src/litert/inflect_tts_core.dart',
        'lib/src/litert/tts_core.dart',
      ]),
    );
    // Matcha: its text encoder, decoder and vocoder take the fp32 GPU options
    // (at fp16 the decoder gave NaN and the vocoder drifted, macOS Metal), and
    // its neural G2P always compiles on the CPU (INT64 ops, status 504 on
    // Metal and Adreno).
    final matcha = sources['lib/src/litert/tts_core.dart']!;
    for (final file in ['textEncoderFile', 'decoderFile', 'vocoderFile']) {
      expect(
        _count(
          matcha,
          'loadLiteRtGraph\\([^;]*profile\\.$file\\),\\s*accelerator,\\s*'
          'fp32OnGpu: true,',
        ),
        1,
        reason: file,
      );
    }
    expect(
      _count(
        matcha,
        r'loadLiteRtGraph\([^;]*profile\.g2pFile\),\s*kLiteRtHwAcceleratorCpu,',
      ),
      1,
    );
    expect(_count(matcha, r'loadLiteRtGraph\('), 4);
    // Each GPU graph's output is checked for NaN and infinities before it is
    // used, by the loaded graph, which names itself and its backend: the text
    // encoder's logw, mu and durations, each decoder step, the vocoder's wav.
    expect(_count(matcha, r'checkFiniteOutput\('), 0);
    // logw and the durations over the real (mask 1) slots only, mu by row
    // over the real slots, in place.
    expect(_count(matcha, r'_textEncoder\.checkFinite\('), 2);
    expect(
      _count(matcha, r'if \(input\.textMask\[t\] != 0\.0\) logw\[t\],\s*\]\);'),
      1,
    );
    expect(
      _count(matcha, r'if \(input\.textMask\[t\] != 0\.0\) w\[t\],\s*\]\);'),
      1,
    );
    expect(
      _count(
        matcha,
        r'_textEncoder\.checkFiniteFrames\(\s*mu,\s*rows: _nFeats,\s*'
        r'stride: _maxText,\s*frames: realCount,',
      ),
      1,
    );
    // Each decoder step over the window's frames only, and only those frames
    // are integrated: past them the mask is 0 and nothing reads them.
    expect(_count(matcha, r'_decoder\.checkFinite'), 1);
    expect(
      _count(
        matcha,
        r'_decoder\.checkFiniteFrames\(\s*v,\s*rows: _nFeats,\s*'
        r'stride: _maxMel,\s*frames: winFrames,\s*\);\s*'
        r'for \(var f = 0; f < _nFeats; f\+\+\) \{\s*'
        r'for \(var t = 0; t < winFrames; t\+\+\) \{\s*'
        r'final i = f \* _maxMel \+ t;\s*x\[i\] \+= v\[i\] / _nTimesteps;',
      ),
      1,
    );
    expect(
      _count(matcha, r'_vocoder\.checkFinite\(wav, count: numSamples\)'),
      1,
    );
    // Inflect's fixed-length set: every encoder output, its durations and
    // scales, and the decoded wav.
    final inflect = sources['lib/src/litert/inflect_tts_core.dart']!;
    expect(
      _count(
        inflect,
        r'for \(final values in kept\) \{\s*encoder\.checkFinite\(values\);',
      ),
      1,
    );
    expect(
      _count(
        inflect,
        r'checkInflectEncoderOutput\(\s*kept\[2\],\s*kept\[1\],\s*'
        r'kept\[0\],\s*graph: encoder\.name,\s*'
        r'backend: acceleratorName\(encoder\.accelerator\),\s*'
        r'maxFramesPerPhoneme: _maxFramesPerPhoneme,\s*'
        r'maxTotalFrames: _maxTotalFrames,',
      ),
      1,
    );
    // The worker speaks a clause the GPU text encoder cannot take in parts.
    expect(
      _count(
        sources['lib/src/litert/tts_worker.dart']!,
        r'inflectEncodeWithin\(\s*unit,\s*frontend\.encode,\s*'
        r'limit: core\.maxTokenIds,',
      ),
      1,
    );
    // Its fixed-length decoder emits as many samples per frame as the core
    // counts.
    // checked before the first fixed-length graph compiles.
    expect(
      _count(
        inflect,
        r'length\.outputPerStep != _hop\)[^;]*;\s*\}\s*'
        r'(//[^\n]*\n\s*)*for \(final MapEntry',
      ),
      1,
    );
    expect(_count(inflect, r'_decoder\.checkFinite\(wav\)'), 1);
    final graphSource = sources['lib/src/litert/litert_graph.dart']!;
    expect(
      _count(
        graphSource,
        r'name: path\.split\([^;]*\.last,\s*accelerator: accelerator,',
      ),
      1,
    );
    expect(
      _count(
        sources['lib/src/litert/inflect_tts_core.dart']!,
        r'loadLiteRtGraph\([^;]*fp32OnGpu: gpu,',
      ),
      1,
    );
    final ttsLoaders = {
      for (final MapEntry(:key, :value) in sources.entries)
        if (value.contains('loadLiteRtGraph(') &&
            key != 'lib/src/litert/litert_graph.dart')
          key,
    };
    expect(
      ttsLoaders,
      unorderedEquals([
        'lib/src/litert/tts_core.dart',
        'lib/src/litert/inflect_tts_core.dart',
        'lib/src/qwen3/qwen3_tts_core.dart',
        'lib/src/vad/silero_vad_core.dart',
      ]),
    );
    // The VAD graph goes through loadLiteRtGraph too, but on the CPU only:
    // no backend reaches it, so it never meets the GPU options.
    expect(
      _count(
        sources['lib/src/vad/silero_vad_core.dart']!,
        r'loadLiteRtGraph\([^;]*kLiteRtHwAcceleratorCpu,',
      ),
      1,
    );
  });

  test('a clip longer than the window is trimmed to it, not refused', () {
    // SttCore.transcribe runs the first window of a longer clip, as the
    // verified recipe does (FixedLength.pad's trim, tested on its own).
    expect(
      _count(
        sources['lib/src/litert/stt_core.dart']!,
        r'FixedLength\(\s*_profile\.windowSamples,?\s*\)\.pad\(samples, trim: true\)',
      ),
      1,
    );
  });

  test('every compile result goes through takeCompiledModel', () {
    final checked = <String>[];
    for (final MapEntry(:key, :value) in sources.entries) {
      final compiles = _count(value, r'\.createCompiledModel\(');
      if (compiles == 0) continue;
      checked.add(key);
      expect(
        _count(value, r'takeCompiledModel\(\s*compiledPtr,\s*status,'),
        compiles,
        reason: '$key compiles a graph without takeCompiledModel',
      );
    }
    expect(
      checked,
      unorderedEquals([
        'lib/src/litert/litert_graph.dart',
        'lib/src/litert/stt_core.dart',
      ]),
    );
  });

  test('the seq2seq decoder is runGreedyDecode over a copied output row', () {
    final stt = sources['lib/src/litert/stt_core.dart']!;
    final loop = _slice(
      stt,
      r'List<int> _decodeLoop\(',
      r'Float32List _readDecoderRow\(',
    );
    // The token is picked in runGreedyDecode (tested on its own: NaN check,
    // suppression step, stop rule); the native step only hands it the row.
    expect(_count(loop, r'return runGreedyDecode\('), 1);
    expect(loop, isNot(contains('greedyDecodeStep(')));
    expect(loop, isNot(contains('argmax(')));
    expect(_count(loop, r'return _readDecoderRow\('), 1);
    expect(
      _count(
        stt,
        r'greedyDecodeStep\(\s*decoderRow\(generated\),\s*step:\s*step,',
      ),
      1,
    );
  });

  test('SttCore hands the decoder its EOS, suppression, mask and sizes', () {
    final stt = sources['lib/src/litert/stt_core.dart']!;
    final loop = _slice(
      stt,
      r'List<int> _decodeLoop\(',
      r'Float32List _readDecoderRow\(',
    );
    final call = loop.substring(_find(loop, r'return runGreedyDecode\('));
    final args = call.substring(0, _find(call, r'decoderRow:'));
    // Whisper's EOS is not moonshine's 2, and its suppression is what blocks
    // timestamps and step-zero tokens; a literal here breaks one of them.
    expect(_count(args, r'eosId:\s*_eosId,'), 1);
    expect(_count(args, r'suppression:\s*_resolvedSuppression,'), 1);
    expect(_count(args, r'maxTokens:\s*maxTokens,'), 1);
    expect(_count(args, r'promptIds:\s*promptIds,'), 1);
    // The mask follows the profile (moonshine: padding only; Whisper: causal).
    final mask = _slice(call, r'writeDecoderMask\(', r'\);');
    expect(_count(mask, r'maxTokens:\s*maxTokens,'), 1);
    expect(_count(mask, r'len:\s*len,'), 1);
    expect(_count(mask, r'convention:\s*_profile\.decoderMaskConvention,'), 1);
    // `len` is the token count so far: the mask and the row read both use it.
    expect(_count(call, r'final len = generated\.length;'), 1);
    // The row of the token just written, read with the decoder's own sizes.
    final read = _slice(call, r'return _readDecoderRow\(', r'\);');
    expect(_count(read, r'outBufPtr\.value,'), 1);
    expect(_count(read, r'row:\s*len - 1,'), 1);
    expect(_count(read, r'maxTokens:\s*maxTokens,'), 1);
    expect(_count(read, r'vocabSize:\s*vocabSize,'), 1);
  });

  test('the stateful decoder hands its decode the same EOS, '
      'suppression and prompt', () {
    final stt = sources['lib/src/litert/stt_core.dart']!;
    final call = _slice(
      stt,
      r'List<int> _statefulDecodeLoop\(',
      r'Float32List\? _statefulStep\(',
    );
    final args = _slice(call, r'return runStatefulGreedyDecode\(', r'step:');
    expect(_count(args, r'eosId:\s*_eosId,'), 1);
    expect(_count(args, r'suppression:\s*_resolvedSuppression,'), 1);
    expect(_count(args, r'promptIds:\s*promptIds,'), 1);
    expect(_count(args, r'maxTokens:\s*maxTokens,'), 1);
    // The KV outputs' order, which is assumed, is checked at the second run,
    // before the swap hands them to the next run.
    final check = _find(
      call,
      r'if \(position == 1\) _checkKvOrder\(decoder, current, next, kvBytes\);',
    );
    expect(check, lessThan(_find(call, r'final written = next;')));
    // Capped by the cache as well as the profile.
    expect(
      _count(
        call,
        r'math\.min\(_profile\.maxDecodeTokens, decoder\.cacheLength\)',
      ),
      1,
    );
  });

  test('the decoder row is read with the buffer unlocked on every path', () {
    final stt = sources['lib/src/litert/stt_core.dart']!;
    final read = _slice(
      stt,
      r'Float32List _readDecoderRow\(',
      r'List<int> _ctcDecode\(',
    );
    final positions = {
      'lock': _at(read, r'\.lockTensorBuffer\('),
      'copy': _at(read, r'copied\s*=\s*logits\.sublist\('),
      'unlock on a failed copy': _at(
        read,
        r'_bindings\.unlockTensorBuffer\(buffer\);',
      ),
      'rethrow': _at(read, r'rethrow;'),
      'unlock, checked': _at(
        read,
        r'\.unlockTensorBuffer\(buffer\)\s*\.check\(',
      ),
      'return': _at(read, r'return copied;'),
    };
    for (final MapEntry(:key, :value) in positions.entries) {
      expect(value, isNonNegative, reason: '$key in $read');
    }
    // lock, copy, (on a failed copy: unlock, rethrow), unlock, return.
    final order = positions.values.toList();
    for (var i = 1; i < order.length; i++) {
      expect(order[i - 1], lessThan(order[i]), reason: '$positions');
    }
    expect(_count(read, r'\.unlockTensorBuffer\('), 2);
    expect(read, isNot(contains('if (')));
    // A read lock, checked; the copy is exactly row [row], no view and no
    // tail; every throwable is caught for the unlock, Errors (RangeError)
    // included.
    expect(
      _count(
        read,
        r'\.lockTensorBuffer\([^;]*kLiteRtTensorBufferLockModeRead\b[^;]*\)'
        r'\s*\.check\(',
      ),
      1,
    );
    expect(
      _count(
        read,
        r'copied\s*=\s*logits\.sublist\('
        r'\s*row \* vocabSize,\s*\(row \+ 1\) \* vocabSize,?\s*\);',
      ),
      1,
    );
    expect(_count(read, r'\}\s*catch\s*\(_\)\s*\{'), 1);
  });

  group('_withoutComments', () {
    test('drops whole-line and trailing comments, keeps the code', () {
      expect(
        _withoutComments('a = b; // note\n  // whole line\n  c();\n'),
        'a = b; \n  \n  c();\n',
      );
    });

    test('drops doc comments', () {
      expect(_withoutComments('/// Doc.\nint x = 1;'), '\nint x = 1;');
    });

    test('keeps a URL in a string', () {
      const line = "final u = 'https://huggingface.co/x';";
      expect(_withoutComments(line), line);
    });

    test('a comment line between two chained calls leaves them adjacent', () {
      // A comment kept as a literal `\$1` would break this match.
      final stripped = _withoutComments(
        '_bindings\n'
        '    .unlockTensorBuffer(buffer)\n'
        '    // Checked: a failed unlock is an error.\n'
        "    .check('x');\n",
      );
      expect(stripped, isNot(contains(r'$1')));
      expect(
        _count(stripped, r'\.unlockTensorBuffer\(buffer\)\s*\.check\('),
        1,
      );
    });
  });
}
