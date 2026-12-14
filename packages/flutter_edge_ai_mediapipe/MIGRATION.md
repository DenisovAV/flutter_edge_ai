# Migrating to flutter_edge_ai_mediapipe 2.0.0

2.0.0 adds image embeddings through Google's MediaPipe Image Embedder and raises the floors that come with Google's libraries. The `.task` LLM engine (`MediaPipeEngine`) has no API change.

## Floors

| | 1.x | 2.0.0 |
|---|---|---|
| Flutter | >=3.44.0 | **>=3.47.5** |
| Android `minSdk` | 24 | **28** (Google's libraries are built for Android 9; `mediapipe_vision`'s build hook refuses a lower one) |
| `flutter_edge_ai` | ^2.9.0 | **^2.9.3** |
| iOS | 16.0 | 16.0 (unchanged) |

New dependency: `mediapipe_vision` ^0.6.0 (Google's family; `mediapipe_core` 0.6 refuses any family below 0.6.0). It ships on every platform of an app that depends on the connector, including apps that only use `MediaPipeEngine`.

## What to change

- Raise `minSdk` to 28 in `android/app/build.gradle(.kts)`, and Flutter to 3.47.5 or newer.
- Apps that previously built for the iOS simulator on Intel, or for macOS on Intel, drop those architectures: Google's libraries are arm64 only there. Set `EXCLUDED_ARCHS[sdk=iphonesimulator*] = x86_64` for iOS and `ARCHS = arm64` for macOS (also for an app that never used the connector on macOS but now resolves it).
- To keep the Android download small, ship an AAB or set `abiFilters 'arm64-v8a'`: the family adds libraries for armeabi-v7a and x86_64 too.
- Using `MediaPipeEmbeddingBackend` requires `usageLogging: GoogleUsageLogging.acknowledged`; read "Google's usage logging" in the README first.
