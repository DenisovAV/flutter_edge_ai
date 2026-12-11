# Install storage downgrade harness

Two scratch packages, outside the workspace, that run what an app sees when
it moves from core 2.8.0 to 2.9.0, back to 2.8.0 and up to 2.9.0 again, over
one app's stored state (install storage v2 design, 10.2 "Downgrade to 2.8.x,
per role" and 10.3 "Reconciliation"; MIGRATION.md section 21).

| Directory | Resolves | Used for |
|---|---|---|
| `published/` | hosted `flutter_edge_ai` 2.8.0 (exact pin, `pubspec.lock` committed) | steps 1 and 3 |
| `train/` | this checkout's `flutter_edge_ai` (path override) | steps 2 and 4 |
| `shared/` | imported by both by a relative path | the fake platform, the state, the models |

Each step is one app start over the state the steps before it left in
`$INSTALL_COMPAT_STATE`: the app's directories (a fake path_provider; 2.8's
`flutter_gemma/` and 2.9's `fea/` are both under application support) and
SharedPreferences (saved as JSON at the end of a step, loaded with
`SharedPreferences.setMockInitialValues` at the start of the next). Downloads
come from a fake download service that writes fixed bytes. No engine runs;
the train registers a decision and an image generation provider that claim
every model and load none, because those installs require one.

`run_downgrade_harness.sh` runs the steps in order and stops at the first red
one:

1. **2.8.0** installs one model per role it has (inference, embedding,
   speech-to-text, a Matcha voice) from the network; each becomes active.
2. **2.9.0**, first start: no 2.8 key or file changed, the 2.8 models are
   still the active ones and listed (as legacy entries). It then installs a
   model of each of its seven roles under the v2 root (inference, STT,
   decision and image generation made active; the embedder and a Qwen3 voice
   with `activate: false`; a custom model), uninstalls 2.8's voice while it
   is active (its records, files and 2.8 identity go) and makes the Qwen3
   voice active by its installation id.
3. **2.8.0** again (10.2's table): the 2.8 models 2.9 kept are listed,
   installed as specs and the embedder is active from 2.8's own identity;
   the voice 2.9 uninstalled is not installed; no 2.9 install is installed,
   and no model activated only under 2.9 is active; it then installs 2.9's
   inference model again from the same URL (downloaded into 2.8's own
   directory) and uninstalls its active embedder. The v2 root's files and
   every `fea_v2_*` key are the same before and after.
4. **2.9.0** again (re-upgrade): 2.8's copy of the inference model and its
   record are deleted at start, the v2 copy stays; the seven installations
   are as step 2 left them (manifests, files, which ones are active); the
   embedder 2.8 uninstalled has no entry, record, manifest or file, and
   nothing is listed as damaged; nothing else changed.

```bash
tool/install_storage_compat/run_downgrade_harness.sh
# FLUTTER=<flutter binary>, PUB_GET_FLAGS=--offline when the cache has it all
```

Not covered:
- **The web** (OPFS `fea_v2/`, Cache API entries, localStorage): no web
  install storage v2 manifests exist, and a web run needs a browser; 10.2's
  web cells are not checked here.
- **Windows**: its own rules (the legacy root shared by every app, legacy
  bytes never deleted, the `%LOCALAPPDATA%` v2 root) need a Windows host; the
  harness runs on macOS or Linux, where both roots are under application
  support.
- **Android and iOS**: the no-backup v2 root, background downloads, bundled
  resources and `fromFile` installs; real devices and real downloads.
- A process killed in the middle of a step.

Needs network the first time (the hosted package) and a macOS or Linux host.
Not part of `tool/test_all.sh`.
