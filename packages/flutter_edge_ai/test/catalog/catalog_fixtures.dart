// Small catalogs for the catalog tests: hand-written subclasses of the core
// base classes, the way an engine's generated catalog extends them.

import 'package:flutter_edge_ai/engine.dart';
import 'package:flutter_edge_ai/src/model_management/model_specs.dart'
    show TtsAbsoluteUrl, TtsModelTypeManifest, TtsRelativeSuffix;

const rev = '0123456789abcdef0123456789abcdef01234567';

/// A well-formed sha256 (64 hex digits): core checks its form, never the
/// bytes.
const sha64 =
    'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa';

/// The artifact [type]'s installer downloads for [name] under [base]: its own
/// repo, or the absolute URL the type fetches it from (Inflect's G2P files).
ModelArtifact ttsArtifact(
  TtsModelType type,
  String name, {
  required int size,
  String revision = rev,
}) {
  switch (type.fetchLocationFor(name)) {
    case TtsAbsoluteUrl(:final url):
      final parts = Uri.parse(url).pathSegments; // owner/repo/resolve/rev/…
      return artifact(
        parts.skip(4).join('/'),
        size: size,
        repo: '${parts[0]}/${parts[1]}',
        revision: parts[3],
        installFilename: name,
      );
    case TtsRelativeSuffix(:final suffix):
      return artifact(
        suffix,
        size: size,
        installFilename: name,
        revision: revision,
      );
  }
}

ModelArtifact artifact(
  String path, {
  int size = 1024 * 1024 + 16,
  String? installFilename,
  String sha = sha64,
  String repo = 'litert-community/tiny',
  String revision = rev,
}) => ModelArtifact(
  repo: repo,
  revision: revision,
  path: path,
  sha256: sha,
  sizeBytes: size,
  installFilename: installFilename ?? path.split('/').last,
);

final class TestNpu extends NpuTarget {
  const TestNpu(this.npuVendor, this.socModel);

  @override
  final NpuVendor? npuVendor;

  @override
  final String socModel;
}

final class TestLlm extends InferenceVariant {
  TestLlm(
    this.slug, {
    this.modelId = 'tiny-llm',
    ModelArtifact? file,
    this.npuTarget,
    this.backendsHere = const {PreferredBackend.cpu, PreferredBackend.gpu},
    this.modelType = ModelType.gemma4,
    this.fileType = ModelFileType.litertlm,
    this.noFile = false,
  }) : _file = file ?? artifact('$slug.litertlm');

  final String slug;
  final ModelArtifact _file;
  final bool noFile;

  @override
  ModelArtifact? get file => noFile ? null : _file;

  @override
  final String modelId;

  @override
  String get id => '$modelId/$slug';

  @override
  String get catalogName => _testCatalog;

  @override
  final NpuTarget? npuTarget;

  @override
  final Set<PreferredBackend> backendsHere;

  @override
  final ModelType modelType;

  @override
  final ModelFileType fileType;

  @override
  ModelRuntimeDefaults get runtimeDefaults =>
      const ModelRuntimeDefaults(maxTokens: 4096);
}

final class TestEmbedder extends EmbedderVariant {
  TestEmbedder({
    required this.model,
    this.tokenizer,
    this.ragProfileId = 'tiny-embedder-v1',
    this.backendsHere = const {PreferredBackend.cpu},
  });

  @override
  final Set<PreferredBackend> backendsHere;

  @override
  final ModelArtifact model;

  @override
  final ModelArtifact? tokenizer;

  @override
  final String ragProfileId;

  @override
  String get id => 'tiny-embedder/seq256';

  @override
  String get modelId => 'tiny-embedder';

  @override
  String get catalogName => _testCatalog;

  @override
  int get dimension => 768;

  @override
  int get maxInputTokens => 256;

  @override
  Set<EmbeddingModality> get modalities => const {EmbeddingModality.text};
}

/// A Matcha bundle: one artifact per manifest file, all of [size] bytes.
final class TestTts extends TtsVariant {
  TestTts({
    int size = 1024 * 1024 + 16,
    this.type = TtsModelType.matcha,
    bool dropLast = false,
    this.revision = rev,
    String? baseUrl,
    List<String> extra = const [],
    bool repeatFirst = false,
  }) : baseUrl =
           baseUrl ??
           'https://huggingface.co/litert-community/tiny/resolve/$revision/',
       files = [
         for (final name in type.manifest)
           ttsArtifact(type, name, size: size, revision: revision),
         if (repeatFirst)
           ttsArtifact(
             type,
             type.manifest.first,
             size: size,
             revision: revision,
           ),
         for (final name in extra)
           ttsArtifact(type, name, size: size, revision: revision),
       ]..length -= dropLast ? 1 : 0;

