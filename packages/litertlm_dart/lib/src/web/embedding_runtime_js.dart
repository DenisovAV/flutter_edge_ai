/// The `dart:js_interop` side of the EmbeddingGemma 2 web embedder:
/// [WindowLiteRtLmWebRuntime], the [LiteRtLmWebRuntime] a [LiteRtLmWebEmbedder]
/// gets on a page, over `@litert-lm/core`'s `EmbeddingEngine`
/// ([liteRtLmWebRuntime]), read from the module the page hands over
/// ([liteRtLmWebModuleShim]):
///
/// ```html
/// <script type="module">
/// window.litertLmReady = (async () => {
///   const m = await import('<liteRtLmWebModuleUrl>');
///   window.litertLm = m;
///   return m;
/// })();
/// </script>
/// ```
///
/// The API used, as published in [liteRtLmWebRuntime]
/// (`dist/embedding_engine.d.ts`, `embedding_engine_settings.d.ts`,
/// `wasm_binding_types.js`):
///
/// ```js
/// EmbeddingEngine.create({model, backend, visionBackend?, audioBackend?,
///     maxInputLength, minInputLength?, visionTokensPerImage?})
///   // Promise<EmbeddingEngine>
/// engine.computeEmbedding(input, {normalize, insertSpecialTokens,
///     inputOverflowStrategy, outputSize?, visionTokensPerImage?})
///   // Promise<{embedding: number[], inputLength, truncatedLength?,
///   //   numChunks}>
///   // input: a string, {type: 'image', data: ArrayBuffer},
///   // {type: 'audio', data: ArrayBuffer}, or an array of them (one vector)
/// engine.delete()                                   // Promise<void>
/// ```
///
/// [WindowLiteRtLmWebRuntime.readPrefix] is the page's own `fetch()`: the
/// first bytes of the installed bundle, for its container header.
///
/// The `Backend` ids sent are the module's own (`window.litertLm.Backend`,
/// web_backend_ids.dart): 0.20.0 renumbered them.
///
/// With `backend: GPU` (the backend the embedder asks for) `create` sets
/// up the module's one WebGPU device itself, from
/// `navigator.gpu.requestAdapter({powerPreference: 'high-performance'})`;
/// [WindowLiteRtLmWebRuntime.webGpuSupport] asks the same question first, so
/// a page without WebGPU is refused before `create`.
library;

import 'dart:js_interop';
import 'dart:js_interop_unsafe';
import 'dart:typed_data';

import '../runtime/runtime_log.dart';
import 'litert_lm_js.dart'
    show
        LiteRtLmWebModule,
        LiteRtLmWebModuleError,
        awaitIfThenable,
        hasLiteRtLmWebModule,
        liteRtLmWebModuleShim,
        liteRtLmWebRuntimeMissing,
        noteOtherWebRuntimeVersion,
        noteWebDeleteFailure,
        otherWebRuntimeVersionSentence,
        readLiteRtLmWebModule;
import 'web_embedder.dart';
import 'web_runtime_version.dart';

/// `InputOverflowStrategy` in `@litert-lm/core`: `CHUNK_AND_AVERAGE: 0`,
/// `TRUNCATE: 1`, `ERROR: 2`.
int _overflowValue(LiteRtLmWebOverflowStrategy strategy) => switch (strategy) {
  LiteRtLmWebOverflowStrategy.chunkAndAverage => 0,
  LiteRtLmWebOverflowStrategy.truncate => 1,
  LiteRtLmWebOverflowStrategy.error => 2,
};

/// The module's `EmbeddingEngine` class, read from `window.litertLm` at
/// each create.
extension type _EmbeddingEngineClass._(JSObject _) implements JSObject {
  external JSPromise<_EmbeddingEngine> create(JSObject settings);
}

/// An `EmbeddingEngine` the runtime created.
extension type _EmbeddingEngine._(JSObject _) implements JSObject {
  external JSPromise<_EmbeddingResponse> computeEmbedding(
    JSAny input,
    JSObject options,
  );

