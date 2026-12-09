// The Android GPU family, read the way LiteRT-LM's open-session backing reads
// it, shared by the engine and the Hugging Face resolver so an install and a
// load agree on whether WebGPU runs. Web-safe: the web arm reads nothing.

import 'package:flutter/foundation.dart' show visibleForTesting;

import 'android_gpu_family_io.dart'
    if (dart.library.js_interop) 'android_gpu_family_web.dart'
    as impl;

/// Overrides [androidGpuFamily] in tests. Never set outside `test/`.
@visibleForTesting
String? debugAndroidGpuFamily;

/// `adreno` when `/dev/kgsl-3d0` exists, `mali` when `/dev/mali0` does, else
/// null (another GPU, an emulator, or the web). Read only on Android.
String? androidGpuFamily() =>
    debugAndroidGpuFamily ?? impl.readAndroidGpuFamily();
