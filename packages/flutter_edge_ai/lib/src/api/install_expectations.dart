import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter_edge_ai/src/model_management/decision_slot.dart';
import 'package:flutter_edge_ai/src/model_management/model_leases.dart'
    show ModelLeases;
import 'package:flutter_edge_ai/src/model_management/image_gen_slot.dart';
import 'package:flutter_edge_ai/flutter_edge_ai.dart' show FlutterEdgeAiPlugin;
import 'package:flutter_edge_ai/src/catalog/model_catalog.dart';
import 'package:flutter_edge_ai/src/di/service_registry.dart';
import 'package:flutter_edge_ai/src/domain/model_source.dart'
    show BundledSource, FileSource;
import 'package:flutter_edge_ai/src/model.dart' show ModelFileType;
import 'package:flutter_edge_ai/src/model_file_manager_interface.dart';
import 'package:flutter_edge_ai/src/model_management/install_rule.dart';
import 'package:flutter_edge_ai/src/model_management/model_specs.dart';
import 'package:flutter_edge_ai/src/registry/hugging_face_resolver.dart'
    show ResolvedHfFile;
import 'package:flutter_edge_ai/src/services/file_system_service.dart';
import 'package:flutter_edge_ai/src/utils/file_name_utils.dart';
import 'package:meta/meta.dart' show visibleForTesting;

final _sha256Hex = RegExp(r'^[0-9a-fA-F]{64}$');
final _commit = RegExp(r'^[0-9a-f]{40}$');

/// What an installed file should be: the `expectedSize` an installation
/// builder was given for it. `const FileExpectation()` is the empty one:
/// nothing to check.
final class FileExpectation {
  /// An expectation; see [FileExpectation.checked] for one from a caller.
  const FileExpectation({this.size});

  /// [size] as a caller passed it, refused before anything downloads when it
  /// cannot be right (negative).
  factory FileExpectation.checked({int? size}) {
    if (size != null && size < 0) {
      throw ArgumentError.value(size, 'expectedSize', 'must not be negative');
    }
    return FileExpectation(size: size);
  }

  /// Bytes, exactly.
  final int? size;

  /// Whether there is anything to check.
  bool get isEmpty => size == null;
}

/// What each member of a DIRECTORY model resolved from Hugging Face must be
/// once installed, keyed by its installed file name (`<directoryName>/<name>`,
/// as `DirectoryBundleFile.member` names it): its [ResolvedHfFile.sizeBytes]
/// when the resolver gave one, nothing to check otherwise. A negative size is
/// refused with [ArgumentError] before anything downloads. A single-file
/// model's size is not checked.
Map<String, FileExpectation> directoryMemberExpectations(
  String directoryName,
  List<ResolvedHfFile> files,
) => {
  for (final f in files)
    '$directoryName/${f.name}': f.sizeBytes == null
        ? const FileExpectation()
        : FileExpectation.checked(size: f.sizeBytes),
};

/// The largest file the web holds outside `WebStorageMode.streaming`: a file
/// is read whole into one `ArrayBuffer`, which browsers cap near 2 GiB.
const webCacheLimitBytes = 2 * 1024 * 1024 * 1024;

/// Refuses, before anything is downloaded, a file whose expected size is over
/// [webCacheLimitBytes] on the web in any storage mode but streaming (the
/// default `WebStorageMode.cacheApi`, and `none`): the download would fail
/// part-way. `WebStorageMode.streaming` (OPFS) holds
/// it. [web] and [streaming] replace the runtime's answers in tests.
void refuseTooLargeForWebCache(
  Map<String, FileExpectation> expected, {
  bool? web,
  bool? streaming,
}) {
  if (!(web ?? kIsWeb)) return;
  if (streaming ?? ServiceRegistry.instance.useStreamingStorage) return;
  final tooLarge = [
    for (final MapEntry(key: name, value: e) in expected.entries)
      if ((e.size ?? 0) > webCacheLimitBytes) name,
  ];
  if (tooLarge.isEmpty) return;
  throw UnsupportedError(
    '${tooLarge.join(', ')} is over 2 GiB, more than this web storage mode '
    'holds; only WebStorageMode.streaming does. Pass '
    'webStorageMode: WebStorageMode.streaming to FlutterEdgeAi.initialize.',
  );
}

