// The tests' seams of `OnnxSttBackend` (src-only: the barrel does not export
// this file, so they are not part of the package's API; set them only from
// `test/`). Each is read once per `createModel`; a test sets it and resets
// it to null in a teardown.

import 'dart:ffi' show Abi;

import 'package:flutter_edge_ai/engine.dart' show PreferredBackend;

import 'ffi/gen_ai_stt_worker.dart' show GenAiSttClient;

/// Builds the client of each load attempt in place of a real worker.
GenAiSttClient Function()? debugOnnxSttClientFactory;

/// The hosts and backends speech-to-text has passed its runs on, in place
/// of the measured ones.
Map<Abi, Set<PreferredBackend>>? debugOnnxSttVerifiedHosts;

/// The host ABI and platform, in place of this one's.
(Abi, String)? debugOnnxSttHost;
