# Install storage process-death test

Design 18.2 (install storage v2, PR 1): "the device process-death test".

`integration_test/process_death_test.dart` runs in two phases, each its own
app process:

1. `PD_PHASE=kill`: seeds the state a 2.8 app leaves (records, files, active
   identities, no `fea_v2_` keys), then starts core with an install-state
   store that sends SIGKILL to its own process right before its
   `PD_KILL_AT`-th write, in the middle of the first-start migration.
2. `PD_PHASE=verify`: a normal start. It counts the `fea_v2_` keys that
   survived the kill (C1: every write acknowledged before the kill), lets
   startup migrate and reconcile, and compares the store with what the same
   migration writes uninterrupted, in memory. It prints one `PD_RESULT` line.

`run_process_death.sh <device id> <kill points…>` runs both phases per kill
point through `flutter test`. `run_process_death_macos.sh <kill points…>`
does the same on macOS by building each phase (`flutter build macos
--profile -t …`) and running the executable directly, for hosts where
`flutter test -d macos` cannot attach to the app it starts. The macOS app has
no App Sandbox entitlement: launched directly from such a host, a sandboxed
build stops before Dart starts. On Android every acknowledged write survives (`commit()`); on macOS
(`UserDefaults`, known limit R1) the line reports how many were lost, and the
restart must converge either way.
