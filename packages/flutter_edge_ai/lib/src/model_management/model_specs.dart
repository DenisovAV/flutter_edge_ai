/// Model specification value types — `dart:io`-free, shared across all
/// platforms (mobile, desktop, web).
///
/// These types used to be `part of` `flutter_edge_ai_mobile.dart`, which pulled
/// `dart:io` (and `path_provider`) into the public import graph and broke
/// dart2wasm compatibility (pub.dev "Platform support" WASM check). They are
/// extracted here as a standalone, platform-neutral library so the public API
/// surface and the platform interface can depend on the specs without dragging
/// in the mobile implementation's `dart:io`.
library;

import 'dart:convert' show utf8;

import 'package:flutter_edge_ai/src/domain/model_source.dart';
import 'package:flutter_edge_ai/src/model.dart';
import 'package:flutter_edge_ai/src/model_management/constants/preferences_keys.dart';
import 'package:flutter_edge_ai/src/model_management/types/model_file_role.dart';
import 'package:flutter_edge_ai/src/utils/file_name_utils.dart';
import 'package:flutter_edge_ai/src/utils/file_names.dart'
    show isSelfContainedEmbeddingFilename;
import 'package:meta/meta.dart' show internal;

part 'types/model_spec.dart';
part 'types/inference_model_spec.dart';
part 'types/embedding_model_spec.dart';
part 'types/stt_model_spec.dart';
part 'types/tts_model_spec.dart';
part 'types/decision_model_spec.dart';
part 'types/custom_model_spec.dart';
part 'types/image_gen_model_spec.dart';
part 'types/storage_info.dart';
part 'exceptions/model_exceptions.dart';

/// Policy for what happens to a previously-installed model when a new one is
/// set active. Lives with the spec value types (it's a per-spec install policy);
/// re-exported from `model_file_manager_interface.dart` for backward compat.
enum ModelReplacePolicy {
  /// Keep all models on disk (default)
  keep,

  /// Delete previous model when switching to save space
  replace,
}
