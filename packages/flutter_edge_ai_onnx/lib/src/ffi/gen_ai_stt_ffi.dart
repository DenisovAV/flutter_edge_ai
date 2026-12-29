// The `dart:ffi` engine of the speech-to-text worker (src-only): an
// ORT-GenAI Whisper folder through its multimodal processor (the prompt as
// text, the clip as a WAV), greedy decoding in Dart with Whisper's
// suppression. Measured 2026-12-29 on litetune's `cpu-fp32` folder: the
// tokens of all 40 held-out clips equal litetune's own ONNX decode.

import 'dart:convert' show utf8;
import 'dart:ffi' as ffi;
import 'dart:typed_data';

import 'package:ffi/ffi.dart' as pkg_ffi;

import '../stt/whisper_policy.dart';
import 'gen_ai_native.dart';
import 'gen_ai_stt_worker.dart';
import 'load_probe_steps.dart' show loadProbeClip;
import 'ort_genai_bindings.g.dart';

/// The production entry of the STT worker isolate.
Future<void> ffiSttWorkerEntry(GenAiSttWorkerInit init) =>
    serveGenAiSttWorker(init, _FfiSttEngine(init));

final class _FfiSttEngine implements GenAiSttEngine {
  _FfiSttEngine(this._init);

  final GenAiSttWorkerInit _init;
  OrtGenAiBindings? _oga;
  ffi.Pointer<OgaModel>? _model;
  ffi.Pointer<OgaTokenizer>? _tokenizer;
  ffi.Pointer<OgaMultiModalProcessor>? _processor;
  late final int _endId;
  late final int _spaceId;

  @override
  String? deviceType;

  OrtGenAiBindings get _bindings =>
      _oga ?? (throw StateError('ORT-GenAI is not loaded'));

  void _check(ffi.Pointer<OgaResult> result, String step) =>
      checkGenAi(_bindings, result, step);

  /// The handle [create] writes, freed by its out-pointer either way.
  ffi.Pointer<T> _out<T extends ffi.NativeType>(
    ffi.Pointer<OgaResult> Function(ffi.Pointer<ffi.Pointer<T>> out) create,
    String step,
  ) {
    final out = pkg_ffi.calloc<ffi.Pointer<ffi.Void>>();
    try {
      final typed = out.cast<ffi.Pointer<T>>();
      _check(create(typed), step);
      return typed.value;
    } finally {
      pkg_ffi.calloc.free(out);
    }
  }

  @override
  void load() {
    final (_, genaiLib) = openGenAiLibraries(_init.libsDir);
    final oga = _oga = OrtGenAiBindings(genaiLib);
    final dirC = _init.modelDir.toNativeUtf8();
    final modelOut = pkg_ffi.calloc<ffi.Pointer<OgaModel>>();
    try {
      createGenAiModelOn(oga, dirC, _init.providers, modelOut);
      _model = modelOut.value;
    } finally {
      pkg_ffi.calloc
        ..free(dirC)
        ..free(modelOut);
    }
    final model = _model!;
    deviceType = readGenAiDeviceType(
      oga,
      model,
      consequence: 'which backend the speech-to-text model runs on is unknown',
    );
    _tokenizer = _out<OgaTokenizer>(
      (out) => oga.OgaCreateTokenizer(model, out),
      'OgaCreateTokenizer',
    );
    // Before the processor and any probe: a wrong checkpoint is refused as
    // such, not read as a backend that failed.
    checkWhisperMultilingual(_tokenId(whisperStartToken), _init.modelDir);
    _processor = _out<OgaMultiModalProcessor>(
      (out) => oga.OgaCreateMultiModalProcessor(model, out),
      'OgaCreateMultiModalProcessor',
    );
    _endId = _tokenId(whisperEndToken);
    _spaceId = _tokenId(whisperFirstStepSuppressed.first);
  }

  /// The id of the single token [text] names (`OgaTokenizerToTokenId`).
  int _tokenId(String text) {
    final textC = text.toNativeUtf8();
    final id = pkg_ffi.calloc<ffi.Int32>();
    try {
      _check(
        _bindings.OgaTokenizerToTokenId(_tokenizer!, textC.cast(), id),
        'OgaTokenizerToTokenId($text)',
      );
      return id.value;
    } finally {
      pkg_ffi.calloc
        ..free(textC)
        ..free(id);
    }
  }

