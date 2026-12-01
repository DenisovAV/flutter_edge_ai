import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter_edge_ai/src/utils/edge_ai_log.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:flutter_edge_ai/src/domain/web_storage_mode.dart';
import 'package:flutter_edge_ai/src/services/download_service.dart';
import 'package:flutter_edge_ai/src/services/remote_size_probe.dart';
import 'package:flutter_edge_ai/src/services/file_system_service.dart';
import 'package:flutter_edge_ai/src/services/asset_loader.dart';
import 'package:flutter_edge_ai/src/services/model_repository.dart';
import 'package:flutter_edge_ai/src/services/protected_files_registry.dart';
import 'package:flutter_edge_ai/src/handlers/source_handler.dart';
import 'package:flutter_edge_ai/src/handlers/network_source_handler.dart';
import 'package:flutter_edge_ai/src/handlers/web_network_source_handler_stub.dart'
    if (dart.library.js_interop) 'package:flutter_edge_ai/src/handlers/web_network_source_handler.dart';
import 'package:flutter_edge_ai/src/handlers/asset_source_handler.dart';
import 'package:flutter_edge_ai/src/handlers/web_asset_source_handler_stub.dart'
    if (dart.library.js_interop) 'package:flutter_edge_ai/src/handlers/web_asset_source_handler.dart';
import 'package:flutter_edge_ai/src/handlers/bundled_source_handler.dart';
import 'package:flutter_edge_ai/src/handlers/file_source_handler.dart';
import 'package:flutter_edge_ai/src/handlers/web_bundled_source_handler_stub.dart'
    if (dart.library.js_interop) 'package:flutter_edge_ai/src/handlers/web_bundled_source_handler.dart';
import 'package:flutter_edge_ai/src/handlers/web_file_source_handler_stub.dart'
    if (dart.library.js_interop) 'package:flutter_edge_ai/src/handlers/web_file_source_handler.dart';
import 'package:flutter_edge_ai/src/handlers/source_handler_registry.dart';
import 'package:flutter_edge_ai/src/infrastructure/platform_file_system_service.dart'
    if (dart.library.js_interop) 'package:flutter_edge_ai/src/infrastructure/platform_file_system_service_stub.dart';
import 'package:flutter_edge_ai/src/infrastructure/web_file_system_service.dart';
import 'package:flutter_edge_ai/src/infrastructure/flutter_asset_loader_stub.dart'
    if (dart.library.io) 'package:flutter_edge_ai/src/infrastructure/flutter_asset_loader.dart';
import 'package:flutter_edge_ai/src/infrastructure/shared_preferences_model_repository.dart';
import 'package:flutter_edge_ai/src/infrastructure/in_memory_model_repository.dart';
import 'package:flutter_edge_ai/src/di/download_hub/configure_download_updates_stream_mobile.dart'
    if (dart.library.js_interop) 'package:flutter_edge_ai/src/di/download_hub/configure_download_updates_stream_stub.dart'
    as download_hub;
import 'package:flutter_edge_ai/src/infrastructure/web_download_service_stub.dart'
    if (dart.library.js_interop) 'package:flutter_edge_ai/src/infrastructure/web_download_service.dart';
import 'package:flutter_edge_ai/src/infrastructure/web_js_interop_stub.dart'
    if (dart.library.js_interop) 'package:flutter_edge_ai/src/infrastructure/web_js_interop.dart';
import 'platform/mobile_service_factory.dart'
    if (dart.library.js_interop) 'platform/web_service_factory.dart'
    as platform;