  external JSAny? close();
}

/// `EmbeddingResponse`. `truncatedLength` is undefined unless the engine cut
/// the input.
extension type _EmbeddingResponse._(JSObject _) implements JSObject {
  external JSArray<JSNumber>? get embedding;
  external JSNumber? get inputLength;
  external JSNumber? get truncatedLength;
  external JSNumber? get numChunks;
}

/// The page's `fetch`, looked up at each call: a page (or a test) that
/// replaces `window.fetch` gets its own on dart2wasm as on dart2js.
JSPromise<_Response> _fetch(JSString url, JSObject init) =>
    globalContext.callMethod<JSPromise<_Response>>('fetch'.toJS, url, init);

extension type _Response._(JSObject _) implements JSObject {
  external bool get ok;
  external int get status;
  external _ReadableStream? get body;
}

extension type _ReadableStream._(JSObject _) implements JSObject {
  external _Reader getReader();
  external JSPromise<JSAny?> cancel();
}

extension type _Reader._(JSObject _) implements JSObject {
  external JSPromise<_ReadResult> read();
  external JSPromise<JSAny?> cancel();
}

extension type _ReadResult._(JSObject _) implements JSObject {
  external bool get done;
  external JSUint8Array? get value;
}

/// The [LiteRtLmWebRuntime] of the page: `window.litertLmReady` and the
/// `EmbeddingEngine` of `window.litertLm`.
final class WindowLiteRtLmWebRuntime implements LiteRtLmWebRuntime {
  const WindowLiteRtLmWebRuntime();

  @override
  Future<LiteRtLmWebRuntimeState> ensureReady() async {
    // Said before the load: a runtime of another version than the one this
    // release is measured on behaves otherwise, without a missing member.
    noteOtherWebRuntimeVersion();
    if (!hasLiteRtLmWebModule) {
      final ready = globalContext['litertLmReady'];
      if (ready == null || ready.isUndefinedOrNull) {
        // A page with the old window.Engine line is told what to replace.
        if (_legacyPage) readLiteRtLmWebModule();
        return LiteRtLmWebRuntimeState.loaderMissing;
      }
      // Module scripts are deferred: the shim may still be importing the
      // module. A rejection (the CDN import failed) propagates.
      if (ready.typeofEquals('object') && (ready as JSObject).has('then')) {
        await (ready as JSPromise<JSAny?>).toDart;
        // The module the shim imported is fetched by now.
        noteOtherWebRuntimeVersion();
      }
    }
    final module = readLiteRtLmWebModule();
    if (_missing(module).isNotEmpty) {
      return LiteRtLmWebRuntimeState.runtimeIncomplete;
    }
    // Read here too, so a page whose Backend this release cannot read is
    // refused at load, before anything is fetched.
    module.backendIds;
    return LiteRtLmWebRuntimeState.ready;
  }

  /// The page still sets a global of the old shim.
  static bool get _legacyPage =>
      (globalContext['Engine']?.typeofEquals('function') ?? false) ||
      (globalContext['EmbeddingEngine']?.typeofEquals('function') ?? false);

  /// The module's `EmbeddingEngine`; throws [LiteRtLmWebModuleError] naming
  /// it when the module has none.
  static _EmbeddingEngineClass _class(LiteRtLmWebModule module) =>
      module.classNamed('EmbeddingEngine') as _EmbeddingEngineClass;

  static List<String> _missing(LiteRtLmWebModule module) =>
      liteRtLmWebRuntimeMissing(_class(module), const [
        'computeEmbedding',
        'close',
      ]);

  @override
  List<String> get missingMembers {
    if (!hasLiteRtLmWebModule) return const [];
    try {
      return _missing(readLiteRtLmWebModule());
    } on LiteRtLmWebModuleError {
      return const [];
    }
  }

