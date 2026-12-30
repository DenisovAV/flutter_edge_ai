import 'package:flutter/foundation.dart'
    show
        kIsWeb,
        defaultTargetPlatform,
        listEquals,
        setEquals,
        TargetPlatform,
        visibleForTesting;
import 'package:path/path.dart' as path;
import 'package:flutter_edge_ai/src/decision_model/decision_model_provider.dart';
import 'package:flutter_edge_ai/src/decision_model/decision_model_registry.dart';
import 'package:flutter_edge_ai/src/image_gen/image_generator_provider.dart';
import 'package:flutter_edge_ai/src/image_gen/image_generator_registry.dart';
import 'package:flutter_edge_ai/src/model_management/decision_slot.dart';
import 'package:flutter_edge_ai/src/model_management/model_leases.dart'
    show ModelLeases;
import 'package:flutter_edge_ai/src/model_management/image_gen_slot.dart';
import 'package:flutter_edge_ai/src/model_management/forgets_initialization.dart';
import 'package:flutter_edge_ai/src/lifecycle/lifecycle_lane.dart';
import 'package:flutter_edge_ai/src/lifecycle/zone_safe_tail.dart';
import 'package:flutter_edge_ai/src/model_management/reads_no_file.dart';
import 'package:flutter_edge_ai/src/model_management/utils/local_file.dart'
    show FileIdentity, appFileLocator, compareFiles, filesUnder;
import 'package:flutter_edge_ai/src/api/inference_installation_builder.dart';
import 'package:flutter_edge_ai/src/api/install_expectations.dart'
    show
        activeModelsOf,
        activeOfRoleType,
        refuseRemovingActive,
        refuseRemovingFor;
import 'package:flutter_edge_ai/src/api/installations.dart';
import 'package:flutter_edge_ai/src/api/embedding_installation_builder.dart';
import 'package:flutter_edge_ai/src/model_management/active_embedding_identity.dart'
    show noActiveEmbedderError;
import 'package:flutter_edge_ai/src/embedding/embedder_cache.dart'
    show embedderCacheOf;
import 'package:flutter_edge_ai/src/lifecycle/slot_model_cache.dart'
    show decisionRemovalOf, imageGenRemovalOf, sttRemovalOf, ttsRemovalOf;
import 'package:flutter_edge_ai/src/api/decision_installation_builder.dart';
import 'package:flutter_edge_ai/src/decision_model/active_decision_model.dart'
    show openDecisionModelOf;
import 'package:flutter_edge_ai/src/api/custom_installation_builder.dart';
import 'package:flutter_edge_ai/src/api/image_gen_installation_builder.dart';
import 'package:flutter_edge_ai/src/image_gen/image_generator.dart'
    show ImageGenerator;
import 'package:flutter_edge_ai/src/image_gen/image_generation.dart'
    show ImageGenConfig;
import 'package:meta/meta.dart' show experimental;
import 'package:flutter_edge_ai/src/decision_model/decision_model.dart'
    show DecisionModel;
import 'package:flutter_edge_ai/src/lifecycle/inference_model_cache.dart'
    show inferenceModelCacheOf;
import 'package:flutter_edge_ai/src/model_management/install_rule.dart'
    show
        coreCopyLocation,
        foreignReaderMessage,
        foreignRecordMessage,
        foreignRecordOwnedStoragePaths,
        foreignRecordStoragePaths,
        recordedFileLocation,
        sameModelSource;
import 'package:flutter_edge_ai/src/api/stt_installation_builder.dart';
import 'package:flutter_edge_ai/src/api/tts_installation_builder.dart';
import 'package:flutter_edge_ai/src/di/service_registry.dart';
import 'package:flutter_edge_ai/src/model_file_manager_interface.dart'
    show ModelFileManager;
import 'package:flutter_edge_ai/src/services/file_system_service.dart';
import 'package:flutter_edge_ai/src/infrastructure/web_file_system_service.dart'
    show WebFileSystemService;
import 'package:flutter_edge_ai/src/domain/model_source.dart';
import 'package:flutter_edge_ai/src/domain/web_storage_mode.dart';
import 'package:flutter_edge_ai/src/infrastructure/web_download_service_stub.dart'
    if (dart.library.js_interop) 'package:flutter_edge_ai/src/infrastructure/web_download_service.dart';
import 'package:flutter_edge_ai/src/model_management/web_stored_bytes_stub.dart'
    if (dart.library.js_interop) 'package:flutter_edge_ai/src/model_management/web_stored_bytes.dart';
import 'package:flutter_edge_ai/src/model.dart';
import 'package:flutter_edge_ai/src/registry/engine_registry.dart';
import 'package:flutter_edge_ai/src/registry/multi_model_engine.dart'
    show MultiModelEngine;
import 'package:flutter_edge_ai/src/registry/runtime_config.dart'
    show ActiveModelParams;
import 'package:flutter_edge_ai/src/registry/embedding_registry.dart';
import 'package:flutter_edge_ai/src/registry/stt_registry.dart';
import 'package:flutter_edge_ai/src/registry/tts_registry.dart';
import 'package:flutter_edge_ai/src/registry/skill_executor_registry.dart';
import 'package:flutter_edge_ai/src/registry/hugging_face_resolver.dart';
import 'package:flutter_edge_ai/src/registry/hugging_face_resolver_registry.dart';
import 'package:flutter_edge_ai/src/registry/hugging_face_resolver_source.dart';
import 'package:flutter_edge_ai/src/registry/inference_engine_provider.dart';
import 'package:flutter_edge_ai/src/registry/embedding_backend_provider.dart';
import 'package:flutter_edge_ai/src/registry/embedding_tokenizer_provider.dart';
import 'package:flutter_edge_ai/src/registry/embedding_tokenizer_registry.dart';
import 'package:flutter_edge_ai/src/registry/stt_backend_provider.dart';
import 'package:flutter_edge_ai/src/registry/tts_backend_provider.dart';
import 'package:flutter_edge_ai/src/registry/skill_executor_provider.dart';
import 'package:flutter_edge_ai/src/utils/edge_ai_log.dart';
import 'package:flutter_edge_ai/src/interface.dart';
import 'package:flutter_edge_ai/src/model_management/model_specs.dart';
import 'package:flutter_edge_ai/src/model_management/v2/installation_draft.dart'
    show InstallationDraft, filelessCarrier, filelessCarrierOf;
import 'package:flutter_edge_ai/src/model_management/installation_manifest.dart'
    show InstallationManifest;
import 'package:flutter_edge_ai/src/api/v2_route.dart' show cacheRemovalOf;
import 'package:flutter_edge_ai/src/model_management/installation_id.dart'
    show isInstallationId;
import 'package:flutter_edge_ai/src/domain/multimodal_order.dart';
import 'package:flutter_edge_ai/src/domain/platform_types.dart';
import 'package:flutter_edge_ai/src/domain/no_active_model_error.dart';
import 'package:flutter_edge_ai/src/catalog/model_catalog.dart';
import 'package:flutter_edge_ai/src/catalog/registered_catalog.dart';
import 'package:flutter_edge_ai/src/registry/provider_selection.dart'
    show forgetLoadedProviders;

/// Modern API facade for Flutter Edge AI
///
/// Provides clean, type-safe API for model management and inference.
///
/// ## Initialization
///
/// Initialize once at app startup:
/// ```dart
/// void main() {
///   FlutterEdgeAi.initialize(
///     huggingFaceToken: 'hf_...',     // Optional: for gated models
///     maxDownloadRetries: 10,         // Optional: default is 10
///   );
///   runApp(MyApp());
/// }
/// ```
///
/// ## Install Models
///
/// ```dart
/// // From network
/// final installation = await FlutterEdgeAi.installModel(
///   modelType: ModelType.gemmaIt,
/// )
///   .fromNetwork('https://huggingface.co/.../model.bin')
///   .withProgress((progress) => print('Progress: $progress%'))
///   .install();
///
/// // From asset
/// await FlutterEdgeAi.installModel(
///   modelType: ModelType.gemmaIt,
/// )
///   .fromAsset('models/gemma.bin')
///   .install();
///
/// // From bundled resource
/// await FlutterEdgeAi.installModel(
///   modelType: ModelType.gemmaIt,
/// )
///   .fromBundled('gemma.bin')
///   .install();
///
/// // From external file
/// await FlutterEdgeAi.installModel(
///   modelType: ModelType.gemmaIt,
/// )
///   .fromFile('/path/to/model.bin')
///   .install();
/// ```
///
/// ## Load Models
///
/// ```dart
/// // Get active model after installation
/// final model = await FlutterEdgeAi.getActiveModel(maxTokens: 1024);
/// final session = await model.openSession();
/// try {
///   final response = await session.getResponse();
/// } finally {
///   await session.close();
/// }
/// ```
class FlutterEdgeAi {
  /// Controls flutter_edge_ai's internal log verbosity.
  ///
  /// Of the log this value controls, release builds print the start-up
  /// notices about active models that could not be restored (no model output
  /// or prompts reach logcat/syslog); debug builds print according to this
  /// value. Default [EdgeAiLogLevel.info]. Use [EdgeAiLogLevel.verbose] to see
  /// model output and prompts while debugging. [EdgeAiLogLevel.none]
  /// silences this log, those notices included.
  ///
  /// Some messages are printed in every build whatever logLevel says:
  /// warnings about failures the app would not otherwise see, and a few
  /// notices (for example the NPU's greedy-decoding note, once per engine,
  /// and the hidden-reasoning note, once per chat).
  ///
  /// Note: this is a process-global, per-isolate setting; set it once at
  /// startup. Background isolates snapshot the value at spawn time.
  static EdgeAiLogLevel get logLevel => edgeAiLogLevel;
  static set logLevel(EdgeAiLogLevel value) => edgeAiLogLevel = value;

  /// Initialize Flutter Edge AI
  ///
  /// Call this once at app startup before using any other API. Every install
  /// needs it, a built-in OS model's included: an install's activation runs
  /// in the lifecycle lane it sets up.
  ///
  /// Calls of [initialize] and [dispose] take effect in the order they were
  /// made, each once the one before has ended.
  ///
  /// Parameters:
  /// - [huggingFaceToken]: Optional HuggingFace API token for authenticated downloads
  /// - [maxDownloadRetries]: Maximum retry attempts for transient errors (default: 10)
  ///   Note: Auth errors (401/403/404) always fail after 1 attempt
  /// - [decisionModels]: the providers of decision models
  ///   (`installDecisionModel`, `getActiveDecisionModel`), e.g. an engine
  ///   package's `DecisionModelProvider`
  /// - [imageGenerators]: the providers of image generators
  ///   (`installImageGenerator`, `getActiveImageGenerator`), e.g. an engine
  ///   package's `ImageGeneratorProvider`

  /// - [webStorageMode]: Storage mode for web platform (default: WebStorageMode.cacheApi)
  ///   - cacheApi: Cache API with Blob URLs (for models <2GB)
  ///   - streaming: OPFS with streaming (for models >2GB like E4B, 7B, 27B)
  ///   - none: No caching (ephemeral, for development)
  ///   Note: This parameter only affects web platform, ignored on mobile
  ///
  /// Example:
  /// ```dart
  /// void main() async {
  ///   WidgetsFlutterBinding.ensureInitialized();
  ///
  ///   // For small models (<2GB) - default
  ///   await FlutterEdgeAi.initialize();
  ///
  ///   // For large models (>2GB)
  ///   await FlutterEdgeAi.initialize(
  ///     webStorageMode: WebStorageMode.streaming,
  ///   );
  ///
  ///   runApp(MyApp());
  /// }
  /// ```
  ///
  /// Throws [StateError], registering nothing, when a provider's catalog
  /// ([ModelCatalogSource]) lists a variant that names another catalog, or
  /// a catalog model id whose variants are of two kinds.
  static Future<void> initialize({
    String? huggingFaceToken,
    int maxDownloadRetries = 10,
    WebStorageMode webStorageMode = WebStorageMode.cacheApi,
    // Opt-in registration. Engines/backends are FULLY opt-in: core registers
    // NONE by default. Pass the providers from the packages you use, e.g.
    // `LiteRtLmEngine()` (flutter_edge_ai_litertlm), `LiteRtEmbeddingBackend()`
    // (flutter_edge_ai_litertlm), `GemmaEmbeddingTokenizers()`
    // (flutter_edge_ai_embeddings). If the lists are empty, the first
    // createModel / createEmbeddingModel throws a clear "add the engine
    // package" StateError.
    List<InferenceEngineProvider> inferenceEngines = const [],
    List<EmbeddingBackendProvider> embeddingBackends = const [],
    // Which tokenizer a model needs is a property of the MODEL, not of the
    // engine running it, so the engine asks for one instead of naming one.
    // Implementations live in flutter_edge_ai_embeddings (they pull
    // dart_sentencepiece_tokenizer); core holds only the contract. Empty
    // default: an app that never embeds passes nothing and pays nothing.
    List<EmbeddingTokenizerProvider> embeddingTokenizers = const [],
    List<SttBackendProvider> sttBackends = const [],
    List<TtsBackendProvider> ttsBackends = const [],
    List<DecisionModelProvider> decisionModels = const [],
    List<ImageGeneratorProvider> imageGenerators = const [],
    // Opt-in agentic "skills" runtime, provided by the `flutter_edge_ai_agent`
    // package (each executor `implements SkillExecutorProvider`). Core holds
    // only this list + the probe-chain [SkillExecutorRegistry]; the concrete
    // `SkillExecutor` / `SkillResult` types live in the agent package so core
    // stays dependency-free (no webview_flutter / url_launcher). Empty default
    // is a no-op — existing apps are unaffected.
    List<SkillExecutorProvider> skillExecutors = const [],
    // Opt-in resolvers that turn a Hugging Face repo id into a
    // [ResolvedHfModel] by reading that repo's deployment metadata (e.g.
    // flutter_edge_ai_litertlm reads `litertlm_manifest.json`), for any role
    // (each declares its own `type`). Consumed by [resolveHuggingFace] and the
    // installers' `fromHuggingFace`; registered BEFORE the resolvers the
    // providers above carry (HuggingFaceResolverSource), so one here wins the
    // equal-priority tie within its role. Empty default is a no-op.
    List<HuggingFaceResolver> huggingFaceResolvers = const [],

    /// Optional host-provided broadcast of download task updates (mobile).
    ///
    /// On iOS/Android, events must be [TaskUpdate] values from
    /// `package:background_downloader` — the same shape as
    /// [FileDownloader.updates]. Ignored on web.
    ///
    /// **You almost certainly do not need this.** When omitted, flutter_edge_ai
    /// registers callbacks scoped to its own task group and never touches
    /// `FileDownloader().updates`, so the stream stays entirely yours (#445).
    ///
    /// Do NOT pass a stream sourced from `FileDownloader().updates` itself:
    /// that stream takes a single subscription, so forwarding it here recreates
    /// the exact conflict this option once existed to work around. Pass a hub
    /// only if you genuinely synthesise task updates from somewhere else.
    ///
    /// Each update must carry the [Task] the download enqueued: forward it
    /// unchanged, or as a `copyWith` of it, which keeps its `taskId` and
    /// `creationTime`. On iOS and Android a download takes only the updates of
    /// its own task, by both; an update whose task was rebuilt (a new
    /// `creationTime`) is ignored with a warning. A fresh download has no
    /// watchdog, so it then waits until it is cancelled.
    ///
    /// A hub must forward each update as it arrives, not after a timer or
    /// other I/O. On Android flutter_edge_ai calls
    /// `FileDownloader().resumeFromBackground()` at startup and keeps the
    /// downloads of its own that finished while the app was closed, so that an
    /// install records the file instead of downloading it again; a replayed
    /// update the hub forwards late comes too late for that install. Not
    /// covered either way: an app that calls `resumeFromBackground()` itself
    /// (the replay then goes to the app), an update the app handles in a
    /// background engine, and iOS.
    Stream<Object>? downloadUpdatesStream,

    /// Optional custom model file storage (e.g. outside Documents).
    ///
    /// [FileSystemService] is exported from the public barrel
    /// (`package:flutter_edge_ai/flutter_edge_ai.dart`); pass an
    /// implementation from your app or tests.
    FileSystemService? fileSystemService,
  }) async {
    // Runs after every initialize and dispose called before it has ended. A
    // dispose waits for a running lifecycle step: from inside that step the
    // wait would be for itself.
    if (_disposesPending > 0 && LifecycleLane.inStep) {
      throw StateError(
        'FlutterEdgeAi.initialize was called from inside a model install, '
        'activation or uninstall while FlutterEdgeAi.dispose waits for it; '
        'call it after that one ends.',
      );
    }
    final endTurn = await _takeTurn();
    try {
      // Before anything registers: a catalog whose variants name another
      // catalog would install models no load can run (design 13).
      final offering = [
        ...inferenceEngines,
        ...embeddingBackends,
        ...sttBackends,
        ...ttsBackends,
        ...decisionModels,
        ...imageGenerators,
      ];
      final registered = [
        ...EngineRegistry.instance.registered,
        ...EmbeddingRegistry.instance.registered,
        ...SttRegistry.instance.registered,
        ...TtsRegistry.instance.registered,
        ...DecisionModelRegistry.instance.registered,
        ...ImageGeneratorRegistry.instance.registered,
      ];
      checkCatalogNames(offering, registered: registered);
      // A catalog model id carries one kind of variant.
      checkCatalogKinds(offering, registered: registered);
      // Read (and checked) before anything registers: a provider whose resolver
      // serves another role refuses the whole initialize, not half of it.
      final providerResolvers = [
        ...engineHuggingFaceResolvers(inferenceEngines),
        ..._providerHuggingFaceResolvers(
          embeddingBackends,
          ModelManagementType.embedding,
          'embeddingBackends',
        ),
        ..._providerHuggingFaceResolvers(
          sttBackends,
          ModelManagementType.stt,
          'sttBackends',
        ),
        ..._providerHuggingFaceResolvers(
          ttsBackends,
          ModelManagementType.tts,
          'ttsBackends',
        ),
      ];
      await ServiceRegistry.initialize(
        huggingFaceToken: huggingFaceToken,
        maxDownloadRetries: maxDownloadRetries,
        webStorageMode: webStorageMode,
        downloadUpdatesStream: downloadUpdatesStream,
        fileSystemService: fileSystemService,
      );

      if (inferenceEngines.isNotEmpty) {
        EngineRegistry.instance.registerAll(inferenceEngines);
      }
      if (embeddingBackends.isNotEmpty) {
        EmbeddingRegistry.instance.registerAll(embeddingBackends);
      }
      if (embeddingTokenizers.isNotEmpty) {
        EmbeddingTokenizerRegistry.instance.registerAll(embeddingTokenizers);
      }
      if (sttBackends.isNotEmpty) {
        SttRegistry.instance.registerAll(sttBackends);
      }
      if (ttsBackends.isNotEmpty) {
        TtsRegistry.instance.registerAll(ttsBackends);
      }
      if (decisionModels.isNotEmpty) {
        DecisionModelRegistry.instance.registerAll(decisionModels);
      }
      if (imageGenerators.isNotEmpty) {
        ImageGeneratorRegistry.instance.registerAll(imageGenerators);
      }
      if (skillExecutors.isNotEmpty) {
        SkillExecutorRegistry.instance.registerAll(skillExecutors);
      }
      if (huggingFaceResolvers.isNotEmpty) {
        HuggingFaceResolverRegistry.instance.registerAll(huggingFaceResolvers);
      }
      // Auto-register resolvers that ride on the providers themselves (one
      // that `implements HuggingFaceResolverSource` — LiteRtLmEngine, OnnxEngine,
      // BuiltInAiEngine, or an embedding/STT/TTS backend). Registered AFTER the
      // explicit list so an app-supplied resolver wins the equal-priority tie
      // within its role (findFor: first-registered). Dedup is handled by
      // registerAll (a `const` resolver passed both explicitly and via its
      // provider is the same instance → registered once).
      if (providerResolvers.isNotEmpty) {
        HuggingFaceResolverRegistry.instance.registerAll(providerResolvers);
      }

      // Single-flight model-manager init: restore the previously-active model
      // identity from storage before the app reads it (#227/#314). Awaited here
      // so the first getActiveModel/isModelInstalled after initialize() can't
      // race an in-flight restore. Restore failure degrades to no-active-model.
      await FlutterEdgeAiPlugin.instance.modelManager.ensureInitialized();
      // Web: the start clean-up of unrecorded downloads, after the restore
      // and outside it: a lane step the restore can wait for would otherwise
      // wait for it in turn. Never throws.
      if (kIsWeb) await startWebStoredBytes();
    } finally {
      endTurn();
    }
  }