import 'package:flutter_edge_ai/src/infrastructure/shared_preferences_protected_registry.dart';
import 'package:flutter_edge_ai/src/infrastructure/bookkept_model_repository.dart';
import 'package:flutter_edge_ai/src/infrastructure/shared_preferences_active_identity_persistence.dart';
import 'package:flutter_edge_ai/src/infrastructure/shared_preferences_copy_release_journal.dart';
import 'package:flutter_edge_ai/src/infrastructure/shared_preferences_install_state_store.dart';
import 'package:flutter_edge_ai/src/model_management/active_embedding_identity.dart';
import 'package:flutter_edge_ai/src/model_management/install_storage.dart';
import 'package:flutter_edge_ai/src/model_management/storage/active_identity_persistence.dart';
import 'package:flutter_edge_ai/src/model_management/storage/artifacts.dart';
import 'package:flutter_edge_ai/src/model_management/storage/copy_release_journal.dart';
import 'package:flutter_edge_ai/src/model_management/storage/install_state_store.dart';
import 'package:flutter_edge_ai/src/model_management/storage/v2_root.dart';

/// Dependency Injection Container for managing service lifecycle
///
/// Features:
/// - Singleton pattern - one instance per application
/// - Platform-aware service selection (web vs mobile)
/// - Lazy initialization of services
/// - Constructor injection for testability
/// - Clear separation of concerns
///
/// Platform Support:
/// - Mobile: Uses dart:io-based services (PlatformFileSystemService, BackgroundDownloaderService)
/// - Web: Uses URL-based services (WebFileSystemService, WebDownloadService)
///
/// Requirements:
/// - Mobile platforms require Flutter bindings to be initialized before ServiceRegistry
///   (BackgroundDownloaderService uses path_provider which requires bindings)
/// - Call `WidgetsFlutterBinding.ensureInitialized()` in main() before using ServiceRegistry
///
/// Usage:
/// ```dart
/// void main() {
///   WidgetsFlutterBinding.ensureInitialized(); // Required for mobile
///   ServiceRegistry.initialize();
///   runApp(MyApp());
/// }
///
/// // Later in your code:
/// final registry = ServiceRegistry.instance;
/// final handlerRegistry = registry.sourceHandlerRegistry;
/// final handler = handlerRegistry.getHandler(source);
/// await handler.install(source);
/// ```
class ServiceRegistry {
  static ServiceRegistry? _instance;

  // Infrastructure services (singletons)
  late final FileSystemService _fileSystemService;
  late final AssetLoader _assetLoader;
  late final DownloadService _downloadService;
  late final ModelRepository _modelRepository;
  late final ProtectedFilesRegistry _protectedFilesRegistry;
  late final InstallStorage _installStorage;
  late final ActiveIdentityPersistence _activeIdentities;
  late final ActiveEmbeddingIdentityPersistence
  _activeEmbeddingIdentityPersistence;
  late final CopyReleaseJournal _copyReleaseJournal;

  // Handlers (created once with dependencies)
  late final SourceHandler
  _networkHandler; // Platform-specific (NetworkSourceHandler or WebNetworkSourceHandler)
  late final SourceHandler _assetHandler;
  late final SourceHandler _bundledHandler; // Changed from BundledSourceHandler
  late final SourceHandler _fileHandler; // Changed from FileSourceHandler

  // Handler registry
  late final SourceHandlerRegistry _sourceHandlerRegistry;

  // Optional configuration
  final String? huggingFaceToken;
  final int maxDownloadRetries;
  final WebStorageMode webStorageMode;

  /// Check if streaming storage mode is enabled (OPFS)
  bool get useStreamingStorage => webStorageMode == WebStorageMode.streaming;

  /// Creates the default FileSystemService based on platform
  ///
  /// - Web: WebFileSystemService (URL-based storage)
  /// - Mobile: PlatformFileSystemService (dart:io file system)
  static FileSystemService _createDefaultFileSystemService() {
    if (kIsWeb) {
      return WebFileSystemService();
    } else {
      return PlatformFileSystemService();
    }
  }

  /// Creates the default DownloadService based on platform
  ///
  /// - Web: WebDownloadService (URL registration + authenticated fetch)
  /// - Mobile: BackgroundDownloaderService (actual file downloads)
  ///
  /// Both factories have identical signatures for platform-independent calling.
  static DownloadService _createDefaultDownloadService(
    FileSystemService fileSystem,
    WebStorageMode webStorageMode,
    SharedPreferences prefs,
  ) {
    // Conditional import selects the right factory at compile time
    // Both factories accept same parameters via interfaces
    return platform.createDownloadService(fileSystem, webStorageMode, prefs);
  }

