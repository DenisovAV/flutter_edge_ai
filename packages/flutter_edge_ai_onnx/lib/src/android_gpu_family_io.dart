import 'dart:io';

/// See `androidGpuFamily`.
String? readAndroidGpuFamily() {
  if (File('/dev/kgsl-3d0').existsSync()) return 'adreno';
  if (File('/dev/mali0').existsSync()) return 'mali';
  return null;
}
