import 'dart:async';

import 'package:flutter/foundation.dart' show VoidCallback, kIsWeb;
import 'package:flutter_edge_ai/src/api/installations.dart'
    show currentInstallationId;
import 'package:flutter_edge_ai/src/di/service_registry.dart';
import 'package:flutter_edge_ai/src/interface.dart' show FlutterEdgeAiPlugin;
import 'package:flutter_edge_ai/src/lifecycle/model_close_gate.dart'
    show ModelCloseGate;
import 'package:flutter_edge_ai/src/model_management/installation_files.dart';
import 'package:flutter_edge_ai/src/model_management/model_leases.dart';
import 'package:flutter_edge_ai/src/model_management/model_specs.dart';
import 'package:flutter_edge_ai/src/model_management/utils/read_location.dart';
import 'package:flutter_edge_ai/src/utils/edge_ai_log.dart' show warnInRelease;
import 'package:meta/meta.dart' show visibleForTesting;

/// A lease of installed [spec]'s files for [holder] (design 6.3), taken in
/// a lifecycle lane step, so an uninstall is ordered with it: one before it
/// leaves nothing to lease ([StateError]), one after it is refused. The
/// files are named by their `prefsKey`. [installationId] is the one the
/// caller asked for, when it named one: [StateError] when [spec]'s files
/// are another installation's by then.
Future<ModelLease> acquireLeaseOf(
  ModelSpec spec, {
  required String holder,
  String? installationId,
}) => ServiceRegistry.instance.lifecycleLane.runOrJoin(() async {
  final byKey = await FlutterEdgeAiPlugin.instance.modelManager
      .getModelFilePaths(spec);
  final paths = <String, String>{};
  for (final file in spec.files) {
    paths[file.prefsKey] =
        byKey?[file.prefsKey] ??
        (throw StateError(
          '${spec.name} is not installed (${file.filename} is missing): '
          'nothing to lease.',
        ));
  }
  final v2 = await ServiceRegistry.instance.v2Storage?.installationOf(spec);
  final now = v2 ?? await currentInstallationId(spec);
  // In this lane step: an install that replaced the asked installation
  // after the caller looked it up leaves other bytes under [spec].
  if (installationId != null && now != installationId) {
    throw StateError(
      '${spec.name} (installation $installationId) was uninstalled or '
      'installed again while it was being opened, so nothing was opened.',
    );
  }
  // The web's blob: URLs it makes are revoked at its release.
  final urls = locationUrls();
  return ModelLeases.acquire(
    InstallationFiles(
      installationId: now,
      paths: paths,
      read: readLocation,
      url: urls?.resolve,
    ),
    displayName: spec.name,
    holder: holder,
    v2: v2 != null,
    records: [for (final file in spec.files) file.filename],
    web: kIsWeb,
    onRelease: urls?.release,
  );
});

/// A model the caller owns, built by [build] under a lease of [spec]'s
/// files that is held until the model has closed (`openModel`,
/// `openDecisionModel`). A failed build holds nothing. Core's close runs
/// the listener when the close has ended, at once on a model already
/// closed, so the lease follows the close. The two cases below cover only a
/// model whose [addCloseListener] bypasses core's (an override the analyzer
/// refuses): one that throws is closed, its lease released once that close
/// has ended, and the listener's error thrown after at most
/// [ModelCloseGate.defaultLimit]; an error of that close is said in release
/// builds, never thrown in its place. One already closed when it is
/// returned ([isClosed]) is closed again, which joins, and releases.
Future<M> buildUnderLease<M extends Object>(
  ModelSpec spec, {
  required String holder,
  String? installationId,
  required Future<M> Function() build,
  required void Function(M model, VoidCallback listener) addCloseListener,
  required bool Function(M model) isClosed,
  required Future<void> Function(M model) close,
}) async {
  final lease = await acquireLeaseOf(
    spec,
    holder: holder,
    installationId: installationId,
  );
  final M model;
  try {
    model = await build();
  } catch (_) {
    lease.release();
    rethrow;
  }
  try {
    addCloseListener(model, lease.release);
  } catch (_) {
    // A model whose close cannot be watched would hold its lease forever:
    // close it, and release once the close has ended.
    final closing = Future<void>.sync(() => close(model)).then(
      (_) {},
      onError: (Object e) =>
          warnInRelease('Closing ${spec.name} after a failed open failed: $e'),
    );
    unawaited(closing.whenComplete(lease.release));
    try {
      await closing.timeout(
        debugLeaseCloseLimit ?? ModelCloseGate.defaultLimit,
      );
    } on TimeoutException {
      warnInRelease(
        '${spec.name} has not finished closing after a failed open; its '
        'files stay leased until it does.',
      );
    }
    rethrow;
  }
  // Closed already when returned, and its listener may never have run (an
  // addCloseListener that bypasses core's): release once the close joins.
  // Through core's own listener this is a second release, which does
  // nothing.
  if (isClosed(model)) {
    unawaited(
      Future<void>.sync(() => close(model))
          .then((_) {}, onError: (Object _) {})
          .whenComplete(lease.release),
    );
  }
  return model;
}

/// A shorter limit for [buildUnderLease]'s wait on a close, for tests.
@visibleForTesting
Duration? debugLeaseCloseLimit;