  /// Start building an inference model installation
  ///
  /// Returns type-safe builder for installing inference models with optional
  /// LoRA weights. `install()` makes the model the active inference model,
  /// unless it is given `activate: false`.
  ///
  /// Parameters:
  /// - [modelType]: Model type (gemmaIt, deepSeek, qwen, etc.). May be left
  ///   out for `fromCatalog` (the variant gives it) and `fromHuggingFace`
  ///   (the repo's manifest gives it, else [ModelType.general]); any other
  ///   source's install throws [StateError] without one.
  /// - [fileType]: File type (task, binary, litertlm, ...). Left out, the
  ///   catalog variant's for `fromCatalog`, else task.
  ///
  /// Example:
  /// ```dart
  /// // Install Gemma model
  /// await FlutterEdgeAi.installModel(
  ///   modelType: ModelType.gemmaIt,
  ///   fileType: ModelFileType.litertlm,
  /// )
  ///   .fromNetwork('https://example.com/model.litertlm', token: 'hf_...')
  ///   .withProgress((p) => print('$p%'))
  ///   .install();
  ///
  /// // Install DeepSeek with LoRA weights
  /// await FlutterEdgeAi.installModel(
  ///   modelType: ModelType.deepSeek,
  ///   fileType: ModelFileType.litertlm,
  /// )
  ///   .fromNetwork('https://example.com/model.litertlm')
  ///   .withLoraFromNetwork('https://example.com/lora.bin')
  ///   .install();
  /// ```
  static InferenceInstallationBuilder installModel({
    ModelType? modelType,
    ModelFileType? fileType,
  }) {
    return InferenceInstallationBuilder(
      modelType: modelType,
      fileType: fileType,
    );
  }

  /// Start building an embedding model installation
  ///
  /// Returns type-safe builder for installing embedding models (requires model + tokenizer).
  /// The model will be automatically set as the active embedding model after installation.
  ///
  /// Example:
  /// ```dart
  /// await FlutterEdgeAi.installEmbedder()
  ///   .modelFromNetwork('https://example.com/model.tflite', token: 'hf_...')
  ///   .tokenizerFromNetwork('https://example.com/tokenizer.model', token: 'hf_...')
  ///   .withModelProgress((p) => print('Model: $p%'))
  ///   .withTokenizerProgress((p) => print('Tokenizer: $p%'))
  ///   .install();
  /// ```
  static EmbeddingInstallationBuilder installEmbedder() {
    return EmbeddingInstallationBuilder();
  }

  /// Start building an STT (speech-to-text) model installation
  ///
  /// Returns a type-safe builder for installing STT models (requires model +
  /// tokenizer + [SttInstallationBuilder.ofType]). The model will be
  /// automatically set as the active STT model after installation.
  ///
  /// Example:
  /// ```dart
  /// await FlutterEdgeAi.installStt()
  ///   .modelFromNetwork('https://example.com/model.tflite', token: 'hf_...')
  ///   .tokenizerFromNetwork('https://example.com/tokenizer.json', token: 'hf_...')
  ///   .ofType(SttModelType.moonshine)
  ///   .withModelProgress((p) => print('Model: $p%'))
  ///   .withTokenizerProgress((p) => print('Tokenizer: $p%'))
  ///   .install();
  /// ```
  static SttInstallationBuilder installStt() {
    return SttInstallationBuilder();
  }

  /// Start building a TTS (text-to-speech) model installation
  ///
  /// Returns a type-safe builder for installing TTS models (a bundle of
  /// files, see [TtsInstallationBuilder.ofType]). The model will be
  /// automatically set as the active TTS model after installation.
  ///
  /// Example:
  /// ```dart
  /// await FlutterEdgeAi.installTts()
  ///   .fromNetwork('https://example.com/matcha/', token: 'hf_...')
  ///   .ofType(TtsModelType.matcha)
  ///   .withProgress((p) => print('$p%'))
  ///   .install();
  /// ```
  static TtsInstallationBuilder installTts() {
    return TtsInstallationBuilder();
  }

  /// The models the packages passed to [initialize] offer, as one catalog.
  ///
  /// Each engine or backend that implements [ModelCatalogSource] adds its
  /// catalog, so only models a registered package can run are listed. A model
  /// two packages offer is one model; the variants of the package registered
  /// first come first. Choose a variant with [CatalogModel.variantFor] and
  /// install it with [installModelFromCatalog] (an LLM) or `fromCatalog` on
  /// [installEmbedder], [installStt], [installTts], [installDecisionModel] or
  /// [installImageGenerator].
  ///
  /// Throws [StateError] before [initialize] and after [dispose], when two
  /// packages offer the same variant id, and when a registered catalog breaks
  /// the id rules (a variant id that is not `<model id>/<slug>`, a model id
  /// with a `/`, a variant listed twice): one faulty catalog makes the whole
  /// getter throw, rather than leave a variant no id finds.
  static ModelCatalog get catalog {
    // Throws the not-initialized StateError.
    final registry = ServiceRegistry.instance;
    final providers = [
      ...EngineRegistry.instance.registered,
      ...EmbeddingRegistry.instance.registered,
      ...SttRegistry.instance.registered,
      ...TtsRegistry.instance.registered,
      ...DecisionModelRegistry.instance.registered,
      ...ImageGeneratorRegistry.instance.registered,
    ];
    // Built once for the registered providers (in their order): a getter an
    // app reads from build() does not merge the catalogs again.
    if (_catalog case (final r, final p, final c)
        when identical(r, registry) && listEquals(p, providers)) {
      return c;
    }
    final built = RegisteredCatalog(providers);
    _catalog = (registry, providers, built);
    return built;
  }

  static (ServiceRegistry, List<Object>, ModelCatalog)? _catalog;

  /// An installation builder for the LLM [variant]: its model type and file
  /// type, its pinned URL, the name the file is installed under and its
  /// size, which is checked before the model becomes active (not on the web,
  /// where the browser keeps the file). On the web a file over 2 GiB is
  /// refused before it downloads in every storage mode but
  /// `WebStorageMode.streaming`, the one that holds it.
  ///
  /// [token] is used for the download; without it, the token passed to
  /// [initialize] is used for huggingface.co. [foreground] is
  /// `InferenceInstallationBuilder.fromNetwork(foreground:)`.
  ///
  /// `install()` throws [UnsupportedError], before anything downloads, for a
  /// variant whose [CatalogVariant.backendsHere] is empty (its package does
  /// not run it in this runtime). That is a check of the runtime and its
  /// processor architecture only: whether this device has the NPU a build
  /// was compiled for, and whether the app bundled that vendor's stack, is
  /// known at load.
  ///
  /// The catalog pins each file to a revision: a model installed earlier
  /// from a `/resolve/main/` URL (or an older pin) is another source under
  /// the same name, and its first install from the catalog downloads the
  /// file again. When an active model of any kind reads a file of that name,
  /// `install()` throws [StateError] before the download instead of writing
  /// over it (not on the web), naming that model and the call that
  /// uninstalls it: uninstall it first, then install.
  ///
  /// ```dart
  /// final variant = FlutterEdgeAi.catalog
  ///     .byId('gemma-4-e2b-it')!
  ///     .variantFor(backend: PreferredBackend.gpu)! as InferenceVariant;
  /// await FlutterEdgeAi.installModelFromCatalog(variant)
  ///     .withProgress((p) => print('$p%'))
  ///     .install();
  /// final model = await FlutterEdgeAi.getActiveModel(
  ///   defaults: variant.runtimeDefaults,
  /// );
  /// ```
  static InferenceInstallationBuilder installModelFromCatalog(
    InferenceVariant variant, {
    String? token,
    bool? foreground,
  }) => InferenceInstallationBuilder().fromCatalog(
    variant,
    token: token,
    foreground: foreground,
  );

  /// Check if a model is installed
  ///
  /// True also for a file a newer version of the app installed as a kind of
  /// model this version does not know: it is installed under that name, but
  /// [listInstalledModels] does not list it, and this version neither loads
  /// nor activates it: an install or activation of that file is refused with
  /// a [ModelStorageException].
  ///
  /// Parameters:
  /// - [modelId]: Model filename (e.g., 'gemma-2b-it-cpu-int4.bin')
  static Future<bool> isModelInstalled(String modelId) async {
    final repository = ServiceRegistry.instance.modelRepository;
    // The name is taken either way; activating it is refused.
    return await repository.isInstalled(modelId) ||
        await repository.isUnknownRecord(modelId);
  }

  /// List all installed models
  ///
  /// The models this version of the app can load. A file a newer version
  /// installed as a kind of model this version does not know is not listed,
  /// though [isModelInstalled] answers true for it; it is kept, and
  /// [cleanupStorage] keeps its files.
  static Future<List<String>> listInstalledModels() async {
    final repository = ServiceRegistry.instance.modelRepository;
    final models = await repository.listInstalled();
    return models.map((m) => m.id).toList();
  }

  /// Every installation of [type], or of every kind, ordered by name, then
  /// id: each with the id an install's result returned (`installationId`),
  /// its state, whether it is active, and its files. One snapshot: no
  /// install, uninstall or activation changes it half-way.
  ///
  /// An installation installed with `fromNetwork`, `fromAsset`,
  /// `fromHuggingFace` or `fromCatalog` on Android, iOS and desktop, and a
  /// built-in OS model there, is [InstallationState.installed]: its id makes
  /// it active ([activateModel], [activateEmbedder], [activateStt],
  /// [activateTts]) and uninstalls it. One that `uninstallModel` of a file
  /// left without a file it needs is [InstallationState.damaged]: installing
  /// it again repairs it.
  ///
  /// Every other model (installed with `fromFile` or `fromBundled`, by an
  /// earlier release of the app, and every model on the web) is one
  /// [InstallationState.legacy] entry per file, a multi-file model and an
  /// earlier release's directory model included; its name is the file's.
  /// So a voice or a custom model installed by records (`fromFile`,
  /// `fromBundled`, the web) is listed once per file, and its id uninstalls
  /// that file alone: uninstall the whole model with `uninstallTts` or
  /// `uninstallCustomModel`. An activation by such an id throws
  /// [ArgumentError] (install the model with `install()`, which makes it
  /// active). So on the web no model is made active by its id in this
  /// release. A model an earlier release installed under a name an
  /// installation now holds is listed once that installation is gone, as it
  /// then answers for the name again.
  ///
  /// The id of a `fromFile` file is its path as recorded, spelled as it was
  /// given (on Windows `C:\m\a.task` and `c:/m/a.task` are two ids). On
  /// iOS the id stays when an app update or a restore moves the app's data
  /// container: the record keeps the path it was installed from. An
  /// installation can also go without an uninstall: one whose files a backup
  /// restore did not bring back is dropped at the next start. Read the ids
  /// from here rather than storing them across launches. Two `fromFile`
  /// files of one name picked for two roles (an LLM folder and a Whisper
  /// folder, each `genai_config.json`) are one entry, the last pick's; each
  /// model is still restored from its own file.
  ///
  /// Not listed: a built-in or ONNX model on the web, which is no
  /// installation; an installation a later release of the app wrote, or one
  /// this release cannot read (said at the start). Both of the latter keep
  /// their files on disk.
  ///
  /// A built-in OS model is listed because it was installed, not because
  /// the operating system has it now: whether it can run on this device is
  /// the built-in AI package's to say (`flutter_edge_ai_builtin_ai`).
  static Future<List<InstallationInfo>> listInstallations({
    ModelManagementType? type,
  }) => listInstallationsOf(type: type);

  /// Makes the inference installation [installationId] the active model, as
  /// its install made it ([listInstallations] lists the ids): the active
  /// model of its slot (its file under another model type) is replaced, and
  /// a model built from that one is closed.
  ///
  /// Throws [ArgumentError] for an unknown id, another kind's, or a legacy
  /// entry's (`fromFile`, `fromBundled`, an earlier release's, every model
  /// on the web): install it with `install()` instead. Throws [StateError]
  /// for a [damaged](InstallationState.damaged) installation (install it
  /// again), for one whose model cannot be rebuilt from what is stored
  /// (naming why), and when it is uninstalled or installed again while it is
  /// being made active, which then changes nothing; and
  /// [ModelStorageException] for the id of a later release's installation.
  static Future<void> activateModel(String installationId) =>
      activateInstallation(
        installationId,
        ModelManagementType.inference,
        call: 'activateModel',
      );

  /// [activateModel] for an embedding installation.
  static Future<void> activateEmbedder(String installationId) =>
      activateInstallation(
        installationId,
        ModelManagementType.embedding,
        call: 'activateEmbedder',
      );

  /// [activateModel] for a speech-to-text installation.
  static Future<void> activateStt(String installationId) =>
      activateInstallation(
        installationId,
        ModelManagementType.stt,
        call: 'activateStt',
      );

  /// [activateModel] for a text-to-speech installation.
  static Future<void> activateTts(String installationId) =>
      activateInstallation(
        installationId,
        ModelManagementType.tts,
        call: 'activateTts',
      );

