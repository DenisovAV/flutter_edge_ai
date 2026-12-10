import 'dart:convert';

import 'package:flutter_edge_ai/engine.dart'
    show
        HuggingFaceResolver,
        ModelFileType,
        ModelManagementType,
        ModelRuntimeDefaults,
        PreferredBackend,
        ResolvedHfFile,
        ResolvedHfModel,
        sanitizeHfDirName;

import 'hf/hf_fetch_types.dart';
import 'android_gpu_family.dart';
import 'onnx_execution_providers.dart' show onnxWebGpuOffReason;
import 'hf/hf_fetch_web.dart' if (dart.library.io) 'hf/hf_fetch_io.dart';

/// [HuggingFaceResolver] for ONNX (ORT-GenAI) models.
///
/// An ORT-GenAI model is a DIRECTORY — `genai_config.json` + `model.onnx`
/// (+ `model.onnx_data` for external weights) + tokenizer files — and a repo
/// usually ships several execution-provider (EP) variants, one per subfolder
/// (`cpu_and_mobile/…`, `cuda/…`, …). On NATIVE this resolver lists the repo
/// via the Hugging Face tree API, picks one EP folder, and returns every file
/// in it as a directory [ResolvedHfModel] (`files` + `directoryName`) — core's
/// directory-install path then downloads them into a per-model subdirectory.
///
/// On WEB, ONNX generation is fileless (Transformers.js owns the repo id and
/// caches it itself), so this returns a single-file/`files == null` model whose
/// `NetworkSource` URL maps to the repo id — the existing web install path
/// handles it, no filesystem needed.
///
/// EP selection: pass [variant] (the exact folder, e.g.
/// `cpu_and_mobile/cpu-int4-…`) to pin one. Otherwise the folder follows the
/// `preferredBackend` given to [resolve]:
/// - `gpu` on macOS, whose bundled ONNX Runtime runs the WebGPU execution
///   provider ([onnxWebGpuOffReason]): a WebGPU folder (`*webgpu*`), else a
///   generic GPU folder (`gpu/…`) not built for CUDA, DirectML, TensorRT,
///   ROCm, CoreML, QNN or OpenVINO, else the CPU folder, with a note that a
///   GPU load tries that export on WebGPU.
/// - `gpu` elsewhere (Android: WebGPU off until a GPU is measured; Linux,
///   Windows, iOS: no GPU provider), `cpu`,
///   `npu` (no NPU provider bundled) or none: a CPU/mobile folder.
///
/// With no such folder, the sole/first variant. A folder built for a provider
/// no build of this package uses (CUDA, DirectML, …) is only taken when it is
/// all there is or is pinned, and the notes say it may not load.
///
/// The backend comes from `installModel(…).fromHuggingFace(repo,
/// preferredBackend: …)` (core 2.9.0). The resolution reports the backend the
/// installed folder is built for in `runtime.preferredBackend` (gpu, cpu, or
/// none for a foreign provider's export or an unlabeled folder), and a hint it could not honour —
/// no provider on the host, no folder for it, a pinned [variant] — is said
/// in the notes.
///
/// Auto-registered from `OnnxEngine` (which implements
/// `HuggingFaceResolverSource`), so registering the engine is enough; pass an
/// explicit `OnnxHuggingFaceResolver(variant: …)` to
/// `FlutterEdgeAi.initialize(huggingFaceResolvers: [...])` only to override.
class OnnxHuggingFaceResolver implements HuggingFaceResolver {
  /// [variant] pins an exact EP subfolder (skips the backend heuristic).
  /// [revision] is the repo revision to pin (default `main`). [fetch] is a
  /// test/app seam for the HTTP GET; null uses the platform default (`dart:io`
  /// [HttpClient] natively, the browser's `fetch` on web).
  const OnnxHuggingFaceResolver({
    String? variant,
    String revision = 'main',
    HfFetch? fetch,
  }) : _variant = variant,
       _revision = revision,
       _fetch = fetch;

  final String? _variant;
  final String _revision;
  final HfFetch? _fetch;

  /// Single-page tree-listing budget. A response at this size is treated as
  /// possibly-truncated and refused (see [resolve]) — full pagination is a
  /// follow-up.
  static const _treeLimit = 1000;

  @override
  String get name => 'onnx-huggingface';

  @override
  int get priority => 0;

  /// Resolves language models only (`installModel(...).fromHuggingFace`).
  @override
  ModelManagementType get type => ModelManagementType.inference;

  @override
  bool canResolve(String repo, {ModelFileType? fileType}) =>
      fileType == ModelFileType.onnx;