/// The active model of every kind, read before an install changes any: a
/// file name is one file, whichever kind of model reads it.
List<ModelSpec> activeModelsOf(ModelFileManager manager) => [
  ?manager.activeInferenceModel,
  ?manager.activeEmbeddingModel,
  ?manager.activeSttModel,
  ?manager.activeTtsModel,
  ?activeDecisionModelOf(manager),
  ?activeImageGenModelOf(manager),
];

/// Refuses, before anything is downloaded, an install with an expectation
/// that would write over a file one of the [active] models reads (of any
/// kind): were the file then not what was expected, that model would be left
/// reading it. Without an expectation the install replaces it as before. Not
/// on the web, where nothing is checked.
///
/// The message names the model's kind, its name and the call that
/// uninstalls it, in the words [activeFileRefusal] writes: the example app
/// reads them, and a test holds them.
void refuseReplacingActive(
  List<FileInstallStep> steps,
  Map<String, FileExpectation> expected,
  List<ModelSpec> active,
) {
  // A file a lease holds is not written over (design 6.2), on the web too.
  ModelLeases.refuse(
    records: [
      for (final step in steps)
        if (step.installs) step.file.filename,
    ],
    what: 'Installing over a leased file',
  );
  if (kIsWeb) return;
  for (final step in steps) {
    if (!step.installs || (expected[step.file.filename]?.isEmpty ?? true)) {
      continue;
    }
    for (final model in active) {
      if (!model.files.any((f) => f.filename == step.file.filename)) continue;
      throw StateError(activeFileRefusal(step.file.filename, model));
    }
  }
}

/// The active model of [spec]'s role, or null.
ModelSpec? activeOfRole(ModelFileManager manager, ModelSpec spec) =>
    activeOfRoleType(manager, spec.type);

/// The active model of [role], or null.
ModelSpec? activeOfRoleType(
  ModelFileManager manager,
  ModelManagementType role,
) => switch (role) {
  ModelManagementType.inference => manager.activeInferenceModel,
  ModelManagementType.embedding => manager.activeEmbeddingModel,
  ModelManagementType.stt => manager.activeSttModel,
  ModelManagementType.tts => manager.activeTtsModel,
  ModelManagementType.decision => activeDecisionModelOf(manager),
  ModelManagementType.custom => null,
  ModelManagementType.imageGen => activeImageGenModelOf(manager),
};

/// [plan] of [spec]'s files on the 2.8 path, unless it would change a file
/// the active model of [spec]'s role reads while [activate] is false: the
/// file under a name is one model, so installing another source under the
/// active model's name would repoint the active model (now, or at the next
/// start, when its old copy is released) without making anything active.
List<FileInstallStep> keepingActiveModel(
  ModelSpec spec,
  List<FileInstallStep> plan, {
  required bool activate,
}) {
  if (activate) return plan;
  final active = activeOfRole(FlutterEdgeAiPlugin.instance.modelManager, spec);
  if (active == null) return plan;
  final activeNames = {for (final f in active.files) f.filename};
  final replaced = [
    for (final step in plan)
      if (step.installs && activeNames.contains(step.file.filename))
        step.file.filename,
  ];
  if (replaced.isEmpty) return plan;
  throw StateError(_keepingRefusal(replaced, active));
}

