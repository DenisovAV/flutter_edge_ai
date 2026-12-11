// Leases (design 6.3, 6.5): what holds an installation's files open, so
// that its uninstall and the overwrite of its files are refused until the
// lease is released. In memory: a process that ends holds nothing.

import 'dart:typed_data';

import 'package:flutter_edge_ai/src/model_management/installation_files.dart';
import 'package:flutter_edge_ai/src/utils/edge_ai_log.dart' show warnInRelease;
import 'package:meta/meta.dart' show experimental, internal, visibleForTesting;

/// Holds an installation's files open (design 6.5). While held, the
/// uninstall of the installation and the overwrite of its files are refused
/// with [StateError]. Release it once whatever reads the files is closed.
///
/// A lease dropped without [release] is said in release builds when it is
/// garbage collected, and released then; Dart does not promise a collection
/// at any time, so release it yourself.
@experimental
final class ModelLease {
  ModelLease._(this._files, this._key);

  final InstallationFiles _files;
  final _LeaseKey _key;

  var _released = false;

  /// The installation it holds.
  String get installationId => _files.installationId;

  /// The names of its files.
  List<String> get files => _files.files;

  /// Where [file] is on this device: natively its path; [UnsupportedError]
  /// on the web, where [url] and [readBytes] serve it. [StateError] after
  /// [release].
  String path(String file) {
    _checkHeld();
    if (_key.web) {
      throw UnsupportedError(
        'A lease has no file paths on the web: use url or readBytes.',
      );
    }
    return _files.path(file);
  }

  /// [file]'s location: natively a `file:` URI, on the web the URL the
  /// browser serves it at. [StateError] after [release].
  Future<Uri> url(String file) {
    _checkHeld();
    return _files.url(file);
  }

  /// [file]'s bytes. [StateError] after [release].
  Future<Uint8List> readBytes(String file) {
    _checkHeld();
    return _files.readBytes(file);
  }

  bool get isReleased => _released;

  /// Releases it; idempotent.
  void release() {
    if (_released) return;
    _released = true;
    ModelLeases._finalizer.detach(this);
    ModelLeases._release(_key);
  }

  void _checkHeld() {
    if (_released) {
      throw StateError('The lease of $installationId is released.');
    }
  }
}

/// What a lease holds: its installation id when install storage v2 holds
/// it, and the names its files are recorded under, which are unique.
final class _LeaseKey {
  _LeaseKey(
    this.displayName,
    this.installationId,
    this.records,
    this.holder, {
    required this.web,
    this.onRelease,
  });

  final String displayName;
  final String? installationId;
  final Set<String> records;
  final String holder;
  final bool web;

  /// Frees what the lease's files made (the web's `blob:` URLs), once.
  void Function()? onRelease;
}

/// The leases of this process.
@internal
abstract final class ModelLeases {
  static final _held = <_LeaseKey>[];

  static final _finalizer = Finalizer<_LeaseKey>((key) {
    warnInRelease(
      'A lease of ${key.displayName} held by ${key.holder} was dropped '
      'without release(); it is released now.',
    );
    _release(key);
  });

  static void _release(_LeaseKey key) {
    _held.remove(key);
    final onRelease = key.onRelease;
    key.onRelease = null;
    onRelease?.call();
  }

  /// A lease of [files] for [holder]. [installationId] is the install
  /// storage v2 installation that holds them, or null for files the 2.8
  /// path installed under the record names [records].
  static ModelLease acquire(
    InstallationFiles files, {
    required String displayName,
    required String holder,
    required bool v2,
    required Iterable<String> records,
    required bool web,
    void Function()? onRelease,
  }) {
    final key = _LeaseKey(
      displayName,
      v2 ? files.installationId : null,
      // A name is either 2.8 or install storage v2 (seam rule B), so the
      // names are its own either way: an uninstall by file name meets them.
      records.toSet(),
      holder,
      web: web,
      onRelease: onRelease,
    );
    _held.add(key);
    final lease = ModelLease._(files, key);
    _finalizer.attach(lease, key, detach: lease);
    return lease;
  }

  /// Throws [StateError] when a lease holds the installation
  /// [installationId] or a file recorded under one of [records]; [what]
  /// names what is refused.
  static void refuse({
    String? installationId,
    Iterable<String> records = const [],
    required String what,
  }) {
    if (_held.isEmpty) return;
    final names = records.toSet();
    final holding = [
      for (final key in _held)
        if ((installationId != null && key.installationId == installationId) ||
            key.records.any(names.contains))
          key,
    ];
    if (holding.isEmpty) return;
    final holders = holding.map((k) => k.holder).toSet();
    throw StateError(
      '$what is refused: ${holding.first.displayName} is held by '
      '${holding.length} lease(s) (${holders.join(', ')}); '
      '${_wayOut(holders)} first.',
    );
  }

  /// What frees [holders]: closing a model `openModel` or
  /// `openDecisionModel` opened, releasing an app's own lease.
  static String _wayOut(Set<String> holders) {
    final opened = holders.where(
      (h) =>
          h == 'FlutterEdgeAi.openModel' ||
          h == 'FlutterEdgeAi.openDecisionModel',
    );
    final own = holders.length > opened.length;
    return [
      if (opened.isNotEmpty)
        'close the model opened with ${opened.map((h) => h.substring('FlutterEdgeAi.'.length)).join(' and ')}',
      if (own) 'release the ModelLease',
    ].join(', and ');
  }

  /// Whether a lease holds a file recorded under [record].
  static bool holdsRecord(String record) =>
      _held.any((k) => k.records.contains(record));

  /// Whether a lease holds the installation [installationId].
  static bool holds(String installationId) =>
      _held.any((k) => k.installationId == installationId);

  @visibleForTesting
  static int get count => _held.length;

  @visibleForTesting
  static void reset() => _held.clear();
}