  /// Creates the appropriate AssetSourceHandler based on platform
  ///
  /// - Web: WebAssetSourceHandler (URL registration with caching)
  /// - Mobile: AssetSourceHandler (file copying with LargeFileHandler)
  static SourceHandler _createAssetSourceHandler(
    FileSystemService fileSystem,
    AssetLoader assetLoader,
    ModelRepository repository,
    DownloadService downloadService,
  ) {
    if (kIsWeb) {
      // Web: Use WebAssetSourceHandler with caching
      final webDownload = downloadService as WebDownloadService;
      return WebAssetSourceHandler(
        fileSystem: fileSystem as WebFileSystemService,
        repository: repository,
        cacheService: webDownload.cacheService,
      );
    } else {
      // Mobile: Use AssetSourceHandler with file copying
      return AssetSourceHandler(
        assetLoader: assetLoader,
        fileSystem: fileSystem,
        repository: repository,
      );
    }
  }

  /// Creates the appropriate BundledSourceHandler based on platform
  ///
  /// - Web: WebBundledSourceHandler (URL registration with caching)
  /// - Mobile: BundledSourceHandler (native bundle path)
  static SourceHandler _createBundledSourceHandler(
    FileSystemService fileSystem,
    ModelRepository repository,
    DownloadService downloadService,
  ) {
    if (kIsWeb) {
      // Web: Use WebBundledSourceHandler with caching
      final webDownload = downloadService as WebDownloadService;
      return WebBundledSourceHandler(
        fileSystem: fileSystem as WebFileSystemService,
        repository: repository,
        cacheService: webDownload.cacheService,
        jsInterop: WebJsInterop(),
      );
    } else {
      // Mobile: Use BundledSourceHandler
      return BundledSourceHandler(
        fileSystem: fileSystem,
        repository: repository,
      );
    }
  }

  /// Creates the appropriate NetworkSourceHandler based on platform
  ///
  /// - Web: WebNetworkSourceHandler (with conditional metadata saving based on cache)
  /// - Mobile: NetworkSourceHandler (always saves metadata, files persist on disk)
  static SourceHandler _createNetworkSourceHandler(
    DownloadService downloadService,
    FileSystemService fileSystem,
    ModelRepository repository,
    String? huggingFaceToken,
    int maxDownloadRetries,
  ) {
    if (kIsWeb) {
      // Web: Use WebNetworkSourceHandler with cache-aware metadata saving
      final webDownload = downloadService as WebDownloadService;
      return WebNetworkSourceHandler(
        downloadService: webDownload,
        repository: repository,
        cacheService: webDownload.cacheService,
        huggingFaceToken: huggingFaceToken,
      );
    } else {
      // Mobile: Use NetworkSourceHandler (always saves metadata)
      return NetworkSourceHandler(
        downloadService: downloadService,
        fileSystem: fileSystem,
        repository: repository,
        huggingFaceToken: huggingFaceToken,
        maxDownloadRetries: maxDownloadRetries,
      );
    }
  }

  /// Creates the appropriate FileSourceHandler based on platform
  ///
  /// - Web: WebFileSourceHandler (URL validation and registration)
  /// - Mobile: FileSourceHandler (external file registration)
  static SourceHandler _createFileSourceHandler(
    FileSystemService fileSystem,
    ProtectedFilesRegistry protectedFiles,
    ModelRepository repository,
  ) {
    if (kIsWeb) {
      // Web: Use WebFileSourceHandler
      // Type-safe cast (validated in constructor)
      final webFs = fileSystem as WebFileSystemService;
      return WebFileSourceHandler(fileSystem: webFs, repository: repository);
    } else {
      // Mobile: Use FileSourceHandler
      return FileSourceHandler(
        fileSystem: fileSystem,
        protectedFiles: protectedFiles,
        repository: repository,
      );
    }
  }

