// Web stub for ModelSync: `@litert-lm/core` has no differential sync API.

import '../api/model_sync_types.dart';

/// Differential model synchronization (native only; throws [UnsupportedError]
/// on the web).
final class ModelSync {
  const ModelSync._();

  static Future<SyncPlan> planSync(
    String? localModelPath,
    RangeFetcher remoteFetcher, {
    SyncOptions? options,
  }) => Future.error(UnsupportedError(_unsupported));

  static Future<void> updateModel(
    String? localModelPath,
    String outputModelPath,
    RangeFetcher remoteFetcher, {
    SyncOptions? options,
  }) => Future.error(UnsupportedError(_unsupported));

  static Future<String> cacheSync(
    String cacheDir,
    String modelId,
    RangeFetcher remoteFetcher, {
    SyncOptions? options,
  }) => Future.error(UnsupportedError(_unsupported));

  static RangeFetcher createHttpRangeFetcher(
    Uri url, {
    Map<String, String>? headers,
    Duration timeout = const Duration(seconds: 30),
  }) => throw UnsupportedError(_unsupported);

  static RangeFetcher createFileRangeFetcher(String path) =>
      throw UnsupportedError(_unsupported);

  static const _unsupported = 'ModelSync is not supported on the web.';
}