  /// `navigator.gpu.requestAdapter({powerPreference: 'high-performance'})`:
  /// the adapter `@litert-lm/core` itself asks for before it creates
  /// a GPU engine (`createDefaultWebGpuDevice` in `litertlm_web.js`). The
  /// adapter is only looked at: the runtime requests its own device from its
  /// own adapter in `EmbeddingEngine.create`.
  @override
  Future<LiteRtLmWebGpuSupport> webGpuSupport() async {
    final navigator = globalContext['navigator'];
    if (navigator == null || navigator.isUndefinedOrNull) {
      return LiteRtLmWebGpuSupport.noWebGpu;
    }
    final gpu = (navigator as JSObject)['gpu'];
    if (gpu == null || gpu.isUndefinedOrNull) {
      return LiteRtLmWebGpuSupport.noWebGpu;
    }
    final options = JSObject()..['powerPreference'] = 'high-performance'.toJS;
    final adapter = await (gpu as JSObject)
        .callMethod<JSPromise<JSAny?>>('requestAdapter'.toJS, options)
        .toDart;
    return adapter == null || adapter.isUndefinedOrNull
        ? LiteRtLmWebGpuSupport.noAdapter
        : LiteRtLmWebGpuSupport.available;
  }

  @override
  Future<LiteRtLmWebEngine> create(LiteRtLmWebEngineSettings settings) async {
    // Read again here: the class and the ids are the page module's own.
    final module = readLiteRtLmWebModule();
    final engineClass = _class(module);
    final ids = module.backendIds;
    final js = JSObject()
      ..['model'] = settings.modelUrl.toJS
      ..['backend'] = ids.idOf(settings.backend).toJS
      ..['maxInputLength'] = settings.maxInputLength.toJS;
    // A blob: URL is new in every document, so the runtime's own model cache
    // (on by default from 0.21.0, keyed by the URL) never hits: each load
    // re-reads the file and writes it to that cache again, and the model is
    // stored twice.
    if (settings.modelUrl.startsWith('blob:')) {
      js['modelCache'] = false.toJS;
    }
    // Absent, never null: the runtime tests `!== undefined`, and a null
    // visionBackend would ask for a tower with no backend.
    if (settings.visionBackend case final vision?) {
      js['visionBackend'] = ids.idOf(vision).toJS;
    }
    // The same rule: absent = the audio tower disabled.
    if (settings.audioBackend case final audio?) {
      js['audioBackend'] = ids.idOf(audio).toJS;
    }
    if (settings.minInputLength case final min?) {
      js['minInputLength'] = min.toJS;
    }
    if (settings.visionTokensPerImage case final budget?) {
      js['visionTokensPerImage'] = budget.toJS;
    }
    if (settings.minVisionTokensPerImage case final minBudget?) {
      js['minVisionTokensPerImage'] = minBudget.toJS;
    }
    final _EmbeddingEngine engine;
    try {
      engine = await engineClass.create(js).toDart;
    } catch (e) {
      final version = otherWebRuntimeVersionSentence();
      if (version == null) rethrow;
      throw _OtherVersionCreateFailure('$e. $version');
    }
    return _WindowEngine(engine);
  }

  /// `fetch(url)`, read until [length] bytes arrived, then cancelled. An
  /// `http(s):` URL also asks for just that range (`Range` is a
  /// CORS-safelisted header); a `blob:` URL — the page's own copy, Cache API
  /// or OPFS — is a local read either way.
  @override
  Future<Uint8List> readPrefix(String url, int length) async {
    final init = JSObject();
    if (url.startsWith('http:') || url.startsWith('https:')) {
      init['headers'] = JSObject()..['Range'] = 'bytes=0-${length - 1}'.toJS;
    }
    final response = await _fetch(url.toJS, init).toDart;
    if (!response.ok) {
      // An error page can be large or streamed: drop it before throwing.
      try {
        await response.body?.cancel().toDart;
      } catch (e) {
        runtimeLog('[LiteRtLmWebEmbedder] cancelling the read of $url: $e');
      }
      throw StateError('fetch($url) answered HTTP ${response.status}');
    }
    final body = response.body;
    if (body == null) return Uint8List(0);
    final reader = body.getReader();
    final bytes = BytesBuilder(copy: false);
    try {
      while (bytes.length < length) {
        final chunk = await reader.read().toDart;
        if (chunk.done) break;
        if (chunk.value case final value?) bytes.add(value.toDart);
      }
    } finally {
      try {
        // Stops the rest of the body: a few KB were wanted, not the model.
        await reader.cancel().toDart;
      } catch (e) {
        runtimeLog('[LiteRtLmWebEmbedder] cancelling the read of $url: $e');
      }
    }
    final read = bytes.takeBytes();
    return read.length > length ? Uint8List.sublistView(read, 0, length) : read;
  }
}