  @override
  int promptIds(String prompt) {
    final oga = _bindings;
    final sequences = _out<OgaSequences>(
      oga.OgaCreateSequences,
      'OgaCreateSequences',
    );
    final promptC = prompt.toNativeUtf8();
    try {
      _check(
        oga.OgaTokenizerEncode(_tokenizer!, promptC.cast(), sequences),
        'OgaTokenizerEncode',
      );
      return oga.OgaSequencesGetSequenceCount(sequences, 0);
    } finally {
      pkg_ffi.calloc.free(promptC);
      oga.OgaDestroySequences(sequences);
    }
  }

  @override
  void probe() {
    _decode(
      loadProbeClip(),
      whisperPrompt(whisperDefaultLanguage),
      maxSteps: 2,
    );
  }

  @override
  WhisperTranscript transcribe(Uint8List wav, String prompt) {
    final (:ids, :capped) = _decode(wav, prompt);
    if (ids.isEmpty) return (text: '', capped: capped);
    final oga = _bindings;
    final tokens = pkg_ffi.calloc<ffi.Int32>(ids.length);
    final text = pkg_ffi.calloc<ffi.Pointer<ffi.Char>>();
    try {
      tokens.asTypedList(ids.length).setAll(0, ids);
      _check(
        oga.OgaTokenizerDecode(_tokenizer!, tokens, ids.length, text),
        'OgaTokenizerDecode',
      );
      try {
        return (text: whisperTextAt(text.value), capped: capped);
      } finally {
        oga.OgaDestroyString(text.value);
      }
    } finally {
      pkg_ffi.calloc
        ..free(tokens)
        ..free(text);
    }
  }

  /// The transcript's ids for [wav] after [prompt], without the end token:
  /// at most [whisperMaxTokens] in all with the prompt, or [maxSteps] picks.
  WhisperDecoded _decode(Uint8List wav, String prompt, {int? maxSteps}) {
    final oga = _bindings;
    final allocated = <ffi.Pointer<ffi.NativeType>>[];
    ffi.Pointer<OgaAudios>? audios;
    ffi.Pointer<OgaNamedTensors>? inputs;
    ffi.Pointer<OgaGeneratorParams>? params;
    ffi.Pointer<OgaGenerator>? generator;
    try {
      final buffer = pkg_ffi.calloc<ffi.Uint8>(wav.length);
      allocated.add(buffer);
      buffer.asTypedList(wav.length).setAll(0, wav);
      final data = pkg_ffi.calloc<ffi.Pointer<ffi.Void>>()
        ..value = buffer.cast();
      final sizes = pkg_ffi.calloc<ffi.Size>()..value = wav.length;
      allocated
        ..add(data)
        ..add(sizes);
      final loaded = audios = _out<OgaAudios>(
        (out) => oga.OgaLoadAudiosFromBuffers(data, sizes, 1, out),
        'OgaLoadAudiosFromBuffers',
      );
      final promptC = prompt.toNativeUtf8();
      allocated.add(promptC);
      // The processor encodes the prompt with the folder's tokenizer and
      // computes the clip's features; SetInputs feeds both and leaves the
      // first logits pending.
      final processed = inputs = _out<OgaNamedTensors>(
        (out) => oga.OgaProcessorProcessAudios(
          _processor!,
          promptC.cast(),
          loaded,
          out,
        ),
        'OgaProcessorProcessAudios',
      );
      final p = params = _out<OgaGeneratorParams>(
        (out) => oga.OgaCreateGeneratorParams(_model!, out),
        'OgaCreateGeneratorParams',
      );
      final maxLength = 'max_length'.toNativeUtf8();
      final doSample = 'do_sample'.toNativeUtf8();
      allocated
        ..add(maxLength)
        ..add(doSample);
      _check(
        oga.OgaGeneratorParamsSetSearchNumber(
          p,
          maxLength.cast(),
          whisperMaxTokens.toDouble(),
        ),
        'OgaGeneratorParamsSetSearchNumber(max_length)',
      );
      _check(
        oga.OgaGeneratorParamsSetSearchBool(p, doSample.cast(), false),
        'OgaGeneratorParamsSetSearchBool(do_sample)',
      );
      final gen = generator = _out<OgaGenerator>(
        (out) => oga.OgaCreateGenerator(_model!, p, out),
        'OgaCreateGenerator',
      );
      _check(oga.OgaGenerator_SetInputs(gen, processed), 'SetInputs');
      final token = pkg_ffi.calloc<ffi.Int32>();
      allocated.add(token);
      return whisperGreedyDecode(
        logits: () => _logits(gen),
        append: (next) {
          token.value = next;
          _check(oga.OgaGenerator_AppendTokens(gen, token, 1), 'AppendTokens');
        },
        isDone: () => oga.OgaGenerator_IsDone(gen),
        endId: _endId,
        spaceId: _spaceId,
        promptLength: whisperPromptTokens.length,
        maxSteps: maxSteps,
      );
    } finally {
      if (generator != null) oga.OgaDestroyGenerator(generator);
      if (params != null) oga.OgaDestroyGeneratorParams(params);
      if (inputs != null) oga.OgaDestroyNamedTensors(inputs);
      if (audios != null) oga.OgaDestroyAudios(audios);
      for (final pointer in allocated) {
        pkg_ffi.calloc.free(pointer);
      }
    }
  }

