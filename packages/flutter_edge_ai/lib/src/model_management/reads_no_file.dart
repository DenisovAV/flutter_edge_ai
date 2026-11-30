import 'package:flutter/foundation.dart';
import 'package:flutter_edge_ai/src/model.dart' show ModelFileType;
import 'package:flutter_edge_ai/src/model_management/model_specs.dart';

/// Whether [spec] is a model that reads no installed file: a built-in OS
/// model, and on the web ONNX text generation (Transformers.js). Its spec
/// still names a file, a carrier for its identity, which no uninstall
/// should treat as a file the model reads.
bool readsNoFile(ModelSpec spec) =>
    spec is InferenceModelSpec &&
    (spec.fileType == ModelFileType.builtIn ||
        (kIsWeb && spec.fileType == ModelFileType.onnx));
