import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter_edge_ai/src/api/installations.dart'
    show currentInstallationId;
import 'package:flutter_edge_ai/src/di/service_registry.dart';
import 'package:flutter_edge_ai/src/interface.dart' show FlutterEdgeAiPlugin;
import 'package:flutter_edge_ai/src/model_management/installation_files.dart';
import 'package:flutter_edge_ai/src/model_management/model_leases.dart';
import 'package:flutter_edge_ai/src/model_management/model_specs.dart';
import 'package:flutter_edge_ai/src/model_management/utils/read_location.dart';

/// A lease of installed [spec]'s files for [holder] (design 6.3), taken in
/// a lifecycle lane step, so an uninstall is ordered with it: one before it
/// leaves nothing to lease ([StateError]), one after it is refused. The
/// files are named by their `prefsKey`.
Future<ModelLease> acquireLeaseOf(ModelSpec spec, {required String holder}) =>
    ServiceRegistry.instance.lifecycleLane.runOrJoin(() async {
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
      // The web's blob: URLs it makes are revoked at its release.
      final urls = locationUrls();
      return ModelLeases.acquire(
        InstallationFiles(
          installationId: v2 ?? await currentInstallationId(spec),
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