  /// The next position's scores (`OgaGenerator_GetLogits`, float32
  /// `[batch, 1, vocab]` or `[batch, vocab]`), copied out of the tensor.
  Float32List _logits(ffi.Pointer<OgaGenerator> generator) {
    final oga = _bindings;
    final tensor = _out<OgaTensor>(
      (out) => oga.OgaGenerator_GetLogits(generator, out),
      'OgaGenerator_GetLogits',
    );
    final rank = pkg_ffi.calloc<ffi.Size>();
    final type = pkg_ffi.calloc<ffi.UnsignedInt>();
    final data = pkg_ffi.calloc<ffi.Pointer<ffi.Void>>();
    ffi.Pointer<ffi.Int64>? dims;
    try {
      _check(oga.OgaTensorGetType(tensor, type), 'OgaTensorGetType');
      _check(oga.OgaTensorGetShapeRank(tensor, rank), 'OgaTensorGetShapeRank');
      final shape = dims = pkg_ffi.calloc<ffi.Int64>(rank.value);
      _check(
        oga.OgaTensorGetShape(tensor, shape, rank.value),
        'OgaTensorGetShape',
      );
      final vocab = shape[rank.value - 1];
      _check(oga.OgaTensorGetData(tensor, data), 'OgaTensorGetData');
      return switch (type.value) {
        final t when t == OgaElementType.OgaElementType_float32.value =>
          Float32List.fromList(data.value.cast<ffi.Float>().asTypedList(vocab)),
        final t when t == OgaElementType.OgaElementType_float16.value =>
          _halfToFloat(data.value.cast<ffi.Uint16>().asTypedList(vocab)),
        final other => throw StateError(
          'ORT-GenAI logits of element type $other; float32 or float16 '
          'expected',
        ),
      };
    } finally {
      oga.OgaDestroyTensor(tensor);
      pkg_ffi.calloc
        ..free(rank)
        ..free(type)
        ..free(data);
      if (dims != null) pkg_ffi.calloc.free(dims);
    }
  }

  @override
  void close() {
    final oga = _oga;
    if (oga == null) return;
    if (_processor case final processor?) {
      oga.OgaDestroyMultiModalProcessor(processor);
    }
    if (_tokenizer case final tokenizer?) oga.OgaDestroyTokenizer(tokenizer);
    if (_model case final model?) oga.OgaDestroyModel(model);
    _processor = null;
    _tokenizer = null;
    _model = null;
  }
}

/// IEEE 754 half-precision [halves] as float32.
Float32List _halfToFloat(Uint16List halves) {
  final out = Float32List(halves.length);
  for (var i = 0; i < halves.length; i++) {
    final h = halves[i];
    final sign = (h & 0x8000) != 0 ? -1.0 : 1.0;
    final exponent = (h >> 10) & 0x1F;
    final mantissa = h & 0x3FF;
    out[i] = switch (exponent) {
      0 => sign * mantissa * 5.960464477539063e-8, // 2^-24
      0x1F => mantissa == 0 ? sign * double.infinity : double.nan,
      _ => sign * (1 + mantissa / 1024) * _pow2(exponent - 15),
    };
  }
  return out;
}

double _pow2(int e) {
  var v = 1.0;
  for (var i = 0; i < e.abs(); i++) {
    v *= 2;
  }
  return e < 0 ? 1 / v : v;
}

/// The NUL-terminated UTF-8 transcript at [text]. A character the token cap
/// cut in two becomes U+FFFD instead of failing the whole transcript, as the
/// LiteRT recognizer's GPT-2 detokenizer decodes it.
String whisperTextAt(ffi.Pointer<ffi.Char> text) {
  final bytes = text.cast<ffi.Uint8>();
  var length = 0;
  while (bytes[length] != 0) {
    length++;
  }
  return utf8.decode(bytes.asTypedList(length), allowMalformed: true);
}