  /// Get the active inference model as a ready-to-use InferenceModel
  ///
  /// Returns an InferenceModel configured with runtime parameters.
  /// The model type and file type come from the active InferenceModelSpec.
  ///
  /// Runtime parameters:
  /// - [maxTokens]: Maximum context size (default: 1024)
  /// - [preferredBackend]: CPU or GPU preference (optional)
  /// - [preferredVisionBackend]: vision-encoder backend override; null lets
  /// the engine choose (the native `.litertlm` engine reads the model file:
  /// the encoder's declared `backend_constraint`, the NPU when the encoder is
  /// compiled for one, else CPU; `InferenceModel.activeVisionBackend` says
  /// what it chose) (optional)
  /// - [preferredAudioBackend]: audio-encoder backend override; null as for
  /// [preferredVisionBackend] (optional)
  /// - [supportImage]: Enable multimodal image support (default: false)
  /// - [supportAudio]: Enable audio input, for a model with an audio encoder,
  ///   e.g. Gemma 4 or Gemma 3n `.litertlm` (E2B, E4B); on the web Gemma 4 E2B's
  ///   GPU export (default: false)
  /// - [maxNumImages]: Maximum number of images if supportImage is true: per
  ///   message natively, per conversation on the web, where the model
  ///   reserves their space up front (unset: 1)
  /// - [multimodalOrder]: the order in which a user message's images, audio
  ///   and text reach the model. Null picks the order of the active model's
  ///   type ([MultimodalOrder.forModelType]): images, text, audio for
  ///   [ModelType.gemma4], images, audio, text for every other type. Set it
  ///   for a model whose template expects another order. Changing it rebuilds
  ///   the model, as every argument here does. Read by the native LiteRT-LM
  ///   engine only (optional)
  /// - [activationDataType]: activation type for the text decoder of native
  ///   `.litertlm` models (Android, iOS, desktop); null honors the model file
  ///   (except a `ModelType.functionGemma` bundle that declares no
  ///   `prefer_activation_type`, which gets float32 on its GPU attempt),
  ///   and a value overrides LiteRT-LM's own choice (float16 on GPU by
  ///   default). Pass
  ///   [ActivationDataType.float32] if the GPU writes wrong digits — it needs
  ///   more GPU memory, and a GPU engine that cannot be created falls back to
  ///   CPU silently, so check `activeBackend` afterwards. ONNX, built-in AI
  ///   and the web engines ignore it (optional)
  /// - [maxConcurrentSessions]: cap on the sessions open at once through
  ///   `InferenceModel.openSession`. Null (the default) sets no cap, except on
  ///   native ONNX, which caps at 2 on Android and iOS. When
  ///   set, an `openSession` that would exceed it throws [StateError]. The
  ///   engines count the sessions `openSession` opened, except built-in AI,
  ///   which counts every session of the OS model, the `createSession` one
  ///   included, and there `createSession` throws too. It has no effect
  ///   where `openSession` is unsupported (an engine that does not implement
  ///   it)
  ///   (optional)
  /// - [defaults]: overridable runtime defaults from a HF manifest (see
  ///   [resolveHuggingFace] / [ResolvedHfModel.runtime]). Each explicit argument
  ///   above wins over the matching field here, which in turn wins over the SDK
  ///   default — so `getActiveModel(defaults: r.runtime)` applies the manifest's
  ///   guidance and `getActiveModel()` behaves exactly as before. NOTE: the two
  ///   session-level fields (`thinkingDeclared`, `minOutputTokens`) are NOT applied
  ///   here — forward them to `createSession` yourself.
  ///
  /// Throws:
  /// - [StateError] if no active inference model is set
  /// - `TimeoutException` if the previous model is still closing after 60 s;
  ///   its close keeps running, and a later call succeeds once it ends. A
  ///   model whose close has started when this is called is waited for,
  ///   never returned (its `isClosed` turns true once the close has ended).
  ///
  /// Example:
  /// ```dart
  /// // Install model first
  /// await FlutterEdgeAi.installModel(
  ///   modelType: ModelType.gemmaIt,
  ///   fileType: ModelFileType.litertlm,
  /// ).fromNetwork('https://example.com/model.litertlm').install();
  ///
  /// // Create with short context
  /// final shortModel = await FlutterEdgeAi.getActiveModel(
  ///   maxTokens: 512,
  /// );
  ///
  /// // Create with long context and GPU
  /// final longModel = await FlutterEdgeAi.getActiveModel(
  ///   maxTokens: 4096,
  ///   preferredBackend: PreferredBackend.gpu,
  /// );
  ///
  /// // Create with audio support (e.g. Gemma 4 or Gemma 3n .litertlm, native)
  /// final audioModel = await FlutterEdgeAi.getActiveModel(
  ///   supportAudio: true,
  /// );
  /// ```
  ///
  /// Natively, a model installed from a catalog loads only on that catalog's
  /// provider: [StateError] when it is not registered, when it declines the
  /// model, or when the installation's manifest cannot be read.
  static Future<InferenceModel> getActiveModel({
    ModelRuntimeDefaults? defaults,
    int? maxTokens,
    PreferredBackend? preferredBackend,
    PreferredBackend? preferredVisionBackend,
    PreferredBackend? preferredAudioBackend,
    bool? supportImage,
    bool? supportAudio,
    int? maxNumImages,
    MultimodalOrder? multimodalOrder,
    bool? enableSpeculativeDecoding,
    ActivationDataType? activationDataType,
    int? maxConcurrentSessions,
  }) async {
    final manager = FlutterEdgeAiPlugin.instance.modelManager;
    final activeSpec = manager.activeInferenceModel;

    if (activeSpec == null) {
      throw NoActiveModelError(
        'No active inference model set. Use FlutterEdgeAi.installModel() first.',
      );
    }

    if (activeSpec is! InferenceModelSpec) {
      throw StateError(
        'Active model is not an InferenceModelSpec. '
        'Expected InferenceModelSpec, got ${activeSpec.runtimeType}',
      );
    }

    final merged = _mergeModelDefaults(
      'getActiveModel',
      defaults: defaults,
      maxTokens: maxTokens,
      preferredBackend: preferredBackend,
      supportImage: supportImage,
      supportAudio: supportAudio,
    );

    // Create InferenceModel using identity from spec + runtime params
    return await FlutterEdgeAiPlugin.instance.obtainActiveModel(
      modelType: activeSpec.modelType,
      fileType: activeSpec.fileType,
      maxTokens: merged.maxTokens,
      preferredBackend: merged.preferredBackend,
      preferredVisionBackend: preferredVisionBackend,
      preferredAudioBackend: preferredAudioBackend,
      supportImage: merged.supportImage,
      supportAudio: merged.supportAudio,
      maxNumImages: maxNumImages,
      multimodalOrder: multimodalOrder,
      enableSpeculativeDecoding: enableSpeculativeDecoding,
      activationDataType: activationDataType,
      maxConcurrentSessions: maxConcurrentSessions,
    );
  }

  /// Opens a new model for [spec] that the caller owns, next to the active
  /// model and to other opened ones. Mobile and desktop only.
  ///
  /// [getActiveModel] gives the one active model: cached, and rebuilt when a
  /// parameter changes. [openModel] builds a new model on every call. It is
  /// never cached, a [getActiveModel] rebuild never touches it, and closing it
  /// leaves every other model open. Close it with [InferenceModel.close] when
  /// done: the plugin has no memory policy, and each open model holds its own
  /// weights and context window. On iOS a process past its memory limit is
  /// killed, with no exception to catch.
  ///
  /// [spec] must be the installed model, as `install()` returned it. Register
  /// a file without making it the active model with
  /// `installModel(…).fromFile(path).install(activate: false)`. The model
  /// holds its files until it closes: their uninstall, and another install
  /// that would replace them, throw [StateError] naming
  /// `FlutterEdgeAi.openModel`. Close it first.
  ///
  /// The engine that runs [spec] must implement [MultiModelEngine]
  /// (`LiteRtLmEngine` does); otherwise this throws [UnsupportedError] before
  /// anything is loaded. Open models share the engine cache directory
  /// [getActiveModel] uses, the native libraries the process loaded and the
  /// engine's process-wide settings (LiteRT-LM's log level). Each session on
  /// a `.litertlm` model takes its own sampling on the CPU and the GPU; on the
  /// NPU decoding is greedy whatever is passed.
  ///
  /// The parameters mean what they mean on [getActiveModel], with the same
  /// precedence over [defaults].
  ///
  /// Throws [UnsupportedError] on web and for an engine without
  /// [MultiModelEngine], [StateError] when no registered engine can run
  /// [spec], and an `Exception` when [spec] is not the installed model.
  ///
  /// Natively, a model installed from a catalog loads only on that catalog's
  /// provider: [StateError] when it is not registered, when it declines the
  /// model, or when the installation's manifest cannot be read.
  static Future<InferenceModel> openModel(
    InferenceModelSpec spec, {
    ModelRuntimeDefaults? defaults,
    int? maxTokens,
    PreferredBackend? preferredBackend,
    PreferredBackend? preferredVisionBackend,
    PreferredBackend? preferredAudioBackend,
    bool? supportImage,
    bool? supportAudio,
    int? maxNumImages,
    MultimodalOrder? multimodalOrder,
    bool? enableSpeculativeDecoding,
    ActivationDataType? activationDataType,
    int? maxConcurrentSessions,
  }) async {
    final merged = _mergeModelDefaults(
      'openModel',
      defaults: defaults,
      maxTokens: maxTokens,
      preferredBackend: preferredBackend,
      supportImage: supportImage,
      supportAudio: supportAudio,
    );
    return FlutterEdgeAiPlugin.instance.openModel(
      spec,
      ActiveModelParams(
        maxTokens: merged.maxTokens,
        preferredBackend: merged.preferredBackend,
        preferredVisionBackend: preferredVisionBackend,
        preferredAudioBackend: preferredAudioBackend,
        supportImage: merged.supportImage,
        supportAudio: merged.supportAudio,
        maxNumImages: maxNumImages,
        multimodalOrder:
            multimodalOrder ?? MultimodalOrder.forModelType(spec.modelType),
        enableSpeculativeDecoding: enableSpeculativeDecoding,
        activationDataType: activationDataType,
        maxConcurrentSessions: maxConcurrentSessions,
      ),
    );
  }

  /// The model-level values [getActiveModel] and [openModel] build with.
  static ({
    int maxTokens,
    PreferredBackend? preferredBackend,
    bool supportImage,
    bool supportAudio,
  })
  _mergeModelDefaults(
    String caller, {
    required ModelRuntimeDefaults? defaults,
    required int? maxTokens,
    required PreferredBackend? preferredBackend,
    required bool? supportImage,
    required bool? supportAudio,
  }) {
    // Merge precedence: explicit argument > manifest [defaults] > SDK default.
    // maxTokens keeps its historical 1024 fallback, so an omitted arg with no
    // defaults behaves exactly as before. The .litertlm engine still clamps
    // this value downstream (litertlm_dart's contextTokensFor) — a manifest cannot
    // set a context window the engine rejects (guards #318).
    final merged = (
      maxTokens: mergeRuntimeDefault(maxTokens, defaults?.maxTokens, 1024),
      preferredBackend: preferredBackend ?? defaults?.preferredBackend,
      supportImage: mergeRuntimeDefault(
        supportImage,
        defaults?.supportImage,
        false,
      ),
      supportAudio: mergeRuntimeDefault(
        supportAudio,
        defaults?.supportAudio,
        false,
      ),
    );

    // [defaults] also carries two SESSION-level fields (thinkingDeclared,
    // minOutputTokens) that this model-level call cannot apply. Warn (debug
    // builds) so a caller who passes `defaults:` here and forgets to forward
    // them to createSession finds out, instead of a reasoning model silently
    // truncating mid-<think>.
    if (defaults != null &&
        (defaults.thinkingDeclared != null ||
            defaults.minOutputTokens != null)) {
      edgeAiLog(
        '[flutter_edge_ai] $caller: manifest defaults carry session-level '
        'fields (thinkingDeclared/minOutputTokens) that $caller does not apply '
        '— forward them to createSession(enableThinking:, maxOutputTokens:).',
      );
    }
    return merged;
  }

  /// The Hugging Face resolvers contributed by [engines] that implement
  /// [HuggingFaceResolverSource] (e.g. `LiteRtLmEngine` → `LitertlmManifestResolver`).
  /// [initialize] registers these AFTER the explicit `huggingFaceResolvers:`
  /// list, so an app's explicit resolver wins the equal-priority tie. An engine
  /// that does not implement [HuggingFaceResolverSource] contributes nothing.
  /// Throws [StateError] for an engine whose resolver's
  /// [HuggingFaceResolver.type] is not [ModelManagementType.inference].
  /// Extracted so the derivation is unit-testable without a full [initialize].
  @visibleForTesting
  static List<HuggingFaceResolver> engineHuggingFaceResolvers(
    List<InferenceEngineProvider> engines,
  ) => _providerHuggingFaceResolvers(
    engines,
    ModelManagementType.inference,
    'inferenceEngines',
  );

  /// The resolvers [providers] (passed to [initialize] as [listName]) carry
  /// through [HuggingFaceResolverSource], each checked to serve [type], the
  /// role of that list.
  static List<HuggingFaceResolver> _providerHuggingFaceResolvers(
    List<Object> providers,
    ModelManagementType type,
    String listName,
  ) {
    final resolvers = <HuggingFaceResolver>[];
    for (final p in providers) {
      // Bind via pattern: HuggingFaceResolverSource is not a subtype of the
      // provider types, so a plain `is` check would not promote `p`.
      if (p case final HuggingFaceResolverSource source) {
        final resolver = source.huggingFaceResolver;
        if (resolver.type != type) {
          throw StateError(
            '${p.runtimeType} was passed in $listName, but the Hugging Face '
            'resolver it carries ("${resolver.name}") serves '
            '${resolver.type.name} models, not ${type.name} ones. A provider '
            'carries a resolver of its own role; pass a resolver for another '
            'role in FlutterEdgeAi.initialize(huggingFaceResolvers: [...]).',
          );
        }
        resolvers.add(resolver);
      }
    }
    return resolvers;
  }

  /// Three-tier runtime-default merge used by [getActiveModel], [openModel] and
  /// [getActiveEmbedder]: an explicit
  /// argument wins over a manifest [ModelRuntimeDefaults] value, which wins over
  /// the SDK default. Extracted so the precedence rule is stated — and tested —
  /// in one place.
  @visibleForTesting
  static T mergeRuntimeDefault<T>(T? explicit, T? manifest, T sdkDefault) =>
      explicit ?? manifest ?? sdkDefault;