  @override
  Future<ResolvedHfModel> resolve(
    String repo, {
    String? token,
    String? platform,
    PreferredBackend? preferredBackend,
  }) async {
    if (repo.trim().isEmpty) {
      throw ArgumentError.value(repo, 'repo', 'must be a non-empty "org/name"');
    }

    // WEB: ONNX generation is fileless (Transformers.js resolves + caches the
    // repo from its id). Return a files==null model whose NetworkSource URL maps
    // to the repo id (see transformers_repo_id.dart); the web install path uses
    // it directly, and no directory download is attempted (there is no FS).
    if (platform == 'web') {
      // Transformers.js picks its own files; the hint is carried as the
      // backend to load on (cpu: WebAssembly, gpu: WebGPU first). There is no
      // NPU on the web, which the notes say.
      final webBackend = preferredBackend == PreferredBackend.npu
          ? null
          : preferredBackend;
      return ResolvedHfModel(
        file: repo.split('/').last,
        url: 'https://huggingface.co/$repo',
        fileType: ModelFileType.onnx,
        runtime: ModelRuntimeDefaults(preferredBackend: webBackend),
        notes: [
          if (preferredBackend == PreferredBackend.npu)
            'preferredBackend npu was asked, but the web arm has no NPU: '
                'Transformers.js runs on WebGPU or WebAssembly.',
        ],
      );
    }

    final fetch = _fetch ?? defaultHfFetch;
    final headers = <String, String>{
      if (token != null && token.isNotEmpty) 'Authorization': 'Bearer $token',
    };

    // List the repo's file tree (recursive; one page is enough for the handful
    // of files an ORT-GenAI model ships — limit guards a many-variant repo).
    final treeUrl = Uri.parse(
      'https://huggingface.co/api/models/$repo/tree/$_revision'
      '?recursive=true&limit=$_treeLimit',
    );
    final String body;
    try {
      body = await fetch(treeUrl, headers);
    } on HfFetchException catch (e) {
      if (e.statusCode == 404) {
        throw StateError(
          'Hugging Face repo "$repo" (revision "$_revision") was not found, or '
          'its file tree is not accessible${token == null ? " — a gated repo "
                    "needs a token" : ""}.',
        );
      }
      rethrow;
    }

    final decoded = jsonDecode(body);
    if (decoded is! List) {
      throw StateError(
        'Unexpected Hugging Face tree response for "$repo" — expected a JSON '
        'array, got ${decoded.runtimeType}. The repo/revision may be wrong or '
        'the request was rate-limited/redirected to an error page.',
      );
    }
    // A full page means the listing may be TRUNCATED. `HfFetch` returns only the
    // body, so HF's pagination-continuation header is invisible here — refuse
    // rather than silently install an incomplete directory (a dropped
    // `model.onnx_data` past the cutoff would install "successfully" then fail
    // to load). Full pagination is a follow-up; pin the variant folder to avoid.
    if (decoded.length >= _treeLimit) {
      throw StateError(
        'Hugging Face repo "$repo" returned $_treeLimit or more tree entries; '
        'the resolver lists the whole repo in one page and does not paginate '
        'yet, so a complete model directory cannot be guaranteed for a repo this '
        'large (pinning a variant does not shrink the listing). Install it from '
        'a local directory with fromFile(genai_config.json) instead.',
      );
    }
    // Keep file entries, skip directories. A `type == 'file'` entry whose
    // `path` is missing/non-string is a MALFORMED listing, not a directory —
    // surface it loudly rather than silently dropping what might be a required
    // model file (a silent drop installs an incomplete directory that only
    // fails later inside OgaCreateModel).
    final filePaths = <String>[];
    for (final e in decoded) {
      if (e is! Map || e['type'] != 'file') continue;
      final path = e['path'];
      if (path is! String) {
        throw StateError(
          'Malformed Hugging Face tree entry for "$repo": a file entry has no '
          'string "path" ($e). The listing is corrupt; refusing to install a '
          'possibly incomplete model directory.',
        );
      }
      filePaths.add(path);
    }

    // Folders that contain a genai_config.json — the ORT-GenAI signal. '' means
    // the repo root. Sorted so the tie-break in [_pickFolder] is deterministic
    // (the HF tree order is not).
    const marker = 'genai_config.json';
    final configFolders = <String>[
      for (final p in filePaths)
        if (p == marker)
          ''
        else if (p.endsWith('/$marker'))
          p.substring(0, p.length - marker.length - 1),
    ].toSet().toList()..sort();
    if (configFolders.isEmpty) {
      throw StateError(
        'Hugging Face repo "$repo" has no genai_config.json — it is not an '
        'ORT-GenAI model directory. Install a repo that ships an ORT-GenAI '
        'export (genai_config.json + model.onnx + tokenizer).',
      );
    }

