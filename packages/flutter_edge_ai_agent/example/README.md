# flutter_edge_ai_agent example

An on-device agent: Gemma 4 E2B (2.6 GB, downloaded on first start) picks one
of the package's bundled skills and runs it in `AgentChatView`. Try "What time
is it?", "Calculate the hash of hello" or "Let's play the kitchen adventure".

The example holds the Dart code only. Add the platforms you want with
`flutter create . --platforms=android,ios,macos,windows,linux`, then apply the
setup the [package README](../README.md#setup) lists. On Android that is:

- in `android/app/build.gradle.kts`: `compileSdk = 37`,
  `isCoreLibraryDesugaringEnabled = true` in `compileOptions` and
  `coreLibraryDesugaring("com.android.tools:desugar_jdk_libs:2.1.4")` in
  `dependencies`;
- in `android/gradle.properties`: `android.r8.proguardAndroidTxt.disallowed=false`.

Then `flutter run`.
