# Install storage downgrade harness

Two scratch packages, outside the workspace, that run what an app sees when
it moves from core 2.8.0 to 2.9.0, back to 2.8.0 and up to 2.9.0 again, over
one app's stored state (install storage v2 design, 10.2 "Downgrade to 2.8.x,
per role" and 10.3 "Reconciliation"; core's MIGRATION.md,
[Where native models are stored](../../packages/flutter_edge_ai/MIGRATION.md#where-native-models-are-stored)).

| Directory | Resolves | Used for |
|---|---|---|
| `published/` | hosted `flutter_edge_ai` 2.8.0 (exact pin, `pubspec.lock` committed and enforced) | steps 1 and 3 |
| `train/` | this checkout's `flutter_edge_ai` (path override) | steps 2 and 4 |
| `shared/` | imported by both by a relative path | the fake platform, the state, the models |

Each step is one app start over the state the steps before it left in
`$INSTALL_COMPAT_STATE`: the app's directories (a fake path_provider; 2.8's
`flutter_gemma/` and 2.9's `fea/` are both under application support) and
SharedPreferences (saved as JSON at the end of a step, loaded with
`SharedPreferences.setMockInitialValues` at the start of the next). Downloads
come from a fake download service that writes fixed bytes. No engine runs:
the train registers an embedding, a decision and an image generation
provider that claim every model and load none, because those installs ask
one first.

`run_downgrade_harness.sh` runs the steps in order and stops at the first red
one:

1. **2.8.0** installs one model per role it has (inference, embedding,
   speech-to-text, a Matcha voice) from the network; each becomes active.
2. **2.9.0**, first start: no 2.8 key or file changed, the 2.8 models are
   still the active ones and listed (as legacy entries). Then:
   - it installs 2.8's speech-to-text model again from its own URLs: the
     2.8 copy is taken over (no download; the files move under the v2 root;
     no `model_pre_s*` record is left);
   - it installs a model of each of its seven roles under the v2 root:
     - inference with `activate: false`, so 2.8's inference model stays the
       active one: the one old role 2.9 leaves untouched;
     - STT, decision and image generation made active;
     - an embedder without a tokenizer file made active (identity schema
       3), then an embedder with one installed with `activate: false` and
       made active by its installation id (schema 1);
     - a Qwen3 voice with `activate: false`;
     - a custom model;
   - it uninstalls 2.8's voice while it is active (its records, files and
     2.8 identity go) and makes the Qwen3 voice active by its installation
     id;
   - it installs the app's own files with `fromFile` as a decision model
     (not made active) and a custom model: install records of types 2.8
     does not know.
3. **2.8.0** again (10.2's table):
   - before the start, every `active_*_identity` key 2.9 wrote decodes with
     2.8's own decoders and names a file of the 2.9 installation; the
     inference identity is still 2.8's own (`pre_m`, no installation id);
   - the schema-3 embedding identity step 2 wrote first (and then replaced)
     is decoded offline with 2.8's decoder from the string step 2 saved: it
     is refused by its version, which 2.8 reports as "could not be read".
     It is never 2.8's start-up identity here;
   - at the start, 2.8 restores its own active inference model (the role
     2.9 left untouched); no model 2.9 activated is active; while the
     schema-1 identity is the active embedder's, 2.8's reason for no active
     embedder is checked as "not installed", not "could not be read";
   - the 2.8 models 2.9 kept are listed and installed as specs; the voice
     2.9 uninstalled and the STT model 2.9 took over are not installed; no
     2.9 install is installed;
   - **the records of the roles 2.8 does not have** (decision, custom and
     image generation; the harness writes decision and custom ones): the
     start leaves them, and `listInstalledModels()` deletes them. 2.8.0's
     `SharedPreferencesModelRepository.loadModel` cannot parse the type
     `ModelType.decision` or `ModelType.custom` (`ModelInfo.fromJson`
     throws), so it removes the `model_<name>` key and its `model_index`
     entry; `listInstalledModels` loads every record in the index. The app's
     own files stay where they are. Back on 2.9 those models are no longer
     installed (step 4). Natively only `fromFile` and bundled installs of
     these roles have such records (2.9's downloads are manifests, which
     2.8 never reads). On the web every install of a decision model, an
     image generator or a custom model is a record, so 2.8 drops every one
     of them; the bytes stay (Cache API entries until 2.9's clean-up, OPFS
     files for good). The harness covers native only;
   - it uninstalls its active inference model: no inference model is active
     afterwards, and its file, record and identity are gone;
   - it installs 2.9's inference model (with `activate: false`, as in step
     2) and the taken-over STT model (made active) again from the same URLs,
     both downloaded into 2.8's own directory;
   - the v2 root's files, every `fea_v2_*` key and the decision and image
     generation identities are the same before and after.
4. **2.9.0** again (re-upgrade): 2.8's copies of both models step 3
   installed again, and their records, are deleted at start; the v2 copies
   stay; every installation is as step 2 left it (manifests, files); the
   active ones are step 2's except STT, where 2.8's activation of the
   taken-over model now restores that installation, and inference, where
   none is active (2.8 uninstalled its active model, and the 2.9 one was
   never made active); the inference model 2.8 uninstalled has no entry,
   record, manifest, file or identity (10.3), and nothing is listed as
   damaged; the app's own decision and custom files are no longer
   installed; nothing else changed.

## Active models after a downgrade

2.9 keeps the four old roles' active identity in 2.8's own keys
(`active_inference_identity`, `active_embedding_identity_record`,
`active_stt_identity`, `active_tts_identity`), adding the installation id.
So activating a model under 2.9 overwrites the identity 2.8 would restore:
**a role that had another model made active under 2.9 has no active model
under 2.8** (2.8 skips an identity whose files it has no record of, and
leaves it, so 2.9 restores it after the re-upgrade). The 2.8 model stays
installed; the app makes it active again by installing it. A role 2.9 never
re-activated keeps 2.8's model active: the harness's inference role, whose
model 2.8 restores at start and can then uninstall as before.

From the code, not run here: a built-in OS model (`ModelFileType.builtIn`)
made active under 2.9 is an exception. 2.9 writes the same inference
identity (file type `builtIn`, the carrier's name), and 2.8.0 restores a
built-in identity without looking for a record or a file
(`mobile_model_manager.dart`, `_restoreActiveInferenceModel`), so it is
active under 2.8 too.

## Running

```bash
tool/install_storage_compat/run_downgrade_harness.sh
# FLUTTER=<flutter binary>; PUB_GET_FLAGS=--offline when the pub cache has it all
```

`published/` resolves with `--enforce-lockfile`: a lock file that no longer
matches its pubspec fails the run instead of resolving something else.
Both sides need the SDK that wrote the lock files, Flutter 3.50.0 (Dart
3.14.0) or later; their pubspecs say so.

## Not covered

- **Windows:** its own rules (the legacy root shared by every app, legacy
  bytes never deleted on uninstall, the `%LOCALAPPDATA%` v2 root) need a
  Windows host; the harness runs on macOS or Linux, where both roots are
  under application support.
- **The web** (OPFS `fea_v2/`, Cache API entries, localStorage records): no
  install storage v2 manifests exist there, and a run needs a browser.
- **Android and iOS:** the no-backup v2 root, background downloads,
  bundled resources; real devices and real downloads.
- **ONNX directory installs** (ORT-GenAI model directories).
- **LoRA weights.**
- **Fileless built-in OS models** (see above: from the code only).
- **A process killed** in the middle of a step.

Needs network the first time (the hosted package) and a macOS or Linux host.
Not part of `tool/test_all.sh`.