    final folder = _pickFolder(
      configFolders,
      repo: repo,
      platform: platform,
      preferredBackend: preferredBackend,
    );
    final prefix = folder.isEmpty ? '' : '$folder/';

    // The chosen folder's DIRECT children (ORT-GenAI folders are flat), sorted
    // for a deterministic file order.
    final members = <String>[
      for (final p in filePaths)
        if (p.startsWith(prefix) && !p.substring(prefix.length).contains('/'))
          p,
    ]..sort();

    // A genai_config.json alone is not a loadable model — require a `.onnx`
    // graph. This checks the graph file is PRESENT; it does NOT parse
    // genai_config to verify every weight it references (external `.onnx_data`,
    // tokenizer aux) is in the folder, so a mis-export can still fail inside
    // OgaCreateModel. It catches the common incomplete case: config + tokenizer,
    // no `.onnx` at all. (`.onnx_data` ends in `.onnx_data`, not `.onnx`, so an
    // external-data blob without its graph does not satisfy this.)
    if (!members.any((p) => p.endsWith('.onnx'))) {
      throw StateError(
        'The ORT-GenAI directory '
        '"${folder.isEmpty ? "(repo root)" : folder}" in "$repo" has a '
        'genai_config.json but no .onnx model file — it cannot load. The repo '
        'is likely an incomplete export.',
      );
    }

    String urlFor(String path) {
      final encoded = path.split('/').map(Uri.encodeComponent).join('/');
      return 'https://huggingface.co/$repo/resolve/$_revision/$encoded';
    }

    final files = <ResolvedHfFile>[
      for (final p in members)
        ResolvedHfFile(name: p.substring(prefix.length), url: urlFor(p)),
    ];

    // Base the EP note on the folder actually PICKED, not on the request: the
    // fallbacks in [_pickFolder] and an explicit `variant:` can land anywhere.
    final folderName = folder.isEmpty ? '(repo root)' : folder;
    // The backend the installed folder is built for, from its label: a WebGPU
    // or generic GPU export → gpu, a CPU/mobile one → cpu. None for an export
    // for a provider no build uses, or an unlabeled folder (the repo root
    // included): its genai_config.json decides, and reporting cpu would make
    // a load on the reported backend clear the providers it names.
    final PreferredBackend? folderBackend = _looksForeignProvider(folder)
        ? null
        : _looksWebGpuOrGpu(folder)
        ? PreferredBackend.gpu
        : _looksCpu(folder)
        ? PreferredBackend.cpu
        : null;
    final hintNote = _hintNote(
      preferredBackend,
      folderBackend,
      platform: platform,
      folderName: folderName,
      pinned: _variant != null,
    );
    final notes = <String>[
      'Resolved ORT-GenAI directory "$folderName" (${files.length} files).',
      ?hintNote,
      if (_looksForeignProvider(folder))
        'Selected "$folder", an export for an execution provider no build of '
            'flutter_edge_ai_onnx uses (it runs CPU everywhere and WebGPU on '
            'macOS arm64) — it may fail to load. Install a '
            'CPU/mobile or WebGPU variant: fromHuggingFace(repo, '
            'preferredBackend: …) or OnnxHuggingFaceResolver(variant: …).'
      else if (_looksWebGpuOrGpu(folder) && _webGpuOff(platform) == null)
        'Installed the GPU variant "$folder": load it with preferredBackend '
            'gpu to run it on the WebGPU execution provider.'
      else if (_looksWebGpuOrGpu(folder))
        'Selected the GPU variant "$folder", but ${_webGpuOff(platform)} '
            '— it may fail to load. Install a CPU/mobile variant instead.'
      else if (folderBackend == PreferredBackend.cpu)
        'Installed the CPU execution-provider variant "$folderName".'
      else
        'Installed "$folderName", whose name says no execution provider: its '
            'genai_config.json decides which one it loads on.',
    ];

