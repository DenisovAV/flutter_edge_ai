// Types for LiteRT-LM's ModelSync differential model updater (web-safe: no
// dart:io or dart:ffi).

import 'dart:typed_data' show Uint8List;

import 'package:meta/meta.dart' show immutable;

import '../runtime/errors.dart' show LiteRtLmException;

/// Configuration for `ModelSync` operations.
@immutable
final class SyncOptions {
  /// [fullDownloadThreshold] is the change ratio in `[0.0, 1.0]` above which
  /// `ModelSync` downloads the whole file instead of the changed sections
  /// (`0.0` never does; `null` uses the runtime default of `0.80`).
  SyncOptions({this.fullDownloadThreshold}) {
    final threshold = fullDownloadThreshold;
    if (threshold != null && !(threshold >= 0.0 && threshold <= 1.0)) {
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

/// What `ModelSync.planSync` found an update would do.
@immutable
final class SyncPlan {
  const SyncPlan({
    required this.isUpToDate,
    required this.bytesToDownload,
    required this.bytesToReuse,
    required this.totalRemoteSize,
    required this._formatted,
  });

  /// True when the local model already matches the remote model.
  final bool isUpToDate;

  /// Total bytes that would be downloaded.
  final int bytesToDownload;

  /// Total bytes that would be reused from the local model.
  final int bytesToReuse;

  /// Total size of the remote model in bytes.
  final int totalRemoteSize;

  final String _formatted;

  /// LiteRT-LM's human-readable summary, section by section.
  String format() => _formatted;

  @override
  bool operator ==(Object other) =>
      other is SyncPlan &&
      other.isUpToDate == isUpToDate &&
      other.bytesToDownload == bytesToDownload &&
      other.bytesToReuse == bytesToReuse &&
      other.totalRemoteSize == totalRemoteSize &&
      other._formatted == _formatted;

  @override
  int get hashCode => Object.hash(
    isUpToDate,
    bytesToDownload,
    bytesToReuse,
    totalRemoteSize,
    _formatted,
  );

  @override
  String toString() => _formatted;
}

/// The server answered a range request of `ModelSync.createHttpRangeFetcher`
/// with a status, or a range, that cannot be used.
final class HttpRangeStatusException extends LiteRtLmException {
  const HttpRangeStatusException(this.statusCode, super.message);

  /// The HTTP status code.
  final int statusCode;

  @override
  String toString() => 'HttpRangeStatusException: $message';
}

/// Takes the bytes a [RangeFetcher] fetched.
///
/// Valid only until the [RangeFetcher] returns: a later [write] is a
/// [StateError].
abstract interface class RangeWriter {
  /// Writes [data] after what was written before it.
  void write(Uint8List data);
}

/// Fetches [length] bytes from [offset] and writes them to [writer], in order.
///
/// Kotlin's and Swift's fetchers take an inclusive `startByte`-`endByte`
/// instead: `endByte` is `offset + length - 1`.
///
/// Only the first request of an operation, for the file's header, may be
/// answered with fewer bytes (a file shorter than the request). A fetcher that
/// cannot serve a range throws [UnsupportedError]. Once the header has been
/// read, the whole file is then asked for from offset 0; while the rest of a
/// header longer than the first request (16 KB) is being read, the operation
/// fails with that error.
typedef RangeFetcher =
    Future<void> Function(int offset, int length, RangeWriter writer);
