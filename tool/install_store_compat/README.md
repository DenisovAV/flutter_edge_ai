# Install-store compatibility harness

Design 18.2 (install storage v2, PR 1): an upgrade from the published 2.8.0
to 2.9.0 over a real 2.8.0 state, then a downgrade back and a re-upgrade, for
the four roles 2.8.0 knows (inference, embedding, STT, TTS). The steps are in
`run_downgrade_harness.sh`.

- `train/` — this checkout's `flutter_edge_ai`.
- `published/` — `flutter_edge_ai: 2.8.0` from pub.dev, exactly.
- `support_common.dart` — the file-backed SharedPreferences store, the
  path_provider stand-in and the specs both sides install; each side's
  `test/support.dart` is a copy with a header line, checked by the script.

Run `tool/install_store_compat/run_downgrade_harness.sh`. Neither side is a
workspace member.