final class _WindowEngine implements LiteRtLmWebEngine {
  _WindowEngine(this._engine);

  final _EmbeddingEngine _engine;

  @override
  Future<LiteRtLmWebEmbedding> computeEmbedding(
    LiteRtLmWebInput input,
    LiteRtLmWebEmbeddingOptions options,
  ) async {
    final JSAny part = switch (input) {
      LiteRtLmWebParts(:final parts) => [
        for (final part in parts) _part(part),
      ].toJS,
      _ => _part(input),
    };
    final jsOptions = JSObject()
      ..['normalize'] = options.normalize.toJS
      ..['insertSpecialTokens'] = options.insertSpecialTokens.toJS
      ..['inputOverflowStrategy'] = _overflowValue(
        options.inputOverflowStrategy,
      ).toJS;
    // Absent, never null: the runtime passes them on as optional values.
    if (options.outputSize case final size?) {
      jsOptions['outputSize'] = size.toJS;
    }
    if (options.visionTokensPerImage case final budget?) {
      jsOptions['visionTokensPerImage'] = budget.toJS;
    }
    final response = await _engine.computeEmbedding(part, jsOptions).toDart;
    final values =
        response.embedding ??
        (throw StateError('computeEmbedding returned no embedding'));
    return (
      embedding: [for (final v in values.toDart) v.toDartDouble],
      inputLength: _int(response.inputLength, 'inputLength'),
      truncatedLength: response.truncatedLength == null
          ? null
          : _int(response.truncatedLength, 'truncatedLength'),
      numChunks: response.numChunks == null
          ? 1
          : _int(response.numChunks, 'numChunks'),
    );
  }

  /// One part as `computeEmbedding` takes it: a string, or `{type, data}`.
  static JSAny _part(LiteRtLmWebInput input) => switch (input) {
    LiteRtLmWebText(:final text) => text.toJS,
    LiteRtLmWebImage(:final bytes) => _media('image', bytes),
    LiteRtLmWebAudio(:final bytes) => _media('audio', bytes),
    LiteRtLmWebParts() => throw ArgumentError.value(
      input,
      'input',
      'parts inside parts',
    ),
  };

  /// `{type, data: ArrayBuffer}` of exactly the file — what the runtime
  /// itself makes of a Blob before handing it to WebAssembly. A fresh copy:
  /// the input's bytes are an unmodifiable view, whose buffer has no JS twin.
  static JSObject _media(String type, Uint8List bytes) => JSObject()
    ..['type'] = type.toJS
    ..['data'] = Uint8List.fromList(bytes).buffer.toJS;

  @override
  Future<void> delete() async {
    try {
      await awaitIfThenable(_engine.close());
    } catch (e) {
      noteWebDeleteFailure('An embedding engine', e);
      rethrow;
    }
  }

  static int _int(JSNumber? value, String field) {
    if (value == null) {
      throw StateError('computeEmbedding returned no $field');
    }
    final number = value.toDartDouble;
    if (number != number.truncateToDouble()) {
      throw StateError('computeEmbedding returned a non-integer $field');
    }
    return number.toInt();
  }
}

/// A failed `EmbeddingEngine.create` on a page that loaded another
/// `@litert-lm/core` than this release runs on: the runtime's error, then
/// the version to import.
final class _OtherVersionCreateFailure implements Exception {
  const _OtherVersionCreateFailure(this.message);

  final String message;

  @override
  String toString() => message;
}