  /// Internal async factory for creating ServiceRegistry
  static Future<ServiceRegistry> _create({
    String? huggingFaceToken,
    int maxDownloadRetries = 10,
    WebStorageMode webStorageMode = WebStorageMode.cacheApi,
    FileSystemService? fileSystemService,
    AssetLoader? assetLoader,
    DownloadService? downloadService,
    ModelRepository? modelRepository,
    ProtectedFilesRegistry? protectedFilesRegistry,
    RemoteSizeProbe? remoteSizeProbe,
    InstallStateStore? installStateStore,
    ActiveIdentityPersistence? activeIdentities,
    ActiveEmbeddingIdentityPersistence? activeEmbeddingIdentityPersistence,
    CopyReleaseJournal? copyReleaseJournal,
    V2Root? v2Root,
    ArtifactBytes? artifactBytes,
  }) async {
    // Initialize file system service first
    final fileSystem = fileSystemService ?? _createDefaultFileSystemService();

    // Validate web platform requirements early
    if (kIsWeb && fileSystem is! WebFileSystemService) {
      throw ArgumentError(
        'Web platform requires WebFileSystemService. '
        'Either provide WebFileSystemService explicitly or use platform defaults.',
      );
    }

    // Initialize SharedPreferences (needed for web caching)
    final prefs = await SharedPreferences.getInstance();

    // Create download service
    final download =
        downloadService ??
        _createDefaultDownloadService(fileSystem, webStorageMode, prefs);

    return ServiceRegistry._(
      huggingFaceToken: huggingFaceToken,
      maxDownloadRetries: maxDownloadRetries,
      webStorageMode: webStorageMode,
      fileSystemService: fileSystem,
      assetLoader: assetLoader,
      downloadService: download,
      modelRepository: modelRepository,
      protectedFilesRegistry: protectedFilesRegistry,
      remoteSizeProbe: remoteSizeProbe ?? platform.createRemoteSizeProbe(),
      installStateStore: installStateStore,
      activeIdentities: activeIdentities,
      activeEmbeddingIdentityPersistence: activeEmbeddingIdentityPersistence,
      copyReleaseJournal: copyReleaseJournal,
      v2Root: v2Root ?? platform.createV2Root(),
      artifactBytes: artifactBytes,
    );
  }

