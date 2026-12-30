# Security policy

## Supported versions

Every package in [`packages/`](packages/) is published on pub.dev. Security
fixes are made only for the latest published version of each package. If you
are on an older version, update to the latest one to get a fix.

`flutter_gemma` and the other `flutter_gemma*` packages are the old names of
this project. `flutter_gemma` is discontinued on pub.dev (its last release is
1.11.4), and none of the old packages gets updates, security fixes included.
Move to `flutter_edge_ai`: the [migration guide](packages/flutter_edge_ai/MIGRATION.md)
lists the new name of each package.

## Reporting a vulnerability

Report it privately through GitHub: open the
[Security tab](https://github.com/DenisovAV/flutter_edge_ai/security) of this
repository and click **Report a vulnerability**. Do not open a public issue,
pull request or discussion about it.

Please include:

- the package and its version;
- the platform (Android, iOS, macOS, Linux, Windows or web) and the device or
  browser;
- the steps to reproduce it;
- what an attacker can do with it;
- a code sample, or the model or skill file that triggers it, if there is one.

## What to expect

- We confirm that we got your report within 7 days.
- We tell you our assessment within 14 days.
- How long a fix takes depends on how serious the problem is.
- When the fix is released, we publish a GitHub Security Advisory and credit
  you, unless you prefer not to be named.

Please keep the details private until the fix is released. If the fix is not
released 90 days after your report, you may publish them.

## In scope

- How the build hooks download native libraries and check them against the
  SHA-256 pinned in the package.
- Reading model files (`.litertlm`, `.tflite`, `.onnx`, `.gguf` and others),
  tokenizer and config files, and the containers and headers our code parses.
- The tools and skills of `flutter_edge_ai_agent` (text, JavaScript, native
  intents and MCP), including prompt injection that makes the agent act without
  the user's consent.
- Leaks of tokens (such as a Hugging Face token) or of user data: prompts,
  chats, documents, audio and images, including what `flutter_edge_ai_any`
  syncs between devices.
- This repository's CI and the publishing of releases (pub.dev packages and
  the native archives on GitHub Releases).

## Out of scope

- Wrong, made-up or rude answers from a model, by themselves.
- Vulnerabilities in LiteRT-LM, LiteRT, llama.cpp, ONNX Runtime, MediaPipe,
  SQLite, Qdrant and other dependencies. Report them to their authors. If one
  affects our packages, please tell us too.
- Bugs in an app that uses these packages, rather than in the packages
  themselves.

## Advice for app developers

- Download models only from sources you trust. The built-in catalogs pin each
  model to a Hugging Face commit.
- No install compares a file with a hash. An install checks a file's size
  where the expected size is known (a catalog install, or `expectedSize` on
  `fromNetwork`), but not on the web. If you need to be sure of the file,
  compare its SHA-256 with the one its publisher gives (the catalog's
  values are in [`model_registry/models/`](model_registry/models/)).
- Do not put a Hugging Face token or any other secret in the app's code or
  assets. Anything shipped in the app can be read out of it.
- Ask the user before an agent skill sends a message, shares data, spends money
  or changes anything. MCP tools go through `permissionHook`, which denies by
  default; a tool marked `alwaysAllow` skips it. For JavaScript skills,
  `schedule_notification`, intents you add or override, and
  `create_calendar_event` on desktop and web, add the check in your app. Load
  JavaScript skills only from sources you trust.