  /// Resolves a Hugging Face repo id into a [ResolvedHfModel] by reading that
  /// repo's deployment metadata (e.g. `litertlm_manifest.json`), using a
  /// resolver registered via `initialize` — either passed in
  /// `huggingFaceResolvers:` or auto-derived from a registered engine that ships
  /// one (LiteRtLmEngine, OnnxEngine, BuiltInAiEngine).
  ///
  /// This is the INSPECT-ONLY path (resolve, then install yourself). To resolve
  /// AND install in one call, use `installModel(...).fromHuggingFace(repo)` with
  /// no `file:` — it resolves the manifest internally, installs the
  /// revision-pinned variant, and returns the runtime defaults on
  /// `InferenceInstallation.runtime`.
  ///
  /// [type] is the role to resolve for: only resolvers whose
  /// [HuggingFaceResolver.type] is [type] are asked, so an `.onnx` language
  /// model and an `.onnx` embedder each reach their own resolver. The default
  /// is [ModelManagementType.inference]; `installEmbedder().fromHuggingFace`
  /// resolves with [ModelManagementType.embedding].
  ///
  /// [fileType] then tells the registry which resolver of that role to pick
  /// (the litertlm resolver claims `ModelFileType.litertlm`); it is the only
  /// deterministic selection signal a resolver has before it fetches the
  /// manifest.
  ///
  /// The result carries install identity ([ResolvedHfModel.family] /
  /// [ResolvedHfModel.fileType] for the installer, and [ResolvedHfModel.url]
  /// for the download) plus overridable [ResolvedHfModel.runtime] defaults.
  /// Apply the model-level defaults with `getActiveModel(defaults:)`; forward
  /// the two session-level fields to `createSession` yourself. Install from
  /// [ResolvedHfModel.url] (not `fromHuggingFace(repo, file:)`) so a resolver's
  /// pinned revision is honoured — the plugin still auto-applies the HF token
  /// to `huggingface.co` hosts:
  ///
  /// ```dart
  /// final r = await FlutterEdgeAi.resolveHuggingFace(
  ///     repo, fileType: ModelFileType.litertlm);
  /// await FlutterEdgeAi.installModel(
  ///       modelType: r.family as ModelType? ?? ModelType.general,
  ///       fileType: r.fileType,
  ///     )
  ///     .fromNetwork(r.url)
  ///     .install();
  /// final model = await FlutterEdgeAi.getActiveModel(defaults: r.runtime);
  /// // minOutputTokens is a FLOOR, not a cap — leave maxOutputTokens unset (or
  /// // keep it >= r.runtime.minOutputTokens); passing the floor AS the cap
  /// // would truncate a reasoning model mid-thought.
  /// final session = await model.openSession(
  ///   enableThinking: r.runtime.thinkingDeclared ?? false,
  /// );
  /// ```
  ///
  /// [token] defaults to the token passed to [initialize]. Throws [StateError]
  /// if no registered resolver of role [type] handles [repo] — add the engine
  /// or backend package that provides one (e.g. flutter_edge_ai_litertlm for
  /// `.litertlm` manifests); the message names any resolver of another role
  /// that claims [repo] and [fileType]. Also throws [StateError] when the
  /// resolver's result names a [ResolvedHfModel.tokenizerFile] that is not
  /// among its [ResolvedHfModel.files], or that is its
  /// [ResolvedHfModel.file].
  static Future<ResolvedHfModel> resolveHuggingFace(
    String repo, {
    ModelManagementType type = ModelManagementType.inference,
    ModelFileType? fileType,
    String? token,
    PreferredBackend? preferredBackend,
  }) async {
    final resolver = HuggingFaceResolverRegistry.instance.findFor(
      repo,
      type: type,
      fileType: fileType,
    );
    if (resolver == null) {
      // A resolver of another role that claims this repo is the likeliest
      // mistake (a resolver declaring the wrong `type`): name it.
      final otherRoles = [
        for (final r in HuggingFaceResolverRegistry.instance.registered)
          if (r.type != type && r.canResolve(repo, fileType: fileType))
            '"${r.name}" claims ${fileType?.name ?? 'this repo'} but serves '
                '${r.type.name}; check its `type`',
      ];
      throw StateError(
        'No ${type.name} Hugging Face resolver registered for "$repo" '
        '(fileType: $fileType). '
        '${otherRoles.isEmpty ? '' : '${otherRoles.join('. ')}. '}'
        'Register the engine or backend that provides '
        'one — its resolver auto-registers via HuggingFaceResolverSource (e.g. '
        'LiteRtLmEngine ships the litertlm manifest resolver) — or pass one '
        'explicitly to FlutterEdgeAi.initialize(huggingFaceResolvers: [...]).',
      );
    }
    final resolved = await resolver.resolve(
      repo,
      token: token ?? ServiceRegistry.instance.huggingFaceToken,
      platform: _currentPlatformKey(),
      preferredBackend: preferredBackend,
    );
    if (resolved.tokenizerFile case final tokenizer?
        when tokenizer == resolved.file ||
            tokenizer == resolved.file.split('/').last) {
      throw StateError(
        'The Hugging Face resolver "${resolver.name}" resolved "$repo" with '
        'tokenizerFile "$tokenizer", which is its model file "${resolved.file}" '
        'itself; a tokenizer file is a separate file, and a model that '
        'carries its own tokenizer has tokenizerFile null.',
      );
    }
    if (resolved.tokenizerFile case final tokenizer?
        when !(resolved.files?.any((f) => f.name == tokenizer) ?? false)) {
      throw StateError(
        'The Hugging Face resolver "${resolver.name}" resolved "$repo" with '
        'tokenizerFile "$tokenizer", which is not among its files '
        '(${resolved.files?.map((f) => f.name).join(', ') ?? 'none'}).',
      );
    }
    return resolved;
  }

  /// Lowercase platform key passed to [HuggingFaceResolver.resolve] so a
  /// resolver can honour per-platform recommendations. Returns `'unknown'` for
  /// any host not in the resolver contract's documented set (e.g. a future
  /// `TargetPlatform`); resolvers treat that as "no per-platform hint".
  static String _currentPlatformKey() {
    if (kIsWeb) return 'web';
    switch (defaultTargetPlatform) {
      case TargetPlatform.android:
        return 'android';
      case TargetPlatform.iOS:
        return 'ios';
      case TargetPlatform.macOS:
        return 'macos';
      case TargetPlatform.windows:
        return 'windows';
      case TargetPlatform.linux:
        return 'linux';
      default:
        edgeAiLog(
          '[flutter_edge_ai] resolveHuggingFace: no platform key for '
          '$defaultTargetPlatform — passing "unknown" to the resolver, which '
          'will fall back to its default (no per-platform recommendation).',
        );
        return 'unknown';
    }
  }

  /// Check if there's an active inference model
  ///
  /// Returns true if an inference model has been installed and set as active.
  ///
  /// Example:
  /// ```dart
  /// if (FlutterEdgeAi.hasActiveModel()) {
  ///   final model = await FlutterEdgeAi.getActiveModel();
  ///   // Use model...
  /// } else {
  ///   // Install model first
  /// }
  /// ```
  static bool hasActiveModel() {
    final manager = FlutterEdgeAiPlugin.instance.modelManager;
    return manager.activeInferenceModel is InferenceModelSpec;
  }

  /// Get the active embedding model as a ready-to-use EmbeddingModel
  ///
  /// The model (and, unless it is a self-contained `.litertlm` bundle, its
  /// tokenizer) comes from the active EmbeddingModelSpec. Every engine loads
  /// eagerly, so [EmbeddingModel.dimension], [EmbeddingModel.modalities] and
  /// [EmbeddingModel.maxInputTokens] are known when this returns.
  ///
  /// Runtime parameters:
  /// - [supportImage] / [supportAudio]: declare the media you will embed.
  ///   Text is implied whenever the model has a text tower. Media sent to a
  ///   model that did not declare them fail with
  ///   `EmbeddingModalityNotLoadedException`. The embedder already loaded is
  ///   reused when it covers the request; otherwise it is rebuilt with the
  ///   UNION of what it had and what is asked, so declarations only widen.
  /// - [preferredBackend]: explicit accelerator preference. Providers declare
  ///   what they honour for the installed spec. Automatic (null) reuses a
  ///   current non-NPU embedder for that model and media. A repeated explicit
  ///   CPU/GPU request reuses the model it loaded, including a fallback; it
  ///   does not retry the accelerator until a rebuild is needed or the model
  ///   is closed. An explicit switch otherwise replaces it. NPU requests keep
  ///   a separate cache identity and automatic requests never borrow an NPU
  ///   entry, since NPU vectors need not match CPU/GPU vectors. Existing
  ///   CPU-only providers ignore GPU with a once-only diagnostic; legacy web
  ///   runtimes choose their own placement. GPU-capable providers report the
  ///   loaded backend and print one release-visible warning when a new
  ///   explicit load falls back, including an NPU request; reuse is quiet.
  ///   Read [EmbeddingModel.activeBackend] for the actual placement; null is
  ///   unknown, not CPU. Provider constructors own any strict fallback policy.
  /// - [defaults]: overridable runtime defaults, e.g. a catalog variant's
  ///   `EmbedderVariant.runtimeDefaults` or `EmbeddingInstallation.runtime`.
  ///   Its `preferredBackend`, `supportImage` and `supportAudio` apply where
  ///   the matching argument above is not given (explicit argument > default
  ///   > SDK default: no backend preference, no images, no audio); its other
  ///   fields are not read here. Only this call reads them: RAG's
  ///   `FlutterEdgeAiActiveEmbedder` and genkit's runtime load the active
  ///   embedder without `defaults`, so pass the same `preferredBackend`
  ///   (and media flags) to them yourself.
  ///
  /// Fails (as a failed future) with:
  /// - [StateError] if no active embedding model is set, no registered
  ///   embedding backend can run it, or a backend's `canHandle` throws (the
  ///   error names that backend)
  /// - `EmbeddingLoadException` if the model fails to load, or the engine
  ///   cannot serve a declared medium, or the model was installed without a
  ///   tokenizer file and the backend selected now needs one or fails to say
  /// - `EmbedderCloseTimeoutException` if the previous embedder is still
  ///   closing after 60 s; its close keeps running, and a later call succeeds
  ///   once it ends.
  ///
  /// Example:
  /// ```dart
  /// // Install embedding model first
  /// await FlutterEdgeAi.installEmbedder()
  ///   .modelFromNetwork('https://example.com/model.tflite')
  ///   .tokenizerFromNetwork('https://example.com/tokenizer.model')
  ///   .install();
  ///
  /// final embedder = await FlutterEdgeAi.getActiveEmbedder();
  /// final vector = await embedder.embed(
  ///   EmbeddingInput.text('How do I reset the device?'),
  ///   taskType: TaskType.retrievalQuery,
  /// );
  ///
  /// // Where the backend matters, ask — do not assume the argument took.
  /// // Native answers PreferredBackend.cpu (npu for an NPU bundle; gpu for
  /// // EmbeddingGemma 2 asked for with gpu on Linux x64 — Linux x64 only;
  /// // Windows x64 is refused on native-v0.18.0-h (LiteRT-LM accelerator
  /// // crash), tracked in #744); on web EmbeddingGemma 2 answers gpu and
  /// // other embedders null.
  /// debugPrint('embedding on ${embedder.activeBackend}');
  /// ```
  ///
  /// Natively, a model installed from a catalog loads only on that catalog's
  /// provider: [StateError] when it is not registered, when it declines the
  /// model, or when the installation's manifest cannot be read.
  static Future<EmbeddingModel> getActiveEmbedder({
    ModelRuntimeDefaults? defaults,
    PreferredBackend? preferredBackend,
    bool? supportImage,
    bool? supportAudio,
  }) async {
    final manager = FlutterEdgeAiPlugin.instance.modelManager;
    final activeSpec = manager.activeEmbeddingModel;

    if (activeSpec == null) throw noActiveEmbedderError();

    if (activeSpec is! EmbeddingModelSpec) {
      throw StateError(
        'Active model is not an EmbeddingModelSpec. '
        'Expected EmbeddingModelSpec, got ${activeSpec.runtimeType}',
      );
    }

    // Create EmbeddingModel using active spec (paths resolved automatically)
    return await FlutterEdgeAiPlugin.instance.createEmbeddingModel(
      preferredBackend: preferredBackend ?? defaults?.preferredBackend,
      supportImage: mergeRuntimeDefault(
        supportImage,
        defaults?.supportImage,
        false,
      ),
      supportAudio: mergeRuntimeDefault(
        supportAudio,
        defaults?.supportAudio,
        false,
      ),
    );
  }

  /// Check if there's an active embedding model
  ///
  /// Returns true if an embedding model has been installed and set as active.
  ///
  /// Example:
  /// ```dart
  /// if (FlutterEdgeAi.hasActiveEmbedder()) {
  ///   final model = await FlutterEdgeAi.getActiveEmbedder();
  ///   // Use model...
  /// } else {
  ///   // Install model first
  /// }
  /// ```
  static bool hasActiveEmbedder() {
    final manager = FlutterEdgeAiPlugin.instance.modelManager;
    return manager.activeEmbeddingModel is EmbeddingModelSpec;
  }

  /// Get the active STT model as a ready-to-use [SpeechRecognizer]
  ///
  /// Returns a [SpeechRecognizer] configured with runtime parameters. The
  /// model and tokenizer paths come from the active [SttModelSpec].
  ///
  /// Runtime parameters:
  /// - [preferredBackend]: CPU or GPU preference (optional)
  /// - [language]: the OUTPUT language for transcripts (Whisper only) — a bare
  ///   lowercase code such as `'en'` or `'de'`. Sets
  ///   [SpeechRecognizer.language], and retargets the recognizer if one already
  ///   exists, so it takes effect on every call and not just the first.
  ///   Override a single transcription with
  ///   [SpeechRecognizer.transcribe]'s own `language` instead.
  /// - [defaults]: overridable runtime defaults, e.g. a catalog variant's
  ///   `SttVariant.runtimeDefaults`. Its `preferredBackend` and `language`
  ///   apply where the matching argument above is not given (explicit
  ///   argument > default > SDK default); its other fields are not read here.
  ///
  /// Throws:
  /// - [NoActiveModelError] (a [StateError]) if no active STT model is set
  /// - [ArgumentError] for a malformed [language], or for any [language] on a
  ///   model whose decoder prompt has no language token (moonshine, parakeet)
  ///
  /// Example:
  /// ```dart
  /// // Install STT model first
  /// await FlutterEdgeAi.installStt()
  ///   .modelFromNetwork('https://example.com/model.tflite')
  ///   .tokenizerFromNetwork('https://example.com/tokenizer.json')
  ///   .ofType(SttModelType.moonshine)
  ///   .install();
  ///
  /// // Create with default backend
  /// final recognizer = await FlutterEdgeAi.getActiveStt();
  ///
  /// // Whisper: transcribe German, then French, on the SAME recognizer —
  /// // nothing is reloaded between the two.
  /// final de = await FlutterEdgeAi.getActiveStt(language: 'de');
  /// final german = await de.transcribe(germanPcm);
  /// final french = await de.transcribe(frenchPcm, language: 'fr');
  /// ```
  ///
  /// Natively, a model installed from a catalog loads only on that catalog's
  /// provider: [StateError] when it is not registered, when it declines the
  /// model, or when the installation's manifest cannot be read.
  static Future<SpeechRecognizer> getActiveStt({
    ModelRuntimeDefaults? defaults,
    PreferredBackend? preferredBackend,
    String? language,
  }) async {
    final manager = FlutterEdgeAiPlugin.instance.modelManager;
    final activeSpec = manager.activeSttModel;

    if (activeSpec == null) {
      throw NoActiveModelError(
        'No active STT model set. Use FlutterEdgeAi.installStt() first.',
      );
    }

    if (activeSpec is! SttModelSpec) {
      throw StateError(
        'Active model is not an SttModelSpec. '
        'Expected SttModelSpec, got ${activeSpec.runtimeType}',
      );
    }

    // Create SpeechRecognizer using active spec (paths resolved automatically)
    return await FlutterEdgeAiPlugin.instance.createSttModel(
      preferredBackend: preferredBackend ?? defaults?.preferredBackend,
      language: language ?? defaults?.language,
    );
  }

  /// Check if there's an active STT model
  ///
  /// Returns true if an STT model has been installed and set as active.
  static bool hasActiveStt() {
    final manager = FlutterEdgeAiPlugin.instance.modelManager;
    return manager.activeSttModel is SttModelSpec;
  }

  /// Get the active TTS model as a ready-to-use [SpeechSynthesizer]
  ///
  /// Returns a [SpeechSynthesizer] configured with runtime parameters. The
  /// bundle paths come from the active [TtsModelSpec].
  ///
  /// Runtime parameters:
  /// - [preferredBackend]: CPU or GPU preference (optional). With
  ///   `flutter_edge_ai_speech`, a GPU load still runs Matcha's and
  ///   Inflect's neural G2P (the fallback for words missing from their
  ///   dictionary) on the CPU: the Metal and Adreno 740 GPU delegates
  ///   refuse its graph. Inflect runs on the GPU only from its fixed-length
  ///   graphs: an install without them is refused on the GPU.
  /// - [language]: TTS-only (Qwen3; ignored by Matcha, whose locale comes
  ///   from its bundle instead) — one of `flutter_edge_ai_speech`'s
  ///   `qwen3SupportedLanguages`, or `'auto'`; defaults to `'english'` when
  ///   null. An unsupported value throws `ArgumentError` before the model
  ///   loads. A previously-created synthesizer for the same active model is
  ///   reused across calls (create-time singleton) — to pick up a new
  ///   [language], [close][SpeechSynthesizer.close] it first.
  /// - [defaults]: overridable runtime defaults, e.g. a catalog variant's
  ///   `TtsVariant.runtimeDefaults`. Its `preferredBackend` and `language`
  ///   apply where the matching argument above is not given (explicit
  ///   argument > default > SDK default); its other fields are not read here.
  ///
  /// Throws:
  /// - [NoActiveModelError] (a [StateError]) if no active TTS model is set
  ///
  /// Example:
  /// ```dart
  /// // Install TTS model first
  /// await FlutterEdgeAi.installTts()
  ///   .fromNetwork('https://example.com/matcha/')
  ///   .ofType(TtsModelType.matcha)
  ///   .install();
  ///
  /// // Create with default backend
  /// final synthesizer = await FlutterEdgeAi.getActiveTts();
  /// ```
  ///
  /// Natively, a model installed from a catalog loads only on that catalog's
  /// provider: [StateError] when it is not registered, when it declines the
  /// model, or when the installation's manifest cannot be read.
  static Future<SpeechSynthesizer> getActiveTts({
    ModelRuntimeDefaults? defaults,
    PreferredBackend? preferredBackend,
    String? language,
  }) async {
    final manager = FlutterEdgeAiPlugin.instance.modelManager;
    final activeSpec = manager.activeTtsModel;

    if (activeSpec == null) {
      throw NoActiveModelError(
        'No active TTS model set. Use FlutterEdgeAi.installTts() first.',
      );
    }

    if (activeSpec is! TtsModelSpec) {
      throw StateError(
        'Active model is not a TtsModelSpec. '
        'Expected TtsModelSpec, got ${activeSpec.runtimeType}',
      );
    }

    // Create SpeechSynthesizer using active spec (paths resolved automatically)
    return await FlutterEdgeAiPlugin.instance.createTtsModel(
      preferredBackend: preferredBackend ?? defaults?.preferredBackend,
      language: language ?? defaults?.language,
    );
  }