    return ResolvedHfModel(
      file: marker, // the primary the engine loads from
      // Reuse the primary's URL from [files] so it can never desync from the
      // matching ResolvedHfFile.url.
      url: files.firstWhere((f) => f.name == marker).url,
      fileType: ModelFileType.onnx,
      files: files,
      directoryName: sanitizeHfDirName(
        repo,
        variant: folder.isEmpty ? null : folder,
      ),
      runtime: ModelRuntimeDefaults(preferredBackend: folderBackend),
      notes: List.unmodifiable(notes),
    );
  }

  /// Why the [hint] (`fromHuggingFace(repo, preferredBackend:)`) was not
  /// honoured, when the installed folder is not built for it; null when it
  /// was, or there was none.
  static String? _hintNote(
    PreferredBackend? hint,
    PreferredBackend? installed, {
    required String? platform,
    required String folderName,
    required bool pinned,
  }) {
    if (hint == null || hint == installed) return null;
    final why = pinned
        ? 'the pinned variant wins'
        : switch (hint) {
            PreferredBackend.npu =>
              'flutter_edge_ai_onnx bundles no NPU execution provider',
            PreferredBackend.gpu when _webGpuOff(platform) != null =>
              _webGpuOff(platform)!,
            PreferredBackend.gpu =>
              'the repo has no WebGPU or generic GPU variant (a GPU load '
                  'tries this export on WebGPU; InferenceModel.activeBackend '
                  'names what ran)',
            PreferredBackend.cpu => 'the repo has no CPU/mobile variant',
          };
    return 'preferredBackend ${hint.name} was asked, but $why; installed '
        '"$folderName"'
        '${installed == null ? '' : ' (${installed.name})'}.';
  }

  /// Picks the EP folder among [folders] (each a path that holds a
  /// genai_config.json). An explicit [variant] wins; otherwise see the class
  /// doc: a GPU folder for `gpu` where WebGPU is bundled, else a CPU/mobile
  /// one, falling back to the sole/first variant.
  String _pickFolder(
    List<String> folders, {
    required String repo,
    required String? platform,
    required PreferredBackend? preferredBackend,
  }) {
    if (_variant != null) {
      if (!folders.contains(_variant)) {
        throw ArgumentError.value(
          _variant,
          'variant',
          'has no genai_config.json in "$repo" (available: '
              '${folders.map((f) => f.isEmpty ? "(root)" : f).join(", ")})',
        );
      }
      return _variant;
    }
    if (folders.length == 1) return folders.first;
    // [folders] is sorted, so every branch below is deterministic.
    // Android has WebGPU built in but off until a GPU is measured; an
    // install cannot tell which GPU will load it, so it takes the CPU folder.
    if (preferredBackend == PreferredBackend.gpu &&
        _webGpuOff(platform) == null) {
      final usable = folders.where((f) => !_looksForeignProvider(f));
      final webGpu = usable.where(_webGpuRe.hasMatch);
      if (webGpu.isNotEmpty) return webGpu.first;
      final gpu = usable.where(_gpuRe.hasMatch);
      if (gpu.isNotEmpty) return gpu.first;
    }
    // A folder for a provider no build bundles is never auto-picked over a
    // CPU/mobile one.
    final cpu = folders
        .where((f) => _looksCpu(f) && !_looksForeignProvider(f))
        .toList();
    return cpu.isNotEmpty ? cpu.first : folders.first;
  }

  // Labels are matched as words of a folder path: after `/`, `_`, `-`, `.`
  // or the start, and before one of those, a digit (`cuda12`) or the end —
  // so `input` is not `npu`.
  static final _cpuRe = RegExp(
    r'(^|[/_.-])(cpu|mobile)([/_.\-\d]|$)',
    caseSensitive: false,
  );
  static bool _looksCpu(String folder) => _cpuRe.hasMatch(folder);

  static final _webGpuRe = RegExp(
    r'(^|[/_.-])web[_.-]?gpu([/_.\-\d]|$)',
    caseSensitive: false,
  );
  static final _gpuRe = RegExp(
    r'(^|[/_.-])(web[_.-]?)?gpu([/_.\-\d]|$)',
    caseSensitive: false,
  );
  static bool _looksWebGpuOrGpu(String folder) => _gpuRe.hasMatch(folder);

  // Exports for execution providers no build of this package uses: auto
  // selection never takes them over a usable folder, and the notes flag them.
  static final _foreignProviderRe = RegExp(
    r'(^|[/_.-])(cuda|dml|directml|tensorrt|trt|rocm|coreml|npu|qnn|openvino)'
    r'([/_.\-\d]|$)',
    caseSensitive: false,
  );
  static bool _looksForeignProvider(String folder) =>
      _foreignProviderRe.hasMatch(folder);
}

/// Whether WebGPU is off for an install on [platform], by the rule the engine
/// loads by: on Android, for this device's GPU family.
String? _webGpuOff(String? platform) => onnxWebGpuOffReason(
  platform,
  androidGpuFamily: platform == 'android' ? androidGpuFamily() : null,
);