  @override
  final List<ModelArtifact> files;

  @override
  final TtsModelType type;

  /// The commit the bundle's own files are pinned to.
  final String revision;

  @override
  final String baseUrl;

  @override
  String get id => 'tiny-tts/bundle';

  @override
  String get modelId => 'tiny-tts';

  @override
  String get catalogName => _testCatalog;

  @override
  Set<PreferredBackend> get backendsHere => const {PreferredBackend.cpu};
}

final class TestStt extends SttVariant {
  TestStt({
    int modelSize = 1024 * 1024 + 16,
    int tokenizerSize = 1024 * 1024 + 16,
    String? modelInstallFilename,
    this.backendsHere = const {PreferredBackend.cpu},
  }) : model = artifact(
         'tiny_stt.tflite',
         size: modelSize,
         installFilename: modelInstallFilename,
       ),
       tokenizer = artifact('tiny_stt_tokenizer.json', size: tokenizerSize);

  @override
  final ModelArtifact model;

  @override
  final ModelArtifact tokenizer;

  @override
  SttModelType get type => SttModelType.moonshine;

  @override
  String get id => 'tiny-stt/f32';

  @override
  String get modelId => 'tiny-stt';

  @override
  String get catalogName => _testCatalog;

  @override
  final Set<PreferredBackend> backendsHere;
}

final class TestDecision extends DecisionVariant {
  TestDecision({
    int size = 1024 * 1024 + 16,
    String? installFilename,
    this.backendsHere = const {PreferredBackend.cpu},
  }) : model = artifact(
         'tiny_decision.task',
         size: size,
         installFilename: installFilename,
       );

  @override
  final ModelArtifact model;

  @override
  String get id => 'tiny-decision/s256';

  @override
  String get modelId => 'tiny-decision';

  @override
  String get catalogName => 'test_catalog';

  @override
  final Set<PreferredBackend> backendsHere;
}

final class TestImageGen extends ImageGenVariant {
  TestImageGen({
    int size = 1024 * 1024 + 16,
    this.backendsHere = const {PreferredBackend.cpu},
    bool twice = false,
  }) : files = [
         if (twice) artifact('sd_tiny.gguf', size: size),
         artifact('sd_tiny.gguf', size: size),
         artifact(
           'taesd/model.gguf',
           size: size,
           installFilename: 'taesd_tiny.gguf',
         ),
       ];

  @override
  final List<ModelArtifact> files;

  @override
  ModelFileRole? roleOf(ModelArtifact file) =>
      file.installFilename == 'sd_tiny.gguf'
      ? const ModelFileRole('checkpoint')
      : null;

  @override
  ImageGenConfig get generationDefaults => const ImageGenConfig(steps: 1);

  @override
  String get id => 'tiny-image/q8';

  @override
  String get modelId => 'tiny-image';

  @override
  String get catalogName => 'test_catalog';

  @override
  final Set<PreferredBackend> backendsHere;
}

final class TestModel extends CatalogModel {
  TestModel(this.id, this.variants, {this.displayName = 'Tiny'});

  @override
  final String id;

  @override
  final List<CatalogVariant> variants;

  @override
  final String displayName;

  @override
  String get family => 'tiny';

  @override
  String get archClass => 'dense';

  @override
  String get license => 'apache-2.0';

  @override
  String get licenseUrl => 'https://www.apache.org/licenses/LICENSE-2.0';
}

final class TestCatalog extends ModelCatalog {
  TestCatalog(this.name, this.models);

  @override
  final String name;

  @override
  final List<CatalogModel> models;
}

/// A provider that ships [modelCatalog], like an engine package.
final class TestSource implements ModelCatalogSource {
  TestSource(this.modelCatalog);

  @override
  final ModelCatalog modelCatalog;
}

/// The model manager is one per isolate, so a test would otherwise start
/// with the active models an earlier test left (whose files went with its
/// temporary directory).
Future<void> clearActiveModels() async {
  final manager = FlutterEdgeAiPlugin.instance.modelManager;
  await manager.clearActiveInferenceIdentity();
  await manager.clearActiveEmbeddingIdentity();
  await manager.clearActiveSttIdentity();
  await manager.clearActiveTtsIdentity();
}