  /// Check if there's an active TTS model
  ///
  /// Returns true if a TTS model has been installed and set as active.
  static bool hasActiveTts() {
    final manager = FlutterEdgeAiPlugin.instance.modelManager;
    return manager.activeTtsModel is TtsModelSpec;
  }

  /// The active inference model's identity (its [InferenceModelSpec]), or null
  /// if none is set. Cheap synchronous read — does NOT load the engine (use
  /// [getActiveModel] for that). `hasActiveModel() == (activeModelSpec != null)`.
  static InferenceModelSpec? get activeModelSpec {
    final spec = FlutterEdgeAiPlugin.instance.modelManager.activeInferenceModel;
    if (spec == null || spec is InferenceModelSpec) {
      return spec as InferenceModelSpec?;
    }
    edgeAiLog(
      'activeModelSpec: active inference slot holds a ${spec.runtimeType}, '
      'not an InferenceModelSpec — returning null (invariant violation).',
    );
    return null;
  }

  /// The active embedding model's identity ([EmbeddingModelSpec]), or null.
  static EmbeddingModelSpec? get activeEmbedderSpec {
    final spec = FlutterEdgeAiPlugin.instance.modelManager.activeEmbeddingModel;
    if (spec == null || spec is EmbeddingModelSpec) {
      return spec as EmbeddingModelSpec?;
    }
    edgeAiLog(
      'activeEmbedderSpec: active embedding slot holds a ${spec.runtimeType}, '
      'not an EmbeddingModelSpec — returning null (invariant violation).',
    );
    return null;
  }

  /// The active STT model's identity ([SttModelSpec]), or null.
  static SttModelSpec? get activeSttSpec {
    final spec = FlutterEdgeAiPlugin.instance.modelManager.activeSttModel;
    if (spec == null || spec is SttModelSpec) {
      return spec as SttModelSpec?;
    }
    edgeAiLog(
      'activeSttSpec: active STT slot holds a ${spec.runtimeType}, '
      'not an SttModelSpec — returning null (invariant violation).',
    );
    return null;
  }

  /// The active TTS model's identity ([TtsModelSpec]), or null.
  static TtsModelSpec? get activeTtsSpec {
    final spec = FlutterEdgeAiPlugin.instance.modelManager.activeTtsModel;
    if (spec == null || spec is TtsModelSpec) {
      return spec as TtsModelSpec?;
    }
    edgeAiLog(
      'activeTtsSpec: active TTS slot holds a ${spec.runtimeType}, '
      'not an TtsModelSpec — returning null (invariant violation).',
    );
    return null;
  }

  /// Absolute on-device path an installed model file is read from, keyed by
  /// the [fileName] it is installed under (e.g. `gemma-4-E2B-it.litertlm`),
  /// as the file's install record says — where the engines open it:
  ///
  /// - installed with `fromFile`: the app's own file, where it is now (on iOS
  ///   in the app's current container, which an update or a restore from a
  ///   backup can move);
  /// - installed with `fromBundled`: in the app bundle on iOS, core's copy of
  ///   it on Android;
  /// - any other source: core's copy, in core's model directory.
  ///
  /// A name with no install record gives what an older release registered
  /// for it, else its place in core's model directory. The path is computed,
  /// not stat-ed — it is returned even if nothing is there — except that a
  /// bundled resource the iOS app bundle does not hold throws, as loading it
  /// does.
  ///
  /// On web this returns [fileName] itself, not a path or a URL: a model there
  /// lives in the browser's storage, and the engines look it up by that name.
  static Future<String> getModelPath(String fileName) async {
    final registry = ServiceRegistry.instance;
    if (!kIsWeb) {
      // The file's own record, not the registry of the app's files: that one
      // keeps the path an install was given, so on iOS it can name a
      // container that has since moved, and older releases left names in it
      // that a download has taken over since.
      final record = await registry.modelRepository.loadModel(fileName);
      if (record != null) return recordedFileLocation(record);
    }
    // No record — an install from before every file had one, or none.
    final external = await registry.protectedFilesRegistry.getExternalPath(
      fileName,
    );
    if (external != null) return external;
    return registry.fileSystemService.getReadTargetPath(fileName);
  }

  /// Clears the active inference identity (in-memory spec + persisted prefs).
  static Future<void> clearActiveInferenceIdentity() =>
      FlutterEdgeAiPlugin.instance.modelManager.clearActiveInferenceIdentity();

  /// Clears the active embedding identity (in-memory spec + persisted prefs).
  static Future<void> clearActiveEmbeddingIdentity() =>
      FlutterEdgeAiPlugin.instance.modelManager.clearActiveEmbeddingIdentity();

  /// Clears the active STT identity (in-memory spec + persisted prefs).
  static Future<void> clearActiveSttIdentity() =>
      FlutterEdgeAiPlugin.instance.modelManager.clearActiveSttIdentity();

  /// Clears the active TTS identity (in-memory spec + persisted prefs).
  static Future<void> clearActiveTtsIdentity() =>
      FlutterEdgeAiPlugin.instance.modelManager.clearActiveTtsIdentity();

  // === Decision models (design 12.1, 14.3) ===

  /// Start building a decision model installation (a file a
  /// `DecisionModelProvider` registered with
  /// `initialize(decisionModels: …)` turns into a [DecisionModel]).
  @experimental
  static DecisionInstallationBuilder installDecisionModel() =>
      DecisionInstallationBuilder();

  /// Makes the decision installation [installationId] the active decision
  /// model, as its install made it; the errors of [activateModel].
  @experimental
  static Future<void> activateDecisionModel(String installationId) async {
    requireDecisionSlot(FlutterEdgeAiPlugin.instance.modelManager);
    return activateInstallation(
      installationId,
      ModelManagementType.decision,
      call: 'activateDecisionModel',
    );
  }

  /// The active decision model's spec, or null.
  @experimental
  static DecisionModelSpec? get activeDecisionModelSpec =>
      switch (activeDecisionModelOf(
        FlutterEdgeAiPlugin.instance.modelManager,
      )) {
        final DecisionModelSpec spec => spec,
        _ => null,
      };

  /// Whether a decision model is installed and active.
  @experimental
  static bool hasActiveDecisionModel() => activeDecisionModelSpec != null;

  /// The active decision model, ready to create deciders
  /// ([DecisionModel.createDecider]). Built by its provider once and cached:
  /// another call with the same [preferredBackend] returns the same model
  /// until it is closed, replaced or uninstalled, which closes it and its
  /// deciders. A call with another [preferredBackend] builds the model again
  /// and closes the cached one with its deciders.
  ///
  /// Throws [NoActiveModelError] (a [StateError]) with no active model;
  /// [StateError] when no registered provider handles it
  /// (`initialize(decisionModels: …)`), when the provider of the
  /// catalog it was installed from is missing, or when a file of it is gone;
  /// and the provider's `DeciderUnsupportedException` when it cannot run
  /// here.
  @experimental
  static Future<DecisionModel> getActiveDecisionModel({
    ModelRuntimeDefaults? defaults,
    PreferredBackend? preferredBackend,
  }) async {
    requireDecisionSlot(FlutterEdgeAiPlugin.instance.modelManager);
    return FlutterEdgeAiPlugin.instance.createDecisionModel(
      preferredBackend: preferredBackend ?? defaults?.preferredBackend,
    );
  }

  /// A decision model of the decision installation [installationId] that
  /// the caller owns and closes, beside the active one (two decision models
  /// at once: a router and an entity tagger). Built on every call, never
  /// cached; it needs a provider whose models can be open side by side
  /// (one that implements `MultiModelEngine`). Each model holds its own
  /// weights: on a phone two may not fit in the app's memory (iOS ends an
  /// app over its limit), so open one only when it fits beside the active
  /// model.
  ///
  /// While it is open its files are leased: uninstalling them, and an
  /// install that would write them again, are refused with [StateError]
  /// naming it until it closes. Replacing the active decision model leaves
  /// it open. On the web the lease is this tab's: another tab does not see
  /// it.
  ///
  /// Throws:
  /// - [ArgumentError] for an id no installation has, or one of another
  ///   role (`listInstallations` lists them);
  /// - [StateError] for an installation that is not installed whole (damaged,
  ///   or a file of it gone: install it again), one that cannot be read,
  ///   when no registered provider handles it (`initialize(decisionModels:
  ///   …)`), or when the provider of the catalog it was installed from is
  ///   missing;
  /// - [ModelStorageException] for an installation a newer release of the
  ///   app wrote;
  /// - [UnsupportedError] when its provider cannot keep several models open,
  ///   or with a third-party `ModelFileManager` (no decision role);
  /// - the provider's `DeciderUnsupportedException` when it cannot run here.
  @experimental
  static Future<DecisionModel> openDecisionModel(
    String installationId, {
    ModelRuntimeDefaults? defaults,
    PreferredBackend? preferredBackend,
  }) async {
    requireDecisionSlot(FlutterEdgeAiPlugin.instance.modelManager);
    return openDecisionModelOf(
      installationId,
      preferredBackend: preferredBackend ?? defaults?.preferredBackend,
    );
  }

  /// Clears the active decision identity (in-memory spec + persisted prefs):
  /// the slot, not the files.
  @experimental
  static Future<void> clearActiveDecisionIdentity() async =>
      clearActiveDecisionIdentityOf(FlutterEdgeAiPlugin.instance.modelManager);

  /// Uninstalls the active decision model, as [uninstallStt] uninstalls the
  /// active speech recognizer: its files and identity, the model
  /// [getActiveDecisionModel] built from them and its deciders closed first.
  /// No-op with none active. With [installationId] that decision
  /// installation is uninstalled instead, as [uninstallStt] does with one.
  @experimental
  static Future<void> uninstallDecisionModel([String? installationId]) async {
    final plugin = FlutterEdgeAiPlugin.instance;
    final manager = plugin.modelManager;
    requireDecisionSlot(manager);
    if (installationId != null) {
      return _uninstallById(
        installationId,
        ModelManagementType.decision,
        call: 'uninstallDecisionModel',
      );
    }
    final spec = activeDecisionModelOf(manager);
    if (spec == null) return;
    final lane = ServiceRegistry.instance.lifecycleLane;
    // A lease refuses before the model closes.
    await _refuseLeasedModel(spec);
    final sources = await _recordedSources(spec);
    Future<void> remove() => _removeIfStillActive(
      spec,
      sources: sources,
      lane: lane,
      active: () => activeDecisionModelOf(manager),
      deleteFiles: () => manager.deleteModel(spec),
      remove: () async {
        await manager.deleteModel(spec);
        await clearActiveDecisionIdentityOf(manager);
      },
    );
    final removal = decisionRemovalOf(plugin);
    if (removal == null) return remove();
    return removal({for (final file in spec.files) file.filename}, remove);
  }

  // === Custom models (design 12.2, 14.4) ===

  /// Start building the custom model [name]: files core downloads, checks
  /// and keeps for the app, which no engine of core reads. [name] keys it: a
  /// portable file name without `__` ([ArgumentError] otherwise).
  @experimental
  static CustomInstallationBuilder installCustomModel({required String name}) =>
      CustomInstallationBuilder(name);

  /// The installed custom model [name]; [StateError] ("Model not found")
  /// when there is none.
  @experimental
  static Future<CustomInstallation> customInstallation(String name) =>
      customInstallationNamed(name);

  /// Uninstalls the custom model [name]: its files and records. A file the
  /// app installed with `fromFile` stays where it is. Throws [StateError]
  /// while a lease holds it ([CustomInstallation.acquire]), and "Model not
  /// found" for a name not installed.
  @experimental
  static Future<void> uninstallCustomModel(String name) =>
      uninstallCustomModelNamed(name);

  // === Image generators (design 12.3, 14.5) ===

  /// Start building an image generator installation (files an
  /// `ImageGeneratorProvider` registered with
  /// `initialize(imageGenerators: …)` turns into an [ImageGenerator]).
  @experimental
  static ImageGenInstallationBuilder installImageGenerator() =>
      ImageGenInstallationBuilder();

  /// Makes the image generation installation [installationId] the active
  /// image generator, as its install made it; the errors of
  /// [activateModel].
  @experimental
  static Future<void> activateImageGenerator(String installationId) async {
    requireImageGenSlot(FlutterEdgeAiPlugin.instance.modelManager);
    return activateInstallation(
      installationId,
      ModelManagementType.imageGen,
      call: 'activateImageGenerator',
    );
  }

  /// The active image generator's spec, or null.
  @experimental
  static ImageGenModelSpec? get activeImageGeneratorSpec =>
      switch (activeImageGenModelOf(
        FlutterEdgeAiPlugin.instance.modelManager,
      )) {
        final ImageGenModelSpec spec => spec,
        _ => null,
      };

  /// Whether an image generator is installed and active.
  @experimental
  static bool hasActiveImageGenerator() => activeImageGeneratorSpec != null;

  /// The active image generator, loaded here, eagerly: there is no
  /// progress and no cancel for the load. Built by its provider once and
  /// cached: another call with the same [preferredBackend] and [defaults]
  /// returns the same generator until it is closed, replaced or
  /// uninstalled, which closes it. A call with another backend or other
  /// [defaults] closes it (its running generation cancelled, the waiting
  /// ones failed) and loads the model again, which for a large checkpoint
  /// takes as long as the first load. [defaults] fill what a request leaves
  /// null, before the engine's own.
  ///
  /// On Android and iOS a generation runs in the app's process: when the OS
  /// suspends a backgrounded app, the generation stops with it.
  ///
  /// Throws [NoActiveModelError] (a [StateError]) with no active model;
  /// [StateError] when no registered provider handles it
  /// (`initialize(imageGenerators: …)`), when the provider of the
  /// catalog it was installed from is missing, or when a file of it is gone.
  @experimental
  static Future<ImageGenerator> getActiveImageGenerator({
    PreferredBackend? preferredBackend,
    ImageGenConfig defaults = const ImageGenConfig(),
  }) async {
    requireImageGenSlot(FlutterEdgeAiPlugin.instance.modelManager);
    defaults.check();
    return FlutterEdgeAiPlugin.instance.createImageGenerator(
      preferredBackend: preferredBackend,
      defaults: defaults,
    );
  }

  /// Clears the active image generation identity (in-memory spec +
  /// persisted prefs): the slot, not the files.
  @experimental
  static Future<void> clearActiveImageGenIdentity() async =>
      clearActiveImageGenIdentityOf(FlutterEdgeAiPlugin.instance.modelManager);

  /// Uninstalls the active image generator, as [uninstallStt] uninstalls
  /// the active speech recognizer: its files and identity, the generator
  /// [getActiveImageGenerator] built from them closed first. No-op with none
  /// active. With [installationId] that image generation installation is
  /// uninstalled instead, as [uninstallStt] does with one.
  @experimental
  static Future<void> uninstallImageGenerator([String? installationId]) async {
    final plugin = FlutterEdgeAiPlugin.instance;
    final manager = plugin.modelManager;
    requireImageGenSlot(manager);
    if (installationId != null) {
      return _uninstallById(
        installationId,
        ModelManagementType.imageGen,
        call: 'uninstallImageGenerator',
      );
    }
    final spec = activeImageGenModelOf(manager);
    if (spec == null) return;
    final lane = ServiceRegistry.instance.lifecycleLane;
    // A lease refuses before the model closes.
    await _refuseLeasedModel(spec);
    final sources = await _recordedSources(spec);
    Future<void> remove() => _removeIfStillActive(
      spec,
      sources: sources,
      lane: lane,
      active: () => activeImageGenModelOf(manager),
      deleteFiles: () => manager.deleteModel(spec),
      remove: () async {
        await manager.deleteModel(spec);
        await clearActiveImageGenIdentityOf(manager);
      },
    );
    final removal = imageGenRemovalOf(plugin);
    if (removal == null) return remove();
    return removal({for (final file in spec.files) file.filename}, remove);
  }

