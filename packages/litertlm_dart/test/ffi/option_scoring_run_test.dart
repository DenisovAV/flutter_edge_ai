// The native calls of one scoring run (option_scoring_ffi.dart) against a
// small C library that logs them: the client passes `sessionPerTarget` on, a
// stop between targets starts no further session, and a session is deleted
// when its prefill or its scoring fails. Compiled with the host's `cc`;
// skipped where there is none. The real scores are
// test/api/score_targets_native_test.dart's (opt-in).
@TestOn('vm')
library;

import 'dart:ffi';
import 'dart:io';

import 'package:ffi/ffi.dart';
import 'package:litertlm_dart/internal_io.dart'
    show ScoringCancelledException, ScoringRun;
import 'package:litertlm_dart/litertlm_dart.dart' show LiteRtLmNativeException;
import 'package:litertlm_dart/src/ffi/litert_lm_client.dart';
import 'package:litertlm_dart/src/ffi/litert_lm_library.dart';
import 'package:litertlm_dart/src/ffi/option_scoring_ffi.dart';
import 'package:test/test.dart';

/// The C API scoring calls: each session call is appended to `fake_log` as
/// `name<session number>`. `fake_fail` names a call that fails; a scoring
/// sets `*fake_stop` when that is given.
const _source = r'''
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>

char fake_log[4096];
char fake_fail[64];
int32_t* fake_stop;
static intptr_t sessions;
static float score = -1.0f;
static int object;

static unsigned int called(const char* name, void* session) {
  size_t n = strlen(fake_log);
  snprintf(fake_log + n, sizeof(fake_log) - n, "%s%s%d", n ? " " : "", name,
           (int)(intptr_t)session);
  return strcmp(fake_fail, name) == 0 ? 13 : 0;
}
static unsigned int make(void** out) { *out = &object; return 0; }

void litert_lm_clear_last_error(void) {}
const char* litert_lm_get_last_error_message(void) { return "fake failure"; }
unsigned int litert_lm_session_config_create(void** out) { return make(out); }
unsigned int litert_lm_session_config_set_apply_prompt_template(void* c, bool v) { return 0; }
unsigned int litert_lm_session_config_set_sampler_params(void* c, void* s) { return 0; }
void litert_lm_session_config_delete(void* c) {}
unsigned int litert_lm_sampler_params_create(unsigned int type, void** out) { return make(out); }
unsigned int litert_lm_sampler_params_set_top_k(void* s, int32_t v) { return 0; }
unsigned int litert_lm_sampler_params_set_top_p(void* s, float v) { return 0; }
unsigned int litert_lm_sampler_params_set_temperature(void* s, float v) { return 0; }
unsigned int litert_lm_sampler_params_set_seed(void* s, int32_t v) { return 0; }
void litert_lm_sampler_params_delete(void* s) {}
unsigned int litert_lm_input_data_create(unsigned int type, const void* d, size_t n, void** out) { return make(out); }
void litert_lm_input_data_delete(void* d) {}

unsigned int litert_lm_engine_create_session(void* engine, void* config, void** out) {
  *out = (void*)++sessions;
  return called("open", *out);
}
unsigned int litert_lm_session_run_prefill(void* s, void** inputs, size_t n) { return called("prefill", s); }
unsigned int litert_lm_session_save_checkpoint(void* s, const char* label) { return called("save", s); }
unsigned int litert_lm_session_rewind_to_checkpoint(void* s, const char* label) { return called("rewind", s); }
unsigned int litert_lm_session_run_text_scoring(void* s, const char** t, size_t n, bool lengths, void** out) {
  if (fake_stop) *fake_stop = 1;
  *out = &object;
  return called("score", s);
}
unsigned int litert_lm_responses_get_num_token_scores_at(void* r, size_t i, size_t* out) { *out = 1; return 0; }
unsigned int litert_lm_responses_get_token_scores_at(void* r, size_t i, const float** out) { *out = &score; return 0; }
void litert_lm_responses_delete(void* r) {}
void litert_lm_session_delete(void* s) { called("delete", s); }
''';