/// The fixtures' catalog name (every variant's `catalogName`).
const catalogName = _testCatalog;

// What the variants' `catalogName` getters return: inside a variant the
// getter hides [catalogName].
const _testCatalog = 'test_catalog';

/// The providers of the fixtures' [catalogName] for each role, claiming
/// every model: a catalog install is refused before any byte without its
/// catalog's provider (core 2.9.0, design 13.3), so a test that installs
/// from the fixtures' catalog registers them, as an app registers its
/// engine package. They build nothing.
final class CatalogEngine
    implements InferenceEngineProvider, ModelCatalogSource {
  @override
  ModelCatalog get modelCatalog => TestCatalog(catalogName, const []);

  @override
  String get name => 'CatalogEngine';

  @override
  int get priority => 0;

  @override
  bool canHandle(InferenceModelSpec spec) => true;

  @override
  Future<InferenceModel> createModel(
    InferenceModelSpec spec,
    RuntimeConfig config,
  ) => throw UnimplementedError('a fixture builds no model');
}

/// [CatalogEngine] for embedders.
final class CatalogEmbeddingBackend extends EmbeddingBackendProvider
    implements ModelCatalogSource {
  @override
  ModelCatalog get modelCatalog => TestCatalog(catalogName, const []);

  @override
  String get name => 'CatalogEmbeddingBackend';

  @override
  bool canHandle(EmbeddingModelSpec spec) => true;

  @override
  Future<EmbeddingPassDescriptor<Object>> describe(
    EmbeddingModelSpec spec,
    RuntimeConfig config,
  ) => throw UnimplementedError('a fixture builds no model');
}

/// [CatalogEngine] for speech-to-text.
final class CatalogSttBackend
    implements SttBackendProvider, ModelCatalogSource {
  @override
  ModelCatalog get modelCatalog => TestCatalog(catalogName, const []);

  @override
  String get name => 'CatalogSttBackend';

  @override
  int get priority => 0;

  @override
  bool canHandle(SttModelSpec spec) => true;

  @override
  Future<SpeechRecognizer> createModel(
    SttModelSpec spec,
    RuntimeConfig config,
  ) => throw UnimplementedError('a fixture builds no model');
}

/// [CatalogEngine] for text-to-speech.
final class CatalogTtsBackend
    implements TtsBackendProvider, ModelCatalogSource {
  @override
  ModelCatalog get modelCatalog => TestCatalog(catalogName, const []);

  @override
  String get name => 'CatalogTtsBackend';

  @override
  int get priority => 0;

  @override
  bool canHandle(TtsModelSpec spec) => true;

  @override
  Future<SpeechSynthesizer> createModel(
    TtsModelSpec spec,
    RuntimeConfig config,
  ) => throw UnimplementedError('a fixture builds no model');
}

/// [CatalogEngine] for decision models.
final class CatalogDecisionProvider extends DecisionModelProvider
    implements ModelCatalogSource {
  @override
  ModelCatalog get modelCatalog => TestCatalog(catalogName, const []);

  @override
  String get name => 'CatalogDecisionProvider';

  @override
  bool canHandle(DecisionModelSpec spec) => true;

  @override
  DecisionModelDescription describe(DecisionModelSpec spec) =>
      DecisionModelDescription(
        questionTypes: {DeciderQuestionType.choice},
        maxInputTokens: 256,
        backends: {PreferredBackend.cpu},
      );

  @override
  Future<DecisionModel> createModel(
    DecisionModelSpec spec,
    InstallationFiles files,
    RuntimeConfig config,
  ) => throw UnimplementedError('a fixture builds no model');
}

/// [CatalogEngine] for image generation.
final class CatalogImageGeneratorProvider extends ImageGeneratorProvider
    implements ModelCatalogSource {
  @override
  ModelCatalog get modelCatalog => TestCatalog(catalogName, const []);

  @override
  String get name => 'CatalogImageGeneratorProvider';

  @override
  bool canHandle(ImageGenModelSpec spec) => true;

  @override
  Future<ImageGenerator> createModel(
    ImageGenModelSpec spec,
    InstallationFiles files,
    RuntimeConfig config,
  ) => throw UnimplementedError('a fixture builds no model');
}