  /// Uninstall a model
  ///
  /// Removes the model's metadata and core's copy of its file. A file the app
  /// installed with `fromFile` is the app's own and stays where it is. On the
  /// web core's copy is the file's Cache API entry or OPFS file, kept while
  /// another installed file or an active model still uses it.
  ///
  /// When the file is one of the active inference model's (the model or its
  /// LoRA), the active inference identity is cleared too, in memory and
  /// persisted, as [clearActiveInferenceIdentity] does: [getActiveModel] then
  /// throws [NoActiveModelError] instead of loading a file that is gone.
  ///
  /// A file the active embedding, speech-to-text or text-to-speech model
  /// reads is refused with a [StateError] naming the model and the call that
  /// uninstalls it ([uninstallEmbedder], [uninstallStt], [uninstallTts]), and
  /// no file or record is deleted. Checked before the model below is closed
  /// and again after: when that model became active while the close ran, the
  /// inference model is already closed.
  ///
  /// An embedder, recognizer or synthesizer that is no longer the active one
  /// (another install replaced it, or its identity was cleared) but that
  /// [getActiveEmbedder], [getActiveStt] or [getActiveTts] built from the
  /// file and still holds is closed before the file goes, with the app's
  /// handle, as [uninstallEmbedder], [uninstallStt] and [uninstallTts] close
  /// theirs. Core's copy that another record names too (Android's one copy
  /// of a bundled resource) counts as that record's file: refused when an
  /// active model reads it, its cached model closed otherwise. When only
  /// the record goes (the app's own file), an embedder reading the file
  /// under another installed record stays open.
  ///
  /// An install that activates a model while the uninstall runs is ordered
  /// with it within this app process (core's model managers; a third-party
  /// `ModelFileManager` activates as before); another running instance of
  /// the app is not ordered with it. An activation done before the
  /// uninstall's last check counts as above: another role's model reading
  /// the file refuses the uninstall, the inference model reading it has its
  /// identity cleared. One that would complete while the file is being
  /// deleted waits for the uninstall to end, then fails with a [StateError]
  /// when one of its files has no install record any more, or is not where
  /// that record says. An install of the same file from
  /// another source that writes it while the uninstall deletes it is not
  /// ordered with it: its record can be left without the file.
  ///
  /// The model [getActiveModel] built from the file is closed first, with its
  /// sessions and chats: a generation running on it stops early, with or
  /// without an error depending on the engine, and a later call on it throws.
  /// A [getActiveModel] call whose build of that model is still running gets
  /// it, closed right after; one made once the uninstall has started closing
  /// waits for the uninstall to end. A model built from other files stays
  /// open, and so do the models [openModel] opened: they are the caller's to
  /// close. When that close is still running after 60 seconds, the uninstall
  /// throws `TimeoutException` before anything is deleted, and can be retried.
  ///
  /// A directory model (ORT-GenAI, installed with `fromHuggingFace`) is
  /// uninstalled by its name, the `spec.name` its install returned: every
  /// file of it and its directory go.
  ///
  /// Natively, a built-in OS model (`ModelFileType.builtIn`) this release
  /// installed is uninstalled by its source's file name (the name given to
  /// `fromBundled`), when no file has that name: when it is the active
  /// model, the model is closed and is no longer active. It has no file, so
  /// nothing else goes. One an earlier release made active is no
  /// installation ("Model not found"): activate another model instead.
  ///
  /// It removes the model that answers for [modelId]; another model kept
  /// under that name (a model an earlier version of the app installed
  /// there) answers next, and a second call removes it.
  ///
  /// A file a newer version of the app installed — as a kind of model this
  /// version does not know — is not uninstalled: a [ModelStorageException]
  /// says so, and nothing is deleted.
  ///
  /// [modelId] may also be an inference installation's id
  /// ([listInstallations], `InferenceInstallation.installationId`): its
  /// installation goes whole, or, for a legacy entry, its file. Another
  /// kind's id throws [ArgumentError]: [uninstallEmbedder], [uninstallStt],
  /// [uninstallTts] and [uninstallDecisionModel] take those.
  ///
  /// A model of another role that is no longer active but still open from
  /// the file (an embedder, recognizer, synthesizer or decision model) is
  /// closed before the file goes.
  ///
  /// A file a lease holds (a model [openModel] opened, a custom model's
  /// `ModelLease`) is not uninstalled: [StateError] naming the holders,
  /// before anything closes or is cleared. Release it, or close the model,
  /// first.
  ///
  /// Parameters:
  /// - [modelId]: Model filename to uninstall, a directory model's name, a
  ///   built-in OS model's name, or an inference installation's id
  static Future<void> uninstallModel(String modelId) =>
      _uninstallModel(modelId);

  /// [uninstallModel]; [found] is the source of the record an uninstall by
  /// a legacy entry's id found: a record of [modelId] installed again from
  /// another source since is another model, which it leaves.
  static Future<void> _uninstallModel(
    String modelId, {
    ModelSource? found,
  }) async {
    final registry = ServiceRegistry.instance;
    final repository = registry.modelRepository;
    final fileSystem = registry.fileSystemService;
    final manager = FlutterEdgeAiPlugin.instance.modelManager;
    final lane = registry.lifecycleLane;
    // The active model is restored at start; it is known once that is done.
    await manager.ensureInitialized();

    // A newer version of the app installed it, or reads it as its own file
    // (its file or bundled source, or a source this release does not know):
    // this version leaves it.
    final owned = await foreignRecordOwnedStoragePaths();
    if (await repository.isUnknownRecord(modelId) ||
        owned.any((name) => path.equals(name, modelId))) {
      throw ModelStorageException(
        foreignRecordMessage(modelId),
        null,
        'uninstall',
      );
    }

    // An inference installation's id (design 9.3 (c), Q12): its
    // installation goes whole; a legacy entry's (no manifest) is its file.
    if (isInstallationId(modelId) && !await repository.isInstalled(modelId)) {
      final found = await installationOfRole(
        modelId,
        ModelManagementType.inference,
        call: 'uninstallModel',
      );
      final manifest = found.manifest;
      if (manifest == null) {
        return _uninstallModel(found.record!.id, found: found.record!.source);
      }
      if (filelessCarrierOf(manifest) case final carrier?) {
        return _uninstallFileless(carrier, lane);
      }
      return _uninstallInstallation(manifest, ModelManagementType.inference);
    }

    // Get model info
    final modelInfo = await repository.loadModel(modelId);
    if (found != null &&
        modelInfo != null &&
        !sameModelSource(modelInfo.source, found)) {
      throw StateError(
        '$modelId was installed again from another source since its '
        'installation was found, so nothing was uninstalled. Its id is '
        'another one now (listInstallations lists it).',
      );
    }
    if (modelInfo == null) {
      // A directory (ORT-GenAI) model has no record of its own: each of its
      // files is recorded as `<modelId>/<file>`. Removing it deletes the whole
      // directory, so a file in it that is not one of its members and that a
      // newer version of the app owns or mentions stops the uninstall. A
      // mention of a member (the model a decision was fitted on) does not:
      // the member is this model's to remove; a file a newer version owns
      // (its id, or its file source's path) stops it even when it is a
      // member. With no directory model of this release nothing would be
      // deleted: only an owned file there makes the answer its, not "not
      // found".
      final directory = await _installedDirectoryModel(modelId);
      final members = {
        for (final file in directory?.files ?? const <ModelFile>[])
          path.normalize(file.filename),
      };
      // Owned: the directory itself, or a path in it.
      final inside = owned.where(
        (name) => path.equals(modelId, name) || path.isWithin(modelId, name),
      );
      final mentionedInside = directory == null
          ? const <String>[]
          : (await foreignRecordStoragePaths()).where(
              (name) => path.isWithin(modelId, name) && !members.contains(name),
            );
      final foreignInside =
          [...inside, ...mentionedInside].firstOrNull ??
          (directory == null
              ? null
              : await _foreignFileInDirectory(modelId, members));
      if (foreignInside != null) {
        throw ModelStorageException(
          foreignRecordMessage(foreignInside),
          null,
          'uninstall',
        );
      }
      if (directory == null) {
        // A built-in OS model's installation, by its carrier (design 9.3
        // (d)): it has no file, so neither a record nor a directory names it.
        // Natively; the lane step decides "not found" ([_uninstallFileless]).
        if (registry.v2Storage != null) {
          return _uninstallFileless(modelId, lane);
        }
        throw Exception('Model not found: $modelId');
      }
      // Another role's file can be named `<modelId>/<file>` too: a URL's last
      // segment is decoded, so `%2F` gives it a slash.
      refuseRemovingActive([
        for (final f in directory.files) f.filename,
      ], activeModelsOf(manager));
      return _uninstallDirectoryModel(directory, lane);
    }
    // What the uninstall deletes: core's copy, not a file named after the
    // record. None for the app's file and a resource the iOS bundle reads in
    // place; Android copies a bundled resource under its resource name,
    // which a namespaced LoRA or tokenizer record id is not.
    final copy = switch (modelInfo.source) {
      FileSource() => null,
      // An install storage v2 file: under its root.
      _ when modelInfo.v2Path != null => modelInfo.v2Path,
      BundledSource() => await coreCopyLocation(modelInfo),
      _ => await fileSystem.getReadTargetPath(modelId),
    };
    // The records whose copy that is too (two records of one Android
    // bundled resource, or a resource named as a download): their models
    // read the file this deletes.
    final names = {modelId, ...await _sharingCopy(copy, except: modelId)};

    if (copy != null && !kIsWeb) {
      // A foreign record that owns the copy reads the same file: checked
      // before the cached model is closed for the removal (on web a model is
      // no file in a storage directory). Each owned name is the file it
      // names now — a relative one in storage, an absolute one rebased as a
      // moved iOS container is, and the desktop's pre-0.15.1 Documents path
      // is outside storage — compared by spelling and by identity: a link,
      // or another case on a case-insensitive volume (APFS by default), is
      // the same file.
      final storage = await fileSystem.getModelStorageDirectory();
      final locate = await appFileLocator();
      for (final owner in await repository.listUnknownRecordOwnedFileNames()) {
        final location = path.isAbsolute(owner)
            ? locate(owner)
            : path.join(storage, owner);
        if (path.equals(location, copy) ||
            await compareFiles(location, copy) != FileIdentity.different) {
          throw ModelStorageException(
            foreignReaderMessage(
              modelId,
              path.isWithin(storage, copy)
                  ? path.relative(copy, from: storage)
                  : copy,
            ),
            null,
            'uninstall',
          );
        }
      }
    }

    // Before anything is closed or deleted: another role's active model
    // would be left reading a file that is gone.
    refuseRemovingActive(names, activeModelsOf(manager));
    ModelLeases.refuse(records: names, what: 'Uninstalling $modelId');
    _refuseInferenceSharingCopy(names, modelId, manager);
    // Whether the file goes. On the web its bytes stay while another
    // installed record stores them under the same cache key: then only this
    // record goes, as for the app's own file.
    final sharedByAnother =
        copy != null &&
        await webStoredBytesSharedByAnother(modelId, modelInfo.source);
    final deletesFiles = copy != null && !sharedByAnother;

    Future<void> delete() async {
      // The name installed again from another source while the models
      // closed is another model, which this uninstall leaves.
      final recorded = await repository.loadModel(modelId);
      if (recorded != null &&
          !sameModelSource(recorded.source, modelInfo.source)) {
        throw StateError(
          '$modelId was installed again from another source while the '
          'uninstall closed its model, so nothing was uninstalled. Call '
          'FlutterEdgeAi.uninstallModel again to remove the model installed '
          'now.',
        );
      }
      // Again, after the closes, which can wait up to 60 seconds each: a
      // record sharing the copy may have been installed meanwhile, and a
      // model that reads it made active.
      final sharing = {modelId, ...await _sharingCopy(copy, except: modelId)};
      refuseRemovingActive(sharing, activeModelsOf(manager));
      // A lease taken while the models closed.
      ModelLeases.refuse(records: sharing, what: 'Uninstalling $modelId');
      _refuseInferenceSharingCopy(sharing, modelId, manager);
      final active = manager.activeInferenceModel;
      // A fileless model (a built-in OS model, ONNX on the web) reads none:
      // its spec's file name is a carrier.
      final readsIt =
          active != null &&
          !readsNoFile(active) &&
          active.files.any((f) => f.filename == modelId);
      // Another role's active model reading this file was refused above;
      // on the web one may still read a file of the same cache key (installed
      // from the same URL under another name), and keeps the stored bytes.
      // Fileless models (built-in OS models, ONNX web text generation)
      // read no stored file: their spec's name is a carrier.
      final readers = kIsWeb
          ? activeModelsOf(manager)
                .where(
                  (m) => !(readsIt && identical(m, active)) && !readsNoFile(m),
                )
                .toList()
          : const <ModelSpec>[];

      // On the web the file is the bytes the browser stores for it: deleted
      // first, so a failure leaves the URL the active model opens registered,
      // with the record, and the uninstall retryable.
      if (kIsWeb) {
        await deleteWebStoredBytes(
          modelId,
          modelInfo.source,
          removing: {modelId},
          readers: readers,
        );
      }
      // Delete files first (if not external/protected) so a file-delete
      // failure leaves the metadata intact and the uninstall retryable —
      // mirrors the safe order used by uninstallEmbedder/Stt/Tts (delete then
      // clear). On the web this unregisters the file's URL.
      if (copy != null) await fileSystem.deleteFile(copy);

      // Forget what a fromFile install registered — or what an older release
      // left registered after an uninstall — while the record still exists,
      // so a failure here leaves the uninstall retryable.
      await registry.protectedFilesRegistry.unprotect(modelId);
      await registry.protectedFilesRegistry.unregisterExternalPath(modelId);

      // The active model cannot load without this file. Cleared once the
      // file is gone, and while the record still exists: a failure up to
      // here leaves both the identity and a retryable uninstall.
      if (readsIt) await manager.clearActiveInferenceIdentity();

      // Delete metadata last.
      await repository.deleteModel(modelId);
    }

    Future<void> remove() async {
      // Again here: closing the inference model can take up to 60 seconds,
      // and meanwhile a record sharing the copy may have been installed, and
      // another role's model made active, or built and cached from it.
      final current = {modelId, ...await _sharingCopy(copy, except: modelId)};
      refuseRemovingActive(current, activeModelsOf(manager));
      await _closingRoleModelsOf(
        current,
        delete,
        lane: lane,
        deletesFiles: deletesFiles,
        refresh: () async => {
          modelId,
          ...await _sharingCopy(copy, except: modelId),
        },
      );
    }

    // Closed before the file goes: left open, the model keeps answering from
    // a file that is gone (measured on macOS and Windows).
    final cache = inferenceModelCacheOf(FlutterEdgeAiPlugin.instance);
    if (cache == null) return remove();
    // Every record sharing the copy: a model built from another of them
    // reads the file this deletes.
    return cache.closeForRemovalOfAny(names, remove);
  }

  /// Runs [delete] once the embedder, recognizer, synthesizer and decision
  /// model the shell
  /// still holds open from any of [filenames] are closed, as
  /// [uninstallEmbedder], [uninstallStt], [uninstallTts] and
  /// [uninstallDecisionModel] close theirs: a
  /// model of another role that is no longer the active one (another install
  /// replaced it, or its identity was cleared) but that the cache, and the
  /// app's handle, still read from.
  ///
  /// When nothing is deleted ([deletesFiles] false: the app's own file), an
  /// embedder that also reads the file under another name keeps it, and is
  /// left open.
  ///
  /// [refresh] finds the names again (the records sharing a copy) before
  /// each role's close: a close can wait up to 60 seconds, and a record
  /// sharing the copy may be installed, and a model built from it, meanwhile.
  ///
  /// The last check and [delete] run as one step of [lane], after every
  /// close: no activation completes between them (B125).
  static Future<void> _closingRoleModelsOf(
    Set<String> filenames,
    Future<void> Function() delete, {
    required LifecycleLane lane,
    bool deletesFiles = true,
    Future<Set<String>> Function()? refresh,
  }) async {
    final plugin = FlutterEdgeAiPlugin.instance;
    var current = filenames;
    // Before each role's close, and last right before the delete: another
    // role's model may have become active on the file meanwhile; refused
    // before its model would be closed for nothing.
    Future<void> again() async {
      if (refresh != null) current = await refresh();
      refuseRemovingActive(current, activeModelsOf(plugin.modelManager));
    }

    Future<void> checkedDelete() => lane.run(() async {
      await again();
      await delete();
    });

    Future<void> imageGenerators() async {
      await again();
      final removal = imageGenRemovalOf(plugin);
      return removal == null
          ? checkedDelete()
          : removal(current, checkedDelete);
    }

    Future<void> decisionModels() async {
      await again();
      final removal = decisionRemovalOf(plugin);
      return removal == null
          ? imageGenerators()
          : removal(current, imageGenerators);
    }

    Future<void> synthesizers() async {
      await again();
      final removal = ttsRemovalOf(plugin);
      return removal == null
          ? decisionModels()
          : removal(current, decisionModels);
    }

    Future<void> recognizers() async {
      await again();
      final removal = sttRemovalOf(plugin);
      return removal == null ? synthesizers() : removal(current, synthesizers);
    }

    final cache = embedderCacheOf(plugin);
    if (cache == null) return recognizers();
    // Where each installed record's file is now: an alias counts only
    // while its record still names the path the embedder opened (it may
    // have been installed again from elsewhere since).
    final installed = deletesFiles
        ? const <String, String>{}
        : await _currentLocations();
    // By name, as the speech caches match theirs: a path would have to be
    // resolved (a bundled resource that is gone cannot be), and a reinstall
    // of the same name from elsewhere changes it under a cached embedder.
    return cache.closeForRemovalOfFiles(
      filenames,
      recognizers,
      label: filenames.join(', '),
      // Only the record goes (no copy is deleted): an embedder that opens
      // the same path under another name still installed (two records
      // naming one file) still has its file, and stays open. A file two
      // embedders merely both have (one tokenizer) is no such alias.
      shouldClose: (builtFrom) {
        if (deletesFiles) return true;
        final removedPaths = {for (final name in filenames) ?builtFrom[name]};
        return !builtFrom.entries.any(
          (e) =>
              !filenames.contains(e.key) &&
              installed[e.key] == e.value &&
              removedPaths.contains(e.value),
        );
      },
    );
  }