/// Compiles [_source] into [dir] and returns the library's path.
String _compile(Directory dir) {
  final source = File('${dir.path}/fake.c')..writeAsStringSync(_source);
  final out = '${dir.path}/libfake_scoring';
  final r = Process.runSync('cc', [
    '-shared',
    '-fPIC',
    '-w',
    source.path,
    '-o',
    out,
  ]);
  if (r.exitCode != 0) fail('cc failed: ${r.stderr}');
  return out;
}

/// Whether the host has `cc`; Windows' is not one this command line fits.
bool _hasCc() {
  if (Platform.isWindows) return false;
  try {
    return Process.runSync('cc', ['--version']).exitCode == 0;
  } on ProcessException {
    return false;
  }
}

/// A fresh fake library, opened by every scoring call of the current test.
final class _Fake {
  _Fake() {
    final dir = Directory.systemTemp.createTempSync('fake_scoring');
    addTearDown(() => dir.deleteSync(recursive: true));
    _library = DynamicLibrary.open(_compile(dir));
    debugLiteRtLmLibraryOpener = (_) => _library;
    // Inline: a spawned isolate has no test opener.
    debugLibraryCallOffMainIsolate = <R>(work) async => await work();
    addTearDown(() {
      debugLiteRtLmLibraryOpener = null;
      debugLibraryCallOffMainIsolate = null;
    });
  }

  late final DynamicLibrary _library;
  late final Pointer<Int32> stop = calloc<Int32>();

  /// The session calls so far, in order.
  List<String> get calls =>
      _library.lookup<Utf8>('fake_log').toDartString().split(' ');

  /// Makes the C call logged as [name] fail.
  void fail(String name) {
    final bytes = _library.lookup<Uint8>('fake_fail').asTypedList(64);
    bytes.setAll(0, [...name.codeUnits, 0]);
  }

  /// Makes a scoring ask for a stop, as a cancel during it does.
  void stopWhileScoring() =>
      _library.lookup<Pointer<Int32>>('fake_stop').value = stop;

  Future<ScoringRun> run({required bool sessionPerTarget}) async {
    try {
      return await scoreTargetsOffMainIsolate(
        engineAddr: 0x10,
        prompt: 'p',
        targets: const ['a', 'b'],
        stopFlagAddr: stop.address,
        library: LiteRtLmLibrary.own,
        sessionPerTarget: sessionPerTarget,
      );
    } finally {
      calloc.free(stop);
    }
  }
}

void main() {
  final skip = _hasCc() ? null : 'no usable `cc` on this host';

  group('a scoring run', skip: skip, () {
    test('of the client rewinds one session by default, and opens one per '
        'target with sessionPerTarget', () async {
      for (final (sessionPerTarget, calls) in [
        (
          false,
          ['open1', 'prefill1', 'save1', 'score1', 'rewind1', 'score1'] +
              ['delete1'],
        ),
        (
          true,
          ['open1', 'prefill1', 'score1', 'delete1'] +
              ['open2', 'prefill2', 'score2', 'delete2'],
        ),
      ]) {
        final fake = _Fake();
        final client = LiteRtLmFfiClient()
          // Marks the client as holding an engine, a fake address.
          ..streamForTest(freeString: (_) {}, destroyProxy: (_) {});
        final run = await client.scoreTargets('p', [
          'a',
          'b',
        ], sessionPerTarget: sessionPerTarget);
        expect(run.tokenScores, [
          [-1.0],
          [-1.0],
        ]);
        expect(fake.calls, calls, reason: 'sessionPerTarget=$sessionPerTarget');
      }
    });

    test('with a session per target, stopped while the first target scores, '
        'opens no second session', () async {
      final fake = _Fake()..stopWhileScoring();
      await expectLater(
        fake.run(sessionPerTarget: true),
        throwsA(isA<ScoringCancelledException>()),
      );
      expect(fake.calls, ['open1', 'prefill1', 'score1', 'delete1']);
    });

    for (final (failing, calls) in [
      ('prefill', ['open1', 'prefill1', 'delete1']),
      ('score', ['open1', 'prefill1', 'score1', 'delete1']),
    ]) {
      test('with a session per target deletes the session whose $failing '
          'failed, and goes no further', () async {
        final fake = _Fake()..fail(failing);
        await expectLater(
          fake.run(sessionPerTarget: true),
          throwsA(isA<LiteRtLmNativeException>()),
        );
        expect(fake.calls, calls);
      });
    }
  });
}