/// [keepingActiveModel] for an install storage v2 install: a [StateError]
/// when an install of [spec] with [activate] false would make the active
/// model of its role read another source's file under its name (the later
/// install's file answers for it). A name recorded from the same source is
/// the same file.
Future<void> keepingActiveModelV2(
  ModelSpec spec, {
  required bool activate,
}) async {
  if (activate) return;
  final active = activeOfRole(FlutterEdgeAiPlugin.instance.modelManager, spec);
  if (active == null) return;
  final activeNames = {for (final f in active.files) f.filename};
  final repository = ServiceRegistry.instance.modelRepository;
  final replaced = [
    for (final file in spec.files)
      if (activeNames.contains(file.filename))
        if (await repository.loadModel(file.filename) case final record?
            when !sameModelSource(record.source, file.source))
          file.filename,
  ];
  if (replaced.isEmpty) return;
  throw StateError(_keepingRefusal(replaced, active));
}

String _keepingRefusal(List<String> replaced, ModelSpec active) =>
    'install(activate: false) would replace ${replaced.join(', ')}, which '
    'the active model ${active.name} reads. Use another file name, or '
    'install(activate: true) to make it the active model.';

/// What a size check says of [filename], of another size than expected,
/// that it keeps because the active [model] reads it.
String activeFileKept(String filename, ModelSpec model) =>
    'The active model ${model.name} reads this file, so it was kept: '
    'uninstall it first (${_uninstallCall(filename, model)}), then install '
    'again.';

/// What [refuseReplacingActive] says when an install would write [filename]
/// over a file the active [model] reads.
String activeFileRefusal(String filename, ModelSpec model) {
  final kind = _kindOf(model);
  final uninstall = _uninstallCall(filename, model);
  return 'This install would write $filename over the file the active $kind '
      'model ${model.name} reads, and checks it only afterwards. Uninstall '
      'that model first ($uninstall), or install under another file name.';
}

/// Refuses an uninstall of [filenames] (`uninstallModel`'s record, or every
/// member of a directory model) when the active embedding, speech-to-text or
/// text-to-speech model reads one of them: `uninstallModel` closes and
/// clears only the inference model, and would leave that one live on a file
/// that is gone. The active inference model is not refused: the uninstall
/// closes it and clears its identity, as documented.
void refuseRemovingActive(Iterable<String> filenames, List<ModelSpec> active) {
  final names = filenames.toSet();
  for (final model in active) {
    if (model.type == ModelManagementType.inference) continue;
    for (final file in model.files) {
      if (!names.contains(file.filename)) continue;
      throw StateError(activeFileRemovalRefusal(file.filename, model));
    }
  }
}

/// Refuses, as [refuseRemovingActive] does, an uninstall of [filename] that
/// the active [model] would be left without, found otherwise than by its
/// own file names (an alias of its files, a copy it shares).
/// [reads] is the model's own file that shares [filename]'s data, which the
/// refusal's call names.
Never refuseRemovingFor(
  String filename,
  ModelSpec model, {
  required String reads,
}) => throw StateError(activeFileRemovalRefusal(filename, model, reads: reads));

/// What [refuseRemovingActive] says when `uninstallModel` would delete
/// [filename], which the active [model] reads.
@visibleForTesting
String activeFileRemovalRefusal(
  String filename,
  ModelSpec model, {
  String? reads,
}) {
  final kind = _kindOf(model);
  final uninstall = _uninstallCall(reads ?? filename, model);
  return 'FlutterEdgeAi.uninstallModel would delete $filename, which the '
      'active $kind model ${model.name} reads; nothing was removed. Uninstall '
      'that model instead ($uninstall).';
}

/// The kind of [model], as the refusals name it.
String _kindOf(ModelSpec model) => switch (model.type) {
  ModelManagementType.inference => 'inference',
  ModelManagementType.embedding => 'embedding',
  ModelManagementType.stt => 'speech-to-text',
  ModelManagementType.tts => 'text-to-speech',
  ModelManagementType.decision => 'decision',
  ModelManagementType.custom => 'custom',
  ModelManagementType.imageGen => 'image generation',
};