  /// Each installed record's file location now, as an engine opens it
  /// (natively the record's location; on the web the URL the web manager's
  /// `getModelFilePaths` hands out); a record whose location cannot be
  /// resolved (a bundled resource that is gone) is left out.
  static Future<Map<String, String>> _currentLocations() async {
    final fileSystem = ServiceRegistry.instance.fileSystemService;
    final locations = <String, String>{};
    for (final record
        in await ServiceRegistry.instance.modelRepository.listInstalled()) {
      try {
        locations[record.id] = fileSystem is WebFileSystemService
            ? switch (record.source) {
                NetworkSource(:final url) =>
                  fileSystem.getUrl(record.id) ?? url,
                BundledSource(:final resourceName) =>
                  await fileSystem.getBundledResourcePath(resourceName),
                AssetSource(:final normalizedPath) =>
                  fileSystem.getUrl(record.id) ?? normalizedPath,
                FileSource(:final path) => fileSystem.getUrl(record.id) ?? path,
              }
            : await recordedFileLocation(record);
      } on Object {
        // Not a file this run can open: no alias of anything.
      }
    }
    return locations;
  }

  /// The installed records other than [except] whose core copy is [copy].
  static Future<Set<String>> _sharingCopy(
    String? copy, {
    required String except,
  }) async {
    if (copy == null) return const {};
    return {
      for (final record
          in await ServiceRegistry.instance.modelRepository.listInstalled())
        if (record.id != except && await coreCopyLocation(record) == copy)
          record.id,
    };
  }

  /// Refuses the uninstall of [modelId] when the active inference model
  /// reads another of [names], a record sharing its copy: the inference
  /// cache closes a model by its own file name, which that one is not.
  static void _refuseInferenceSharingCopy(
    Set<String> names,
    String modelId,
    ModelFileManager manager,
  ) {
    final active = manager.activeInferenceModel;
    // A fileless model reads no copy: its spec's file name is a carrier.
    if (active == null || readsNoFile(active)) return;
    for (final file in active.files) {
      if (file.filename == modelId || !names.contains(file.filename)) continue;
      refuseRemovingFor(modelId, active, reads: file.filename);
    }
  }

  /// The foreign name that names a file in [modelId]'s directory by file
  /// identity, or null: a name another case spells (a case-insensitive
  /// volume, APFS by default) or one reached through a link is in the
  /// directory the uninstall deletes whole, though not by its string. An
  /// owned name stops it even on one of the model's [members]; a mention
  /// only off them. Native only: on web no model is a file in a directory.
  ///
  /// A hard link in the directory to a file a foreign record reads stops the
  /// uninstall too, although deleting that entry would lose nothing (the
  /// other link keeps the file): identity cannot tell the two entries apart,
  /// and refusing errs on the side of the newer version's file.
  static Future<String?> _foreignFileInDirectory(
    String modelId,
    Set<String> members,
  ) async {
    if (kIsWeb) return null;
    final registry = ServiceRegistry.instance;
    final repository = registry.modelRepository;
    final storage = await registry.fileSystemService.getModelStorageDirectory();
    final ownedNames = await repository.listUnknownRecordOwnedFileNames();
    final mentionedNames = await repository.listUnknownRecordFileNames();
    // No foreign record: nothing to find, and no directory to walk.
    if (ownedNames.isEmpty && mentionedNames.isEmpty) return null;
    final directory = path.join(storage, modelId);
    final List<String> files;
    try {
      files = await filesUnder(directory);
    } on Exception catch (e) {
      throw ModelStorageException(
        'Cannot read $directory to check it holds no file of a newer version '
            'of the app before uninstalling $modelId: $e',
        e,
        'uninstall',
      );
    }
    if (files.isEmpty) return null;
    final locate = await appFileLocator();
    String at(String name) =>
        path.isAbsolute(name) ? locate(name) : path.join(storage, name);
    final owned = [for (final name in ownedNames) (name, at(name))];
    final mentioned = [for (final name in mentionedNames) (name, at(name))];
    final memberFiles = [for (final m in members) path.join(storage, m)];
    Future<String?> firstReading(
      List<(String, String)> names,
      String file,
    ) async {
      for (final (name, location) in names) {
        if (await compareFiles(location, file) != FileIdentity.different) {
          return name;
        }
      }
      return null;
    }

    for (final file in files) {
      if (await firstReading(owned, file) case final name?) return name;
      var member = false;
      for (final memberFile in memberFiles) {
        if (await compareFiles(memberFile, file) == FileIdentity.same) {
          member = true;
          break;
        }
      }
      if (member) continue;
      if (await firstReading(mentioned, file) case final name?) {
        return name;
      }
    }
    return null;
  }

  /// The directory model [modelId] as its install records describe it, or
  /// null when no file is recorded under `<modelId>/`.
  static Future<InferenceModelSpec?> _installedDirectoryModel(
    String modelId,
  ) async {
    final members = [
      for (final record
          in await ServiceRegistry.instance.modelRepository.listInstalled())
        if (record.id.startsWith('$modelId/')) record,
    ];
    if (members.isEmpty) return null;
    // Only the file names matter for the removal; which member is the
    // primary does not.
    final primary = members.first.id.substring(modelId.length + 1);
    final files = [
      for (final m in members)
        DirectoryBundleFile.member(
          modelId: modelId,
          bareName: m.id.substring(modelId.length + 1),
          primaryName: primary,
          source: m.source,
        ),
    ];
    // The records keep no model type, and nothing loads this spec.
    return InferenceModelSpec(
      name: modelId,
      modelSource: files.first.source,
      modelType: ModelType.general,
      fileType: ModelFileType.onnx,
      directoryFiles: files,
    );
  }

  /// Uninstalls every file of the directory model [spec], as [uninstallModel]
  /// does one file: the model built from it is closed first, the active
  /// identity is cleared when it is this model, and the manager deletes each
  /// file before its record, then the emptied directory.
  static Future<void> _uninstallDirectoryModel(
    InferenceModelSpec spec,
    LifecycleLane lane,
  ) async {
    final manager = FlutterEdgeAiPlugin.instance.modelManager;
    final names = {for (final f in spec.files) f.filename};
    final sources = await _recordedSources(spec);

    Future<void> remove() async {
      // Again here, after the close the cache may have waited on.
      refuseRemovingActive(names, activeModelsOf(manager));
      await _closingRoleModelsOf(names, lane: lane, () async {
        // A member installed again from another source while the model
        // closed belongs to another model, which this uninstall leaves.
        final replaced = _replacedSince(sources, await _recordedSources(spec));
        if (replaced.isNotEmpty) {
          throw StateError(
            '${spec.name} was installed again from another source '
            '(${replaced.join(', ')}) while the uninstall closed its model, '
            'so nothing was uninstalled. Call FlutterEdgeAi.uninstallModel '
            'again to remove the model installed now.',
          );
        }
        // Cleared before the records go: a delete that fails part-way leaves
        // the remaining members recorded, so the uninstall can be retried by
        // the same name, while a model with some of its files gone is no
        // longer the active one.
        final active = manager.activeInferenceModel;
        if (active != null &&
            active.files.any((f) => names.contains(f.filename))) {
          await manager.clearActiveInferenceIdentity();
        }
        await manager.deleteModel(spec);
      });
    }

    final cache = inferenceModelCacheOf(FlutterEdgeAiPlugin.instance);
    if (cache == null) return remove();
    // Any member names the model built from the directory.
    return cache.closeForRemoval(spec.files.first.filename, remove);
  }

  /// Uninstalls the fileless installations (built-in OS models) of
  /// [carrier] found before its model closes, and no other; when one is the
  /// active model, its model is closed first and its identity cleared before
  /// its installation goes, so a failed clear leaves the uninstall
  /// retryable. "Model not found" when there is none. A later release's
  /// installation of it refuses with [ModelStorageException] before
  /// anything changes.
  static Future<void> _uninstallFileless(
    String carrier,
    LifecycleLane lane,
  ) async {
    final manager = FlutterEdgeAiPlugin.instance.modelManager;
    final v2 = ServiceRegistry.instance.v2Storage!;
    // Refused, or not found, before its model is closed for nothing; the
    // installations seen now are the ones removed, never one published
    // under the carrier while the model closes.
    final ids = await v2.checkFilelessUninstall(carrier);
    if (ids.isEmpty) throw Exception('Model not found: $carrier');
    bool carries(ModelSpec spec) =>
        spec is InferenceModelSpec &&
        readsNoFile(spec) &&
        filelessCarrier(spec) == carrier;

    Future<void> remove() => lane.run(() async {
      final removed = await v2.uninstallFileless(
        ids,
        // The identity first: one that cannot be cleared keeps the
        // installation, so the uninstall can be retried.
        before: (present) async {
          final active = manager.activeInferenceModel;
          if (active is InferenceModelSpec &&
              active.fileType == ModelFileType.builtIn &&
              present.contains(
                InstallationDraft.fileless(active).installationId,
              )) {
            await manager.clearActiveInferenceIdentity();
          }
        },
      );
      // Decided in this step: of two uninstalls at once, the second finds
      // nothing left. An active built-in model with no installation (one an
      // earlier release made active, or one an uninstall left between its
      // install's publish and its activation) is no installation either:
      // "Model not found", as in 2.8; activating another model replaces
      // it.
      if (removed.isEmpty) throw Exception('Model not found: $carrier');
    });

    final cache = inferenceModelCacheOf(FlutterEdgeAiPlugin.instance);
    if (cache == null) return remove();
    return cache.closeForRemovalWhere(
      (identity) => carries(identity.spec),
      remove,
    );
  }

  /// Uninstall the active embedding model — uninstalls ALL its files (model +
  /// tokenizer) and clears the active-embedder identity. No-op if none active.
  /// Core's copies are deleted; a file installed with `fromFile` is the app's
  /// own and stays where it is.
  ///
  /// The embedder [getActiveEmbedder] built from those files is closed
  /// first, including the handle the app holds: a later call on it throws
  /// [EmbedderClosedException], and the next [getActiveEmbedder] throws
  /// [NoActiveModelError] until an embedder is installed again, which then
  /// gets a new embedder. A request already running finishes; the queued
  /// ones fail with [EmbedderClosedException]. A [getActiveEmbedder] call
  /// made meanwhile waits for the uninstall to end. When that close is still
  /// running after 60 seconds, the uninstall throws
  /// [EmbedderCloseTimeoutException] before anything is deleted, and can be
  /// retried. When another embedder was made active while this one was
  /// closing, nothing is deleted and a [StateError] says so; an activation
  /// that would complete while the files are being deleted waits for the
  /// uninstall to end. Both hold within this app process: another running
  /// instance of the app is not ordered with it.
  ///
  /// With [installationId] ([listInstallations]) that embedding
  /// installation is uninstalled whole instead, its model closed first; when
  /// it is the active one, its identity is cleared too. A legacy entry
  /// ([InstallationState.legacy]) is its one file, removed as
  /// [uninstallModel] removes it: a file the active model reads is refused
  /// ([StateError]); `uninstallEmbedder()` removes that model. An unknown id
  /// or another kind's throws [ArgumentError]; the id of a later release's
  /// installation a [ModelStorageException]; one that cannot be read, or
  /// one uninstalled, installed again or made active while its model
  /// closed, a [StateError].
  /// On Windows a file an app still has open is not deleted: the next start
  /// deletes it.
  static Future<void> uninstallEmbedder([String? installationId]) async {
    final plugin = FlutterEdgeAiPlugin.instance;
    final manager = plugin.modelManager;
    if (installationId != null) {
      return _uninstallById(
        installationId,
        ModelManagementType.embedding,
        call: 'uninstallEmbedder',
      );
    }
    final spec = manager.activeEmbeddingModel;
    if (spec == null) return;
    return _uninstallActiveEmbedder(spec);
  }

  /// [uninstallEmbedder] of the active model [spec].
  static Future<void> _uninstallActiveEmbedder(ModelSpec spec) async {
    final plugin = FlutterEdgeAiPlugin.instance;
    final manager = plugin.modelManager;
    final lane = ServiceRegistry.instance.lifecycleLane;
    // A lease refuses before the model closes.
    await _refuseLeasedModel(spec);
    final sources = await _recordedSources(spec);
    Future<void> remove() => _removeIfStillActive(
      spec,
      sources: sources,
      lane: lane,
      active: () => manager.activeEmbeddingModel,
      deleteFiles: () => manager.deleteModel(spec),
      remove: () async {
        // The manager deletes every artifact in the spec. Clear only after
        // the whole delete succeeds, so a partial storage failure leaves the
        // identity available for a retry. The facade is the sole owner of
        // this clear: one awaited tombstone, regardless of which platform
        // manager is installed.
        await manager.deleteModel(spec);
        await manager.clearActiveEmbeddingIdentity();
      },
    );

    // Closed before the files go: left open, the embedder keeps answering
    // from files that are gone and stays resident (measured on macOS).
    final cache = embedderCacheOf(plugin);
    if (cache == null) return remove();
    final paths = {...?(await manager.getModelFilePaths(spec))?.values};
    return cache.closeForRemoval(
      (params) =>
          paths.contains(params.modelPath) ||
          paths.contains(params.tokenizerPath),
      remove,
      label: spec.name,
    );
  }

  /// Uninstall the active STT model — uninstalls ALL its files and clears
  /// the active-STT identity. No-op if none active. Core's copies are
  /// deleted; a file installed with `fromFile` is the app's own and stays
  /// where it is.
  ///
  /// The recognizer [getActiveStt] built from those files is closed first,
  /// including the handle the app holds: a later call on it throws, and the
  /// next [getActiveStt] throws until a model is installed again, which then
  /// gets a new recognizer. A transcription already running finishes first.
  /// A [getActiveStt] call made meanwhile waits for the uninstall to end.
  /// When that close is still running after 60 seconds, the uninstall throws
  /// `TimeoutException` before anything is deleted, and can be retried.
  /// When another model was made active while this one was closing, nothing
  /// is deleted and a [StateError] says so; an activation that would
  /// complete while the files are being deleted waits for the uninstall to
  /// end. Both hold within this app process: another running instance of the
  /// app is not ordered with it.
  ///
  /// With [installationId] ([listInstallations]) that speech-to-text
  /// installation is uninstalled whole instead, its model closed first; when
  /// it is the active one, its identity is cleared too. A legacy entry
  /// ([InstallationState.legacy]) is its one file, removed as
  /// [uninstallModel] removes it: a file the active model reads is refused
  /// ([StateError]); `uninstallStt()` removes that model. An unknown id
  /// or another kind's throws [ArgumentError]; the id of a later release's
  /// installation a [ModelStorageException]; one that cannot be read, or
  /// one uninstalled, installed again or made active while its model
  /// closed, a [StateError].
  /// On Windows a file an app still has open is not deleted: the next start
  /// deletes it.
  static Future<void> uninstallStt([String? installationId]) async {
    final plugin = FlutterEdgeAiPlugin.instance;
    final manager = plugin.modelManager;
    if (installationId != null) {
      return _uninstallById(
        installationId,
        ModelManagementType.stt,
        call: 'uninstallStt',
      );
    }
    final spec = manager.activeSttModel;
    if (spec == null) return;
    return _uninstallActiveStt(spec);
  }

  /// [uninstallStt] of the active model [spec].
  static Future<void> _uninstallActiveStt(ModelSpec spec) async {
    final plugin = FlutterEdgeAiPlugin.instance;
    final manager = plugin.modelManager;
    final lane = ServiceRegistry.instance.lifecycleLane;
    // A lease refuses before the model closes.
    await _refuseLeasedModel(spec);
    final sources = await _recordedSources(spec);
    Future<void> remove() => _removeIfStillActive(
      spec,
      sources: sources,
      lane: lane,
      active: () => manager.activeSttModel,
      deleteFiles: () => manager.deleteModel(spec),
      remove: () async {
        await manager.deleteModel(spec);
        await manager.clearActiveSttIdentity();
      },
    );

    final removal = sttRemovalOf(plugin);
    if (removal == null) return remove();
    return removal({for (final file in spec.files) file.filename}, remove);
  }

