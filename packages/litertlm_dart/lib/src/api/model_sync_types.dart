// Types for LiteRT-LM's ModelSync differential model updater (web-safe: no
// dart:io or dart:ffi).

import 'dart:typed_data' show Uint8List;

import 'package:meta/meta.dart' show immutable;

/// Configuration for `ModelSync` operations.
@immutable
final class SyncOptions {
  /// [fullDownloadThreshold] is the change ratio in `[0.0, 1.0]` above which
  /// `ModelSync` falls back to a full download instead of differential slice
  /// assembly (`0.0` disables threshold-based fallback; `null` uses the
  /// runtime default of `0.80`).
  SyncOptions({this.fullDownloadThreshold}) {
    final threshold = fullDownloadThreshold;
    if (threshold != null &&
        (threshold.isNaN || threshold < 0.0 || threshold > 1.0)) {
      throw ArgumentError.value(
        threshold,
        'fullDownloadThreshold',
        'must be between 0.0 and 1.0',
      );
    }
  }

  /// Ratio in `[0.0, 1.0]`, or `null` for the runtime default (`0.80`).
  final double? fullDownloadThreshold;

  @override
  bool operator ==(Object other) =>
      other is SyncOptions &&
      other.fullDownloadThreshold == fullDownloadThreshold;

  @override
  int get hashCode => fullDownloadThreshold.hashCode;

  @override
  String toString() =>
      'SyncOptions(fullDownloadThreshold: $fullDownloadThreshold)';
}

/// Summary of a differential sync plan returned by `ModelSync.planFromFile`.
@immutable
final class SyncPlan {
  const SyncPlan({
    required this.isUpToDate,
    required this.bytesToDownload,
    required this.bytesToReuse,
    required this.totalRemoteSize,
    required this.formatted,
  });

  /// True when the local model already matches the remote model.
  final bool isUpToDate;

  /// Total bytes that would be downloaded.
  final int bytesToDownload;

  /// Total bytes that would be reused from the local model.
  final int bytesToReuse;

  /// Total size of the remote model in bytes.
  final int totalRemoteSize;

  /// Human-readable summary from LiteRT-LM.
  final String formatted;

  @override
  bool operator ==(Object other) =>
      other is SyncPlan &&
      other.isUpToDate == isUpToDate &&
      other.bytesToDownload == bytesToDownload &&
      other.bytesToReuse == bytesToReuse &&
      other.totalRemoteSize == totalRemoteSize &&
      other.formatted == formatted;

  @override
  int get hashCode => Object.hash(
    isUpToDate,
    bytesToDownload,
    bytesToReuse,
    totalRemoteSize,
    formatted,
  );

  @override
  String toString() => formatted;
}

/// Raised by `ModelSync.httpRangeFetcher` when the server responds with an
/// unexpected HTTP status code (for example `404` or `416`).
final class HttpRangeStatusException implements Exception {
  const HttpRangeStatusException(this.statusCode, this.uri, {this.message});

  final int statusCode;
  final Uri uri;
  final String? message;

  @override
  String toString() =>
      'HttpRangeStatusException($statusCode for $uri'
      '${message == null ? '' : ': $message'})';
}

/// Sink passed to a [RangeFetcher] to stream fetched bytes into `ModelSync`.
///
/// Valid only for the duration of the [RangeFetcher] invocation; calling
/// [write] after the fetcher returns or throws raises [StateError].
abstract interface class RangeWriter {
  /// Writes [data] into the sync engine.
  void write(Uint8List data);
}

/// Fetches the byte range `[offset, offset + length)` and streams it to
/// [writer].
typedef RangeFetcher =
    Future<void> Function(int offset, int length, RangeWriter writer);