/// The call that uninstalls the active [model] reading [filename]: for an
/// inference model the file itself (its main file or its LoRA:
/// `uninstallModel` takes either record, and clears the active model that
/// reads it) or a directory model's name, quoted as a Dart string.
String _uninstallCall(String filename, ModelSpec model) => switch (model.type) {
  ModelManagementType.inference =>
    "FlutterEdgeAi.uninstallModel("
        "'${_dartQuoted(filename.contains('/') ? model.name : filename)}')",
  ModelManagementType.embedding => 'FlutterEdgeAi.uninstallEmbedder()',
  ModelManagementType.stt => 'FlutterEdgeAi.uninstallStt()',
  ModelManagementType.tts => 'FlutterEdgeAi.uninstallTts()',
  ModelManagementType.decision => 'FlutterEdgeAi.uninstallDecisionModel()',
  ModelManagementType.custom => 'FlutterEdgeAi.uninstallCustomModel(name)',
  ModelManagementType.imageGen => 'FlutterEdgeAi.uninstallImageGenerator()',
};

String _dartQuoted(String text) =>
    text.replaceAll(r'\', r'\\').replaceAll("'", r"\'");

/// Checks the files of [spec] against [expected] (by file name), before the
/// spec is made active: on every install, files installed earlier included,
/// so an install that stopped before its check proves nothing to the next
/// one. On the web, where the browser keeps the files, nothing is checked.
///
/// Throws [ModelValidationException] for a file of another size, or one core
/// has no copy of, after deleting the file and its record — the next install
/// downloads it again — unless one of the [active] models (of any kind, read
/// before the install) reads it: that file is left as it is. A file the app
/// owns (`fromFile`, `fromBundled`) is never deleted: only its record goes.
Future<void> verifyInstalledFiles(
  ModelSpec spec,
  Map<String, FileExpectation> expected, {
  required List<ModelSpec> active,
}) async {
  if (kIsWeb || expected.values.every((e) => e.isEmpty)) return;
  final manager = FlutterEdgeAiPlugin.instance.modelManager;
  final registry = ServiceRegistry.instance;
  await checkInstalledFiles(
    spec,
    expected,
    paths: await manager.getModelFilePaths(spec),
    fileSystem: registry.fileSystemService,
    keep: {
      for (final model in active)
        for (final f in model.files) f.filename: model,
    },
    // The record first: a file the system will not let go of yet (Windows
    // keeps a file open by another process) is then an orphan the next
    // install writes over, never a record that skips its download.
    forget: (file, path) async {
      await registry.modelRepository.deleteModel(file.filename);
      if (path != null && await registry.fileSystemService.fileExists(path)) {
        await registry.fileSystemService.deleteFile(path);
      }
    },
  );
}

/// [verifyInstalledFiles] over given [paths] (core's paths by `prefsKey`,
/// null when core reports the spec not installed). [forget] deletes a file
/// with its record, unless [keep] names it (file name to the active model
/// that reads it); for a file the app owns (a `FileSource` or
/// `BundledSource`) it gets no path, and deletes the record only.
@visibleForTesting
Future<void> checkInstalledFiles(
  ModelSpec spec,
  Map<String, FileExpectation> expected, {
  required Map<String, String>? paths,
  required FileSystemService fileSystem,
  required Future<void> Function(ModelFile file, String? path) forget,
  Map<String, ModelSpec> keep = const {},
}) async {
  final names = {for (final file in spec.files) file.filename};
  for (final MapEntry(key: name, value: expectation) in expected.entries) {
    if (!expectation.isEmpty && !names.contains(name)) {
      throw StateError('$name is expected, but ${spec.name} has no such file');
    }
  }

  /// Deletes [file] unless [keep] names it, and says what became of it and
  /// the way out. A delete that fails is named, never thrown in place of the
  /// check's error.
  Future<(String, Object?)> drop(ModelFile file, String? path) async {
    if (keep[file.filename] case final model?) {
      return (activeFileKept(file.filename, model), null);
    }
    // The app's own file (picked, or bundled with it) is never core's to
    // delete: only its record goes.
    final appOwns = file.source is FileSource || file.source is BundledSource;
    try {
      await forget(file, appOwns ? null : path);
      return (
        appOwns
            ? "Its record was deleted; the app's own file was left as it is."
            : 'The file and its record were deleted; the next install '
                  'downloads it again.',
        null,
      );
    } catch (e) {
      // The record goes first: when it is gone the next install downloads
      // over the file; when it is not, only an uninstall of that record (not
      // of the active model, which is another one) clears it.
      final name = _dartQuoted(file.filename);
      return (
        'Deleting it failed ($e). If '
            "FlutterEdgeAi.isModelInstalled('$name') is still true, run "
            "FlutterEdgeAi.uninstallModel('$name') before installing again; "
            'if not, the next install downloads over it.',
        e,
      );
    }
  }

  for (final file in spec.files) {
    final expectation = expected[file.filename];
    if (expectation == null || expectation.isEmpty) continue;
    final path = paths?[file.prefsKey];
    if (path == null || !await fileSystem.fileExists(path)) {
      final (what, failure) = await drop(file, path);
      throw ModelValidationException.mismatch(
        '${file.filename}: the install finished, but core has no file for it '
        'to check. $what',
        filePath: path,
        expectedSize: expectation.size,
        cause: failure,
      );
    }
    final size = await fileSystem.getFileSize(path);
    if (expectation.size case final want? when size != want) {
      final (what, failure) = await drop(file, path);
      throw ModelValidationException.mismatch(
        '${file.filename} is $size bytes, $want expected. $what',
        filePath: path,
        actualSize: size,
        expectedSize: want,
        cause: failure,
      );
    }
  }
}

/// A catalog variant that cannot be installed here is refused before
/// anything downloads. [UnsupportedError]: one its package runs on no
/// backend in this runtime (`backendsHere` empty), or one with no file that
/// is not a built-in model (`ModelFileType.builtIn`, which the operating
/// system provides). [ArgumentError]: a built-in model that lists files
/// (nothing would install them), or files that break the catalog's rules (a
/// name listed twice, case aside; a revision that is not a commit, a size
/// that is not positive, a sha256 that is not 64 hex digits, an install name
/// that is not a portable file name).
void checkCatalogVariant(CatalogVariant variant) {
  if (variant.backendsHere.isEmpty) {
    throw UnsupportedError(
      '${variant.id} does not run here: ${variant.catalogName} runs it on no '
      'backend in this runtime. Pick another variant, for example with '
      'CatalogModel.variantFor',
    );
  }
  final builtIn =
      variant is InferenceVariant && variant.fileType == ModelFileType.builtIn;
  if (variant.files.isEmpty && !builtIn) {
    throw UnsupportedError(
      '${variant.id} lists no file, and only a built-in model '
      '(ModelFileType.builtIn) installs without one',
    );
  }
  // The operating system provides a built-in model: files it listed would
  // be neither downloaded nor checked.
  if (builtIn && variant.files.isNotEmpty) {
    throw ArgumentError(
      '${variant.id} is a built-in model (ModelFileType.builtIn) and lists '
      '${variant.files.length} file(s), which nothing would install '
      '(${variant.catalogName})',
    );
  }
  // One name per file: names that differ only by case are one file on macOS
  // and Windows.
  final names = <String>{};
  for (final file in variant.files) {
    if (!names.add(file.installFilename.toLowerCase())) {
      throw ArgumentError(
        '${variant.id} lists ${file.installFilename} twice (names that differ '
        'only by case are one file on macOS and Windows) '
        '(${variant.catalogName})',
      );
    }
  }
  for (final file in variant.files) {
    final problem = switch (file) {
      _ when !_commit.hasMatch(file.revision) =>
        'revision ${file.revision} is not a 40-hex commit',
      _ when file.sizeBytes <= 0 => 'size ${file.sizeBytes} is not positive',
      _ when !_sha256Hex.hasMatch(file.sha256) =>
        'sha256 ${file.sha256} is not 64 hex digits',
      _ => null,
    };
    if (problem != null) {
      throw ArgumentError(
        '${variant.id}: ${file.path}: $problem (${variant.catalogName})',
      );
    }
    FileNameUtils.validatePortableFileNameSegment(file.installFilename);
  }
}