  ServiceRegistry._({
    this.huggingFaceToken,
    this.maxDownloadRetries = 10,
    this.webStorageMode = WebStorageMode.cacheApi,
    required FileSystemService fileSystemService,
    AssetLoader? assetLoader,
    required DownloadService downloadService,
    ModelRepository? modelRepository,
    ProtectedFilesRegistry? protectedFilesRegistry,
    required this.remoteSizeProbe,
    InstallStateStore? installStateStore,
    ActiveIdentityPersistence? activeIdentities,
    ActiveEmbeddingIdentityPersistence? activeEmbeddingIdentityPersistence,
    CopyReleaseJournal? copyReleaseJournal,
    V2Root? v2Root,
    ArtifactBytes? artifactBytes,
  }) {
    // Initialize infrastructure services
    _fileSystemService = fileSystemService;
    _assetLoader = assetLoader ?? FlutterAssetLoader();
    _downloadService = downloadService;

    // Web with cache disabled (none mode): use in-memory repository (ephemeral metadata)
    // Web with cache enabled (cacheApi/streaming): use SharedPreferences (persistent metadata)
    // Mobile: always use SharedPreferences (files persist on disk)
    final records =
        modelRepository ??
        (kIsWeb && webStorageMode == WebStorageMode.none
            ? InMemoryModelRepository()
            : SharedPreferencesModelRepository());

    // Design 5.3: ephemeral records never get persistent manifests. An
    // injected InMemoryModelRepository implies an in-memory store; any other
    // injected repository needs its store named.
    final InstallStateStore store;
    if (installStateStore != null) {
      store = installStateStore;
    } else if (records is InMemoryModelRepository) {
      store = InMemoryInstallStateStore();
    } else if (modelRepository != null) {
      throw ArgumentError.value(
        modelRepository,
        'modelRepository',
        'an injected repository other than InMemoryModelRepository needs an '
            'explicit installStateStore',
      );
    } else {
      store = SharedPreferencesInstallStateStore();
    }
    _installStorage = InstallStorage(
      store: store,
      records: records,
      locator: platform.createArtifactLocator(webStorageMode),
      bytes:
          artifactBytes ??
          platform.createArtifactBytes(
            fileSystemService,
            downloadService,
            v2Root,
          ),
      v2Root: v2Root,
      macHome: platform.macHomeDirectory,
      rebuildLegacyRecords: platform.rebuildsLegacyRecords(),
    );
    _modelRepository = BookkeptModelRepository(records, _installStorage);
    _activeIdentities =
        activeIdentities ?? const SharedPreferencesActiveIdentityPersistence();
    _activeEmbeddingIdentityPersistence =
        activeEmbeddingIdentityPersistence ??
        const SharedPreferencesActiveEmbeddingIdentityPersistence();
    _copyReleaseJournal =
        copyReleaseJournal ?? const SharedPreferencesCopyReleaseJournal();

    _protectedFilesRegistry =
        protectedFilesRegistry ?? SharedPreferencesProtectedRegistry();

    // Initialize handlers with dependencies
    _networkHandler = _createNetworkSourceHandler(
      _downloadService,
      _fileSystemService,
      _modelRepository,
      huggingFaceToken,
      maxDownloadRetries,
    );

    _assetHandler = _createAssetSourceHandler(
      _fileSystemService,
      _assetLoader,
      _modelRepository,
      _downloadService,
    );

    _bundledHandler = _createBundledSourceHandler(
      _fileSystemService,
      _modelRepository,
      _downloadService,
    );

    _fileHandler = _createFileSourceHandler(
      _fileSystemService,
      _protectedFilesRegistry,
      _modelRepository,
    );

    // Initialize handler registry
    _sourceHandlerRegistry = SourceHandlerRegistry(
      handlers: [_networkHandler, _assetHandler, _bundledHandler, _fileHandler],
    );
  }

  /// Gets the singleton instance
  ///
  /// Throws [StateError] if not initialized.
  ///
  /// Must call [FlutterEdgeAi.initialize()] first in main():
  /// ```dart
  /// void main() async {
  ///   WidgetsFlutterBinding.ensureInitialized();
  ///   await FlutterEdgeAi.initialize();
  ///   runApp(MyApp());
  /// }
  /// ```
  static ServiceRegistry get instance {
    if (_instance == null) {
      throw StateError(
        'FlutterEdgeAi not initialized!\n\n'
        'You must call FlutterEdgeAi.initialize() in main() before using the plugin.\n\n'
        'Example:\n'
        '  void main() async {\n'
        '    WidgetsFlutterBinding.ensureInitialized();\n'
        '    await FlutterEdgeAi.initialize();\n'
        '    runApp(MyApp());\n'
        '  }\n\n'
        'For more information, see: https://pub.dev/packages/flutter_edge_ai#initialization',
      );
    }
    return _instance!;
  }

