import 'dart:ffi';
import 'dart:io';

import 'image_host.dart';

/// This process's host.
ImageGenHost currentImageGenHost() {
  if (Platform.isAndroid) return ImageGenHost.android;
  if (Platform.isIOS) return ImageGenHost.ios;
  if (Platform.isMacOS) return ImageGenHost.macos;
  if (Platform.isWindows) return ImageGenHost.windows;
  if (Abi.current() == Abi.linuxX64) return ImageGenHost.linuxX64;
  return ImageGenHost.other;
}

/// Whether a cancel must let the running generation finish: on Linux and
/// Windows. llamadart's image runtime stops a cancelled generation with a C++
/// exception, and on Linux Flutter's `libflutter_linux_gtk.so` exports an
/// `_Unwind_RaiseException` that loads before the system `libgcc_s` and
/// aborts the process on it (#866). A Flutter cancel has not run on Windows.
bool imageCancelRunsToEnd() => Platform.isLinux || Platform.isWindows;
