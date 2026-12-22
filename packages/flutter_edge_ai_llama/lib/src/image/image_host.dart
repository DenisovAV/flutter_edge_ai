/// Where image generation runs, for the backend rules: which explicit GPU
/// request is refused before a load, and what an unset backend asks
/// llamadart for. Src-only.
enum ImageGenHost {
  /// The web: image generation through this provider is native only.
  web('the web'),

  /// Android: llamadart's image runtime is CPU only.
  android('Android'),

  /// iOS, a device or a simulator.
  ios('iOS'),

  /// macOS: llamadart's `auto` picks Metal, which has not run here.
  macos('macOS'),

  /// Windows.
  windows('Windows'),

  /// Linux x64: CPU and Vulkan have run (#866).
  linuxX64('Linux x64'),

  /// Any other native host (Linux arm64, …).
  other('this platform');

  const ImageGenHost(this.label);

  /// The host's name in messages.
  final String label;

  /// Whether an explicit `gpu` has run here. Elsewhere it is refused.
  bool get gpuHasRun => this == linuxX64;

  /// Whether an unset backend lets llamadart choose (a GPU when it finds
  /// one), where its choice has run. Elsewhere an unset backend is the CPU.
  bool get unsetChoosesDevice => this == linuxX64;
}

/// Whether a cancel lets the running generation finish, on the OS named
/// [operatingSystem] (`Platform.operatingSystem`): on Linux and Windows.
/// llamadart's image runtime stops a cancelled generation with a C++
/// exception, which a Flutter 3.50 Linux app cannot unwind: its
/// `libflutter_linux_gtk.so` exports its own libunwind, which loads before the
/// system `libgcc_s` (flutter/flutter#196402, #866). A Flutter cancel has not
/// run on Windows. Elsewhere (Android; iOS and macOS not run) a cancel stops
/// the running generation before it finishes.
bool cancelRunsToEndOn(String operatingSystem) => switch (operatingSystem) {
  'linux' || 'windows' => true,
  _ => false,
};
