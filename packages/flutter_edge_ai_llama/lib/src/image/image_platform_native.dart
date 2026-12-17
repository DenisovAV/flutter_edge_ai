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

/// Whether a cancel lets the running generation finish here: see
/// [cancelRunsToEndOn].
bool imageCancelRunsToEnd() => cancelRunsToEndOn(Platform.operatingSystem);
