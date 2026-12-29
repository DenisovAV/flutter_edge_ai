import 'package:flutter_edge_ai/src/model_file_manager_interface.dart';
import 'package:flutter_edge_ai/src/model_management/model_specs.dart';

/// A manager whose load of an installed model may have to store its bytes
/// again first (the web's, after a reload whose stored copy is gone), which
/// [ModelFileManager.getModelFilePaths] never does: an uninstall, a lease or
/// a look at the paths only compares them.
///
/// Internal to core.
abstract interface class LoadsModelFilePaths {
  /// The paths [spec]'s engine is handed, its bytes stored again when they
  /// are gone.
  Future<Map<String, String>?> loadModelFilePaths(ModelSpec spec);
}

/// The paths a load of [spec] hands its engine: [manager]'s
/// [LoadsModelFilePaths.loadModelFilePaths] where it has one, else
/// [ModelFileManager.getModelFilePaths].
///
/// Internal to core.
Future<Map<String, String>?> modelFilePathsForLoad(
  ModelFileManager manager,
  ModelSpec spec,
) => manager is LoadsModelFilePaths
    ? (manager as LoadsModelFilePaths).loadModelFilePaths(spec)
    : manager.getModelFilePaths(spec);
