import 'package:flutter_edge_ai/src/model_file_manager_interface.dart';
import 'package:flutter_edge_ai/src/model_management/model_specs.dart';

/// The imageGen role's active model, kept by core's model managers as they
/// keep the other roles' (design 12.3). Not on [ModelFileManager]: a
/// third-party manager written against 2.8 still compiles, and has no
/// imageGen role (design 15).
abstract interface class ImageGenSlot {
  /// The active image generation model's spec, or null.
  ModelSpec? get activeImageGenModel;

  /// Clears the active image generation identity (in-memory spec + persisted
  /// prefs).
  Future<void> clearActiveImageGenIdentity();
}

/// [manager]'s active image generation model: null for a manager with no
/// imageGen role.
ModelSpec? activeImageGenModelOf(ModelFileManager manager) =>
    manager is ImageGenSlot
    ? (manager as ImageGenSlot).activeImageGenModel
    : null;

/// Clears [manager]'s active image generation identity; [UnsupportedError]
/// for a manager with no imageGen role.
Future<void> clearActiveImageGenIdentityOf(ModelFileManager manager) =>
    manager is ImageGenSlot
    ? (manager as ImageGenSlot).clearActiveImageGenIdentity()
    : throw UnsupportedError(
        "The imageGen role needs core's model manager; "
        '${manager.runtimeType} has none.',
      );
