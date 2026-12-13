# flutter_edge_ai_agent example

An on-device agent: Gemma 4 E2B (2.6 GB, downloaded on first start) picks one
of the package's bundled skills and runs it in `AgentChatView`. Try "What time
is it?", "Calculate the hash of hello" or "Let's play the kitchen adventure".

The example holds the Dart code only. Add the platforms you want with
`flutter create . --platforms=android,ios,macos,windows,linux`, then set them up:

- **Android** — in `android/app/build.gradle.kts`:
  `compileSdk = maxOf(flutter.compileSdkVersion, 37)`,
  `isCoreLibraryDesugaringEnabled = true` in `compileOptions` and
  `coreLibraryDesugaring("com.android.tools:desugar_jdk_libs:2.1.4")` in
  `dependencies`; Android Gradle plugin 9.1.0 or later; and in
  `android/gradle.properties`: `android.r8.proguardAndroidTxt.disallowed=false`.
- **iOS** — deployment target 15.0, and the
  `com.apple.developer.kernel.increased-memory-limit` and
  `com.apple.developer.kernel.extended-virtual-addressing` entitlements for a
  model this size.
- **macOS** — deployment target 14.0 and the
  `com.apple.security.network.client` entitlement (the model download).
- **Windows** — the WebView2 Runtime and `nuget` on the `PATH` for the JS skills.

The [package README](../README.md#setup) and flutter_edge_ai's
[platform setup](https://pub.dev/packages/flutter_edge_ai#platform-setup) explain
each. Then `flutter run`.
