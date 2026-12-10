import 'package:flutter_edge_ai/src/model_file_manager_interface.dart';
import 'package:flutter_edge_ai/src/model_management/model_specs.dart';

/// The decision role's active model, kept by core's model managers as they
/// keep the other roles' (design 12.1). Not on [ModelFileManager]: a
/// third-party manager written against 2.8 still compiles, and has no
/// decision role (design 15).
abstract interface class DecisionSlot {
  /// The active decision model's spec, or null.
  ModelSpec? get activeDecisionModel;

  /// Clears the active decision identity (in-memory spec + persisted prefs).
  Future<void> clearActiveDecisionIdentity();
}

/// [manager]'s active decision model: null for a manager with no decision
/// role.
ModelSpec? activeDecisionModelOf(ModelFileManager manager) =>
    manager is DecisionSlot
    ? (manager as DecisionSlot).activeDecisionModel
    : null;

/// Throws [UnsupportedError] for a manager with no decision role (a
/// third-party `ModelFileManager`, design 15): every decision call starts
/// here, an install before any byte.
DecisionSlot requireDecisionSlot(ModelFileManager manager) =>
    manager is DecisionSlot
    ? manager as DecisionSlot
    : throw UnsupportedError(
        "The decision role needs core's model manager; "
        '${manager.runtimeType} has none.',
      );

/// Clears [manager]'s active decision identity; [UnsupportedError] for a
/// manager with no decision role.
Future<void> clearActiveDecisionIdentityOf(ModelFileManager manager) =>
    requireDecisionSlot(manager).clearActiveDecisionIdentity();