  /// Uninstall the active TTS model — uninstalls ALL its files and clears
  /// the active-TTS identity. No-op if none active. Core's copies are
  /// deleted; a file installed with `fromFile` is the app's own and stays
  /// where it is.
  ///
  /// The synthesizer [getActiveTts] built from those files is closed first,
  /// including the handle the app holds: a later call on it throws, and the
  /// next [getActiveTts] throws until a model is installed again, which then
  /// gets a new synthesizer. A synthesis already running finishes first. A
  /// [getActiveTts] call made meanwhile waits for the uninstall to end. When
  /// that close is still running after 60 seconds, the uninstall throws
  /// `TimeoutException` before anything is deleted, and can be retried.
  /// When another model was made active while this one was closing, nothing
  /// is deleted and a [StateError] says so; an activation that would
  /// complete while the files are being deleted waits for the uninstall to
  /// end. Both hold within this app process: another running instance of the
  /// app is not ordered with it.
  ///
  /// With [installationId] ([listInstallations]) that text-to-speech
  /// installation is uninstalled whole instead, its model closed first; when
  /// it is the active one, its identity is cleared too. A legacy entry
  /// ([InstallationState.legacy]) is its one file, removed as
  /// [uninstallModel] removes it: a file the active model reads is refused
  /// ([StateError]); `uninstallTts()` removes that model. An unknown id
  /// or another kind's throws [ArgumentError]; the id of a later release's
  /// installation a [ModelStorageException]; one that cannot be read, or
  /// one uninstalled, installed again or made active while its model
  /// closed, a [StateError].
  /// On Windows a file an app still has open is not deleted: the next start
  /// deletes it.
  static Future<void> uninstallTts([String? installationId]) async {
    final plugin = FlutterEdgeAiPlugin.instance;
    final manager = plugin.modelManager;
    if (installationId != null) {
      return _uninstallById(
        installationId,
        ModelManagementType.tts,
        call: 'uninstallTts',
      );
    }
    final spec = manager.activeTtsModel;
    if (spec == null) return;
    return _uninstallActiveTts(spec);
  }

  /// [uninstallTts] of the active model [spec].
  static Future<void> _uninstallActiveTts(ModelSpec spec) async {
    final plugin = FlutterEdgeAiPlugin.instance;
    final manager = plugin.modelManager;
    final lane = ServiceRegistry.instance.lifecycleLane;
    // A lease refuses before the model closes.
    await _refuseLeasedModel(spec);
    final sources = await _recordedSources(spec);
    Future<void> remove() => _removeIfStillActive(
      spec,
      sources: sources,
      lane: lane,
      active: () => manager.activeTtsModel,
      deleteFiles: () => manager.deleteModel(spec),
      remove: () async {
        await manager.deleteModel(spec);
        await manager.clearActiveTtsIdentity();
      },
    );

    final removal = ttsRemovalOf(plugin);
    if (removal == null) return remove();
    return removal({for (final file in spec.files) file.filename}, remove);
  }

  /// [uninstallEmbedder], [uninstallStt] or [uninstallTts] (`call`) of the
  /// installation [installationId] of [role] (design 9.3): [ArgumentError]
  /// for an unknown id or one of another role. An installation goes whole,
  /// the active one's identity cleared ([_uninstallInstallation]); a legacy
  /// entry (no manifest) is its one file, removed as [uninstallModel]
  /// removes it, which refuses a file the active model reads.
  static Future<void> _uninstallById(
    String installationId,
    ModelManagementType role, {
    required String call,
  }) async {
    final found = await installationOfRole(installationId, role, call: call);
    if (found.manifest case final manifest?) {
      return _uninstallInstallation(manifest, role);
    }
    // A legacy entry is its one file, active or not: as
    // uninstallModel(file), which refuses the active model's file.
    return _uninstallModel(found.record!.id, found: found.record!.source);
  }

  /// Uninstalls [manifest]'s installation of [role] whole, its manifest and
  /// directory, without rebuilding its spec (one `uninstallModel` of a file
  /// may have trimmed it). When it is the active model of its role, decided
  /// once by its id, its active identity is cleared in
  /// the deleting step. The model the role's cache built from its files is
  /// closed first. One uninstalled, installed again (another revision),
  /// made active or made inactive meanwhile throws [StateError] and nothing
  /// goes.
  static Future<void> _uninstallInstallation(
    InstallationManifest manifest,
    ModelManagementType role,
  ) async {
    final manager = FlutterEdgeAiPlugin.instance.modelManager;
    final id = manifest.installationId;
    // A lease refuses before anything closes or is cleared.
    void refuseLeased() => ModelLeases.refuse(
      installationId: id,
      records: [for (final f in manifest.files) f.path],
      what: 'The uninstall of ${manifest.displayName}',
    );
    refuseLeased();
    final found = (role: role, manifest: manifest, record: null);
    final wasActive = await isActiveFound(manager, found);
    Future<void> remove() =>
        ServiceRegistry.instance.lifecycleLane.run(() async {
          final v2 = ServiceRegistry.instance.v2Storage!;
          final now = (await v2.manifests())
              .where((m) => m.installationId == id)
              .firstOrNull;
          if (now == null || now.rev != manifest.rev) {
            throw StateError(
              '${manifest.displayName} (installation $id) was uninstalled or '
              'installed again while its uninstall closed its model, so '
              'nothing was uninstalled.',
            );
          }
          if (await isActiveFound(manager, found) != wasActive) {
            throw StateError(
              '${manifest.displayName} (installation $id) was made '
              '${wasActive ? 'inactive' : 'active'} while its uninstall '
              'closed its model, so nothing was uninstalled. Call the '
              'uninstall again.',
            );
          }
          // A lease taken while the model closed refuses here too, before
          // the identity is cleared.
          refuseLeased();
          // The identity first: one that cannot be cleared keeps the
          // installation, and the uninstall can be called again.
          if (wasActive) await _clearActiveIdentity(manager, role);
          if (!await v2.uninstallInstallation(id)) {
            throw StateError(
              '${manifest.displayName} (installation $id) could not be '
              'uninstalled: its manifest is not this release\'s any more.',
            );
          }
        });
    final removal = cacheRemovalOf(role, label: manifest.displayName);
    if (removal == null) return remove();
    // The caches know a model by its files' names: another installation of
    // the same names (the same file under another model type) may be the
    // active model, which an inactive one's uninstall leaves open.
    final active = wasActive ? null : activeOfRoleType(manager, role);
    final activeNames = <String>{...?active?.files.map((f) => f.filename)};
    return removal({
      for (final f in manifest.files)
        if (!activeNames.contains(f.path)) f.path,
    }, remove);
  }

  static Future<void> _clearActiveIdentity(
    ModelFileManager manager,
    ModelManagementType role,
  ) => switch (role) {
    ModelManagementType.inference => manager.clearActiveInferenceIdentity(),
    ModelManagementType.embedding => manager.clearActiveEmbeddingIdentity(),
    ModelManagementType.stt => manager.clearActiveSttIdentity(),
    ModelManagementType.tts => manager.clearActiveTtsIdentity(),
    ModelManagementType.decision => clearActiveDecisionIdentityOf(manager),
    // A custom model has no slot.
    ModelManagementType.custom => Future<void>.value(),
    ModelManagementType.imageGen => clearActiveImageGenIdentityOf(manager),
  };

  /// Throws [StateError] naming the holders while a lease holds [spec]'s
  /// installation or a file of it: asked before anything of it closes.
  static Future<void> _refuseLeasedModel(ModelSpec spec) async =>
      ModelLeases.refuse(
        installationId: await ServiceRegistry.instance.v2Storage
            ?.installationOf(spec),
        records: [for (final f in spec.files) f.filename],
        what: 'Uninstalling ${spec.name}',
      );

  /// Runs [remove], the deleting step of `uninstallEmbedder`, `uninstallStt`
  /// or `uninstallTts` for [spec], as one step of [lane], when its role's
  /// active model ([active]) still reads exactly [spec]'s files. The name is
  /// not compared: a restored spec and the builder's spec of one model can
  /// differ in it.
  ///
  /// With no model active any more (the identity was cleared meanwhile)
  /// [spec]'s files are still deleted with [deleteFiles], which keeps a file
  /// another role's active model reads and skips one with no record (another
  /// uninstall removed it). A model with other
  /// files, or with the same file names recorded from other sources than
  /// [sources] (read when the uninstall began), made active while [spec]'s
  /// model was closing is not touched:
  /// nothing is deleted and a [StateError] names the files of [spec] the
  /// active model does not read, which [uninstallModel] removes.
  /// Throws [StateError] while a lease holds [spec]'s installation or any
  /// of its files by name (a model opened with `openModel` or
  /// `openDecisionModel`, a custom model's lease).
  static Future<void> _removeIfStillActive(
    ModelSpec spec, {
    required Map<String, ModelSource> sources,
    required LifecycleLane lane,
    required ModelSpec? Function() active,
    required Future<void> Function() remove,
    required Future<void> Function() deleteFiles,
  }) => lane.run(() async {
    // A lease taken while the model closed refuses here, before anything
    // goes.
    await _refuseLeasedModel(spec);
    final now = active();
    final files = {for (final f in spec.files) f.filename};
    if (now == null) return deleteFiles();
    final nowFiles = {for (final f in now.files) f.filename};
    if (!setEquals(files, nowFiles)) {
      // Those still installed: an install storage v2 install that replaced
      // the model (7.5) removed its own.
      final repository = ServiceRegistry.instance.modelRepository;
      final left = [
        for (final name in files.difference(nowFiles))
          if (await repository.isInstalled(name)) name,
      ];
      final kept = left.isEmpty
          ? ''
          : ' Files of ${spec.name} it does not read stay installed: '
                '${left.join(', ')}; FlutterEdgeAi.uninstallModel removes '
                'each of them.';
      final made = now.name == spec.name
          ? '${spec.name} was installed again with other files '
                '(${nowFiles.join(', ')})'
          : '${now.name} was made active';
      throw StateError(
        '$made while ${spec.name} was closing for the uninstall, so nothing '
        'was uninstalled.$kept Call the uninstall again to remove the model '
        'that is active now.',
      );
    }
    // The same names, recorded from other sources since the uninstall
    // began: another model was installed over them.
    final replaced = _replacedSince(sources, await _recordedSources(spec));
    if (replaced.isNotEmpty) {
      final made = now.name == spec.name
          ? '${spec.name} was installed again from other sources '
                '(${replaced.join(', ')})'
          : '${now.name} was made active with the same files from other '
                'sources (${replaced.join(', ')})';
      throw StateError(
        '$made while ${spec.name} was closing for the uninstall, so nothing '
        'was uninstalled. Call the uninstall again to remove the model that '
        'is active now.',
      );
    }
    await remove();
  });

  /// The files of [before] (sources by name, as [_recordedSources] read
  /// them) whose record [now] names another source.
  static List<String> _replacedSince(
    Map<String, ModelSource> before,
    Map<String, ModelSource> now,
  ) => [
    for (final MapEntry(key: name, value: source) in before.entries)
      if (now[name] case final after? when !sameModelSource(source, after))
        name,
  ];

  /// The source each file of [spec] is recorded from now; a file with no
  /// record is left out.
  static Future<Map<String, ModelSource>> _recordedSources(
    ModelSpec spec,
  ) async {
    final repository = ServiceRegistry.instance.modelRepository;
    return {
      for (final file in spec.files)
        if (await repository.loadModel(file.filename) case final record?)
          file.filename: record.source,
    };
  }

  /// Delete orphaned files and stale metadata left by interrupted installs.
  static Future<void> performCleanup() =>
      FlutterEdgeAiPlugin.instance.modelManager.performCleanup();

  /// Current on-device storage usage across installed models.
  static Future<StorageStats> getStorageInfo() =>
      FlutterEdgeAiPlugin.instance.modelManager.getStorageInfo();

  /// Files on disk that have no matching installed-model metadata.
  static Future<List<OrphanedFileInfo>> getOrphanedFiles() =>
      FlutterEdgeAiPlugin.instance.modelManager.getOrphanedFiles();

  /// Delete orphaned files; returns the number of files removed.
  static Future<int> cleanupStorage() =>
      FlutterEdgeAiPlugin.instance.modelManager.cleanupStorage();

  /// Check if OPFS streaming mode is supported by the current browser
  ///
  /// Returns true on web if OPFS is available, false otherwise.
  /// Always returns false on mobile platforms.
  ///
  /// OPFS (Origin Private File System) is required for streaming mode,
  /// which allows loading large models (>2GB) without hitting ArrayBuffer limits.
  ///
  /// Browser support:
  /// - Chrome 86+ ✅
  /// - Edge 86+ ✅
  /// - Safari 15.2+ ✅
  /// - Firefox: Not yet supported ❌
  ///
  /// Example:
  /// ```dart
  /// if (await FlutterEdgeAi.isStreamingSupported()) {
  ///   await FlutterEdgeAi.initialize(
  ///     webStorageMode: WebStorageMode.streaming,
  ///   );
  /// } else {
  ///   print('OPFS not available, using cacheApi mode');
  ///   await FlutterEdgeAi.initialize(
  ///     webStorageMode: WebStorageMode.cacheApi,
  ///   );
  /// }
  /// ```
  static Future<bool> isStreamingSupported() async {
    // Streaming only supported on web platform
    if (!kIsWeb) {
      return false;
    }

    try {
      final registry = ServiceRegistry.instance;

      // Check if web storage mode is streaming
      if (registry.webStorageMode != WebStorageMode.streaming) {
        return false;
      }

      // Check if OPFS service is available
      final downloadService = registry.downloadService;
      if (downloadService is! WebDownloadService) {
        return false;
      }

      return downloadService.opfsService != null;
    } catch (e) {
      // ServiceRegistry not initialized or error checking
      return false;
    }
  }

  /// Resets core's services at once, for tests; apps call [dispose].
  ///
  /// Unlike [dispose] it does not wait for an install, activation or
  /// uninstall step that is running: that step goes on beside whatever is
  /// initialized next.
  static void reset() {
    _resetCoreState();
  }

  /// Resets Flutter Edge AI's core services.
  ///
  /// RAG indexes have an independent lifecycle in `flutter_edge_ai_rag` and
  /// must be disposed by their owner. This method never closes them. Installed
  /// models and loaded runtimes also survive: they live in the platform plugin
  /// instance and persistent model repository, not the DI singleton.
  ///
  /// An install, activation or uninstall step that is running ends before
  /// the services are reset, however long it takes; one that had not started
  /// fails with a [StateError]. Called from inside such a step, it throws a
  /// [StateError]. A third-party `ModelFileManager.deleteModel` that hangs
  /// inside the deleting step of [uninstallEmbedder], [uninstallStt] or
  /// [uninstallTts] makes this wait for it.
  static Future<void> dispose() async {
    if (LifecycleLane.inStep) {
      throw StateError(
        'FlutterEdgeAi.dispose was called from inside a model install, '
        'activation or uninstall, which it would wait for; call it after '
        'that one ends.',
      );
    }
    _disposesPending++;
    final endTurn = await _takeTurn();
    try {
      // An install's activation or an uninstall's delete that is running
      // ends first, with the registry it began with: none of it then runs
      // beside the next initialize's.
      await ServiceRegistry.retireLifecycleLane();
      _resetCoreState();
      // The next initialize restores the active models again, in its own
      // zone and against its registry.
      if (FlutterEdgeAiPlugin.instance.modelManager
          case final ForgetsInitialization manager) {
        manager.forgetInitialization();
      }
    } finally {
      _disposesPending--;
      endTurn();
    }
  }

  /// The end of the last [initialize] or [dispose] called: each runs once
  /// every one called before it has ended, so overlapping calls leave the
  /// state the last one asks for.
  static final _transitions = ZoneSafeTail();

  /// The [dispose] calls that have not ended.
  static int _disposesPending = 0;

  /// Waits for every [initialize] and [dispose] called before, and returns
  /// what ends this one's turn.
  static Future<void Function()> _takeTurn() async {
    final (previous, ended) = _transitions.push();
    await previous;
    return ended.complete;
  }

  static void _resetCoreState() {
    _catalog = null;
    ServiceRegistry.reset();
    EngineRegistry.instance.reset();
    EmbeddingRegistry.instance.reset();
    EmbeddingTokenizerRegistry.instance.reset();
    SttRegistry.instance.reset();
    TtsRegistry.instance.reset();
    DecisionModelRegistry.instance.reset();
    ImageGeneratorRegistry.instance.reset();
    SkillExecutorRegistry.instance.reset();
    HuggingFaceResolverRegistry.instance.reset();
    forgetLoadedProviders();
  }
}