  /// Initializes the singleton instance
  ///
  /// Call this once at app startup, before using [instance].
  /// Multiple calls to initialize() are safe - subsequent calls are ignored.
  ///
  /// Parameters:
  /// - [huggingFaceToken]: Optional HuggingFace API token for authenticated downloads
  /// - [maxDownloadRetries]: Maximum retry attempts for transient errors (default: 10)
  ///   Note: Auth errors (401/403/404) fail after 1 attempt regardless
  /// - [webStorageMode]: Storage mode for web platform (default: WebStorageMode.cacheApi)
  ///   Note: This parameter only affects web platform, ignored on mobile
  /// - [downloadUpdatesStream]: Optional host download hub (mobile only).
  ///   Events must be `background_downloader` [TaskUpdate] values. Ignored on
  ///   web. Non-broadcast streams are wrapped internally.
  /// - Services can be overridden for testing (dependency injection)
  ///
  /// Note: This is async because web platform requires SharedPreferences initialization.
  static Future<void> initialize({
    String? huggingFaceToken,
    int maxDownloadRetries = 10,
    WebStorageMode webStorageMode = WebStorageMode.cacheApi,
    FileSystemService? fileSystemService,
    AssetLoader? assetLoader,
    DownloadService? downloadService,
    ModelRepository? modelRepository,
    ProtectedFilesRegistry? protectedFilesRegistry,
    Stream<Object>? downloadUpdatesStream,
    RemoteSizeProbe? remoteSizeProbe,
    InstallStateStore? installStateStore,
    ActiveIdentityPersistence? activeIdentities,
    ActiveEmbeddingIdentityPersistence? activeEmbeddingIdentityPersistence,
    CopyReleaseJournal? copyReleaseJournal,
    V2Root? v2Root,
    ArtifactBytes? artifactBytes,
  }) async {
    // Make idempotent - skip if already initialized
    if (_instance != null) {
      // Warn if critical parameters changed
      if (_instance!.webStorageMode != webStorageMode) {
        edgeAiLog(
          'WARNING: webStorageMode cannot be changed after initialization.\n'
          'Current: ${_instance!.webStorageMode}, Requested: $webStorageMode\n'
          'Restart the application to change this setting.',
        );
      }
      edgeAiLog(
        'ServiceRegistry: Already initialized, skipping re-initialization',
      );
      return;
    }

    download_hub.configureDownloadUpdatesStream(downloadUpdatesStream);

    _instance = await _create(
      huggingFaceToken: huggingFaceToken,
      maxDownloadRetries: maxDownloadRetries,
      webStorageMode: webStorageMode,
      fileSystemService: fileSystemService,
      assetLoader: assetLoader,
      downloadService: downloadService,
      modelRepository: modelRepository,
      protectedFilesRegistry: protectedFilesRegistry,
      remoteSizeProbe: remoteSizeProbe,
      installStateStore: installStateStore,
      activeIdentities: activeIdentities,
      activeEmbeddingIdentityPersistence: activeEmbeddingIdentityPersistence,
      copyReleaseJournal: copyReleaseJournal,
      v2Root: v2Root,
      artifactBytes: artifactBytes,
    );
  }

  /// Resets the singleton (primarily for testing)
  static void reset() {
    download_hub.clearDownloadUpdatesStream();
    // Its hooks skip from now on: the next registry's storage has a lane of
    // its own, and two storages must not write one store side by side.
    _instance?._installStorage.retire();
    _instance = null;
  }

  // Public getters for services

  SourceHandlerRegistry get sourceHandlerRegistry => _sourceHandlerRegistry;

  FileSystemService get fileSystemService => _fileSystemService;

  AssetLoader get assetLoader => _assetLoader;

  DownloadService get downloadService => _downloadService;

  /// Sizes of network files before they download (TTS bundle progress).
  final RemoteSizeProbe remoteSizeProbe;

  ModelRepository get modelRepository => _modelRepository;

  ProtectedFilesRegistry get protectedFilesRegistry => _protectedFilesRegistry;

  /// Install storage v2: the manifests and the store behind them.
  InstallStorage get installStorage => _installStorage;

  /// The active identities of inference, STT and TTS.
  ActiveIdentityPersistence get activeIdentities => _activeIdentities;

  /// The active embedding identity's storage.
  ActiveEmbeddingIdentityPersistence get activeEmbeddingIdentityPersistence =>
      _activeEmbeddingIdentityPersistence;

  /// Core's copies an install replaced and could not delete yet.
  CopyReleaseJournal get copyReleaseJournal => _copyReleaseJournal;

  /// Whether [initialize] has run.
  static bool get isInitialized => _instance != null;

  // Handlers (if needed directly)

  SourceHandler get networkHandler => _networkHandler;

  SourceHandler get assetHandler => _assetHandler;

  SourceHandler get bundledHandler => _bundledHandler;

  SourceHandler get fileHandler => _fileHandler;
}
