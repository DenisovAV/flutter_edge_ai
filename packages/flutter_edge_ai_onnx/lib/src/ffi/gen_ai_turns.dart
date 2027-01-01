// What each session's generator holds, turn by turn, and what a settled turn
// leaves in it (`gen_ai_worker.dart`'s `afterTurn`). Pure Dart over
// [GeneratorOps], so the rules — keep, keep a stopped exchange, rewind, and
// the rebuild from text where a rewind fails — are tested without a native
// library (`test/gen_ai_turns_test.dart`); `_FfiGenAiEngine` drives it with
// ORT-GenAI. src-only, not barrel-exported.

import 'dart:typed_data';

import '../runtime/onnx_media.dart';
import '../runtime/runtime_types.dart';
import 'gen_ai_worker.dart' show AfterTurn;

/// The calls [SessionTurns] makes on one session's live generator.
abstract interface class GeneratorOps {
  /// Tokens the generator holds (`OgaGenerator_GetSequenceCount`).
  int get length;

  /// The token at [index] (`OgaGenerator_GetSequenceData`).
  int tokenAt(int index);

  /// `OgaGenerator_RewindTo`; throws where the model cannot rewind.
  void rewindTo(int length);

  /// `OgaGenerator_AppendTokens`.
  void append(List<int> tokens);
}

/// How a turn that returned ended, from what the generator says:
/// [stopped] when it stopped on a request; else, when the generator is done,
/// [RuntimeTurnEnd.contextLimit] if it holds the whole window and
/// [RuntimeTurnEnd.endOfSequence] if not; else [RuntimeTurnEnd.outputLimit] (its cap came
/// first).
RuntimeTurnEnd classifyTurnEnd({
  required bool stopped,
  required bool done,
  required int length,
  required int contextWindow,
}) {
  if (stopped) return RuntimeTurnEnd.stopped;
  if (!done) return RuntimeTurnEnd.outputLimit;
  return length >= contextWindow
      ? RuntimeTurnEnd.contextLimit
      : RuntimeTurnEnd.endOfSequence;
}

/// Renders chat messages through the model's template, with the generation
/// prompt. A message's media ([onnxImagesKey], [onnxAudiosKey]) become the
/// template's content parts ([onnxTemplateMessages]).
typedef ChatRender = String Function(List<Map<String, Object>> messages);

/// Stands for the last reply in [continuationOf]'s render: private-use
/// characters, which no template adds and none trims.
const _replySentinel = '\u{E000}\u{E001}\u{E002}';

/// The prompt of a turn [user] on a live generator holding [history]: what
/// the template renders after the last reply, found by rendering the history
/// with that reply's content replaced by a sentinel. So nothing a template
/// puts at the start of a conversation (Qwen2.5's default system prompt, a
/// BOS) is fed again, and the reply's own end marker is in it: after an end
/// of sequence the generator does not hold the end token. Null when the
/// history does not end with a reply, the template throws, or the sentinel
/// is not rendered exactly once.
String? continuationOf(
  List<Map<String, Object>> history,
  Map<String, Object> user,
  ChatRender render,
) {
  if (history.isEmpty || history.last['role'] != 'assistant') return null;
  final String text;
  try {
    text = render([
      ...history.sublist(0, history.length - 1),
      {...history.last, 'content': _replySentinel},
      user,
    ]);
  } on Object {
    return null;
  }
  final at = text.indexOf(_replySentinel);
  if (at < 0 || text.indexOf(_replySentinel, at + 1) >= 0) return null;
  return text.substring(at + _replySentinel.length);
}

/// The prompt of a turn [user]: on a [freshGenerator], [history] and the
/// message rendered whole; on a live one holding a history, its
/// [continuationOf], else ([fellBack]) the message rendered on its own, as
/// ORT-GenAI's chat examples render every turn.
({String prompt, bool fellBack}) turnPrompt({
  required List<Map<String, Object>> history,
  required Map<String, Object> user,
  required bool freshGenerator,
  required ChatRender render,
}) {
  if (!freshGenerator && history.isNotEmpty) {
    final continuation = continuationOf(history, user, render);
    if (continuation != null) return (prompt: continuation, fellBack: false);
    return (prompt: render([user]), fellBack: true);
  }
  return (
    prompt: render([if (freshGenerator) ...history, user]),
    fellBack: false,
  );
}

/// The token a later turn's prompt starts with when it is a special token:
/// the template's own end-of-turn marker (Qwen's `<|im_end|>`, Gemma's
/// `<end_of_turn>`), which a stopped turn is closed with, whether or not the
/// export lists it as an end token. Special means listed in [specialTokens]
/// (`tokenizer.json`'s `added_tokens` marked `special`); decoding cannot
/// tell, since a SentencePiece `▁` or byte-fallback token alone decodes to
/// nothing too. The token [encode] puts before a plain text (a BOS) is never
/// the marker. In a template that closes a reply with nothing, the
/// continuation's first special token can be the next turn's start marker
/// instead. Null when the continuation cannot be told, starts with plain
/// text, or [specialTokens] is null (no readable `tokenizer.json`).
int? templateEndMarker({
  required ChatRender render,
  required List<int> Function(String text) encode,
  required Set<int>? specialTokens,
}) {
  if (specialTokens == null) return null;
  final continuation = continuationOf(
    const [
      {'role': 'user', 'content': 'a'},
      {'role': 'assistant', 'content': 'b'},
    ],
    const {'role': 'user', 'content': 'c'},
    render,
  );
  if (continuation == null) return null;
  final tokens = encode(continuation);
  if (tokens.isEmpty || !specialTokens.contains(tokens.first)) return null;
  final plain = encode('x');
  return plain.isNotEmpty && plain.first == tokens.first ? null : tokens.first;
}

/// Whether a prompt starting with [promptFirst] would feed again the end token
/// the generator already holds as its last token ([generatorLast]): a turn
/// closed with [endOfTurn] ([SessionTurns.endOfTurnToken]).
bool repeatsHeldEnd({
  required int? generatorLast,
  required int? promptFirst,
  required int? endOfTurn,
}) =>
    endOfTurn != null && generatorLast == endOfTurn && promptFirst == endOfTurn;

/// How a turn reaches its session's generator: on a [fresh] one — the
/// session has no [live] generator (a first turn, a dropped one), or the
/// turn brings media ([turnMedia]), which ORT-GenAI takes only in a
/// generator's first inputs (`Generator::SetInputs`) — and then [withMedia]
/// when the conversation holds any ([turnMedia], [historyMedia]): the whole
/// conversation goes through the multimodal processor. Any other turn is
/// text appended to the live generator, media earlier in it or not.
({bool fresh, bool withMedia}) planGenAiTurn({
  required bool live,
  required bool turnMedia,
  required bool historyMedia,
}) {
  final fresh = !live || turnMedia;
  return (fresh: fresh, withMedia: fresh && (turnMedia || historyMedia));
}

/// Each session's conversation as text, and its turn in flight.
///
/// The history mirrors what the session's generator holds — its system
/// message and every exchange in it — so a generator that had to be dropped
/// is rebuilt from it. Null keys the legacy session.
final class SessionTurns {
  SessionTurns({
    required this.contextWindow,
    this.endOfTurnToken,
    this.endOfTurnFixed = false,
    required this.onRewindFailure,
  });

  /// `max_length`: the window every generator has.
  final int contextWindow;

  /// The token that closes a finished turn, as the model last ended one —
  /// what a stopped turn is closed with. Set from genai_config.json until the
  /// model has ended a turn ([finished]).
  int? endOfTurnToken;

  /// Whether [endOfTurnToken] is the template's end marker
  /// ([templateEndMarker]), which a later turn's prompt starts with: then it
  /// stays, whatever end token a turn was sampled with, so a stopped turn is
  /// closed as the template closes a reply and the next prompt's marker is
  /// left out ([repeatsHeldEnd]). Otherwise it is genai_config.json's first
  /// end token, then the one the model last ended a turn with.
  final bool endOfTurnFixed;

  /// Called when a rewind fails, with the error; the session is then rebuilt
  /// from its history.
  final void Function(Object error) onRewindFailure;

  final Map<int?, List<Map<String, Object>>> _history = {};
  final Map<int?, int> _turnStart = {};
  final Map<int?, (Map<String, Object> user, StringBuffer reply)> _exchange =
      {};

  /// The history of [session], for a generator created now (read-only).
  List<Map<String, Object>> history(int? session) =>
      List.unmodifiable(_history[session] ?? const []);

  /// Whether a turn of [session] starts its history ([begin]): a first turn,
  /// or the first turn of the session to reach the worker at all — an earlier
  /// first turn the worker never ran (stopped while it waited) leaves no
  /// history behind, and the turn after it, sent as a continuation, would
  /// otherwise run without the system message. Every turn that reaches the
  /// worker leaves a history ([begin], [started]) until the session is
  /// forgotten ([forget]), so a later turn never starts it again.
  bool startsSession(int? session, {required bool isFirstTurn}) =>
      isFirstTurn || !_history.containsKey(session);

  /// A first turn: the history starts again from [system] and [seed].
  void begin(int? session, {String? system, List<Map<String, Object>>? seed}) {
    _exchange.remove(session);
    _turnStart.remove(session);
    _history[session] = [
      if (system?.isNotEmpty ?? false) {'role': 'system', 'content': system!},
      ...?seed,
    ];
  }

  /// The turn of [session] starts on a generator holding [length] tokens.
  void started(int? session, int length) {
    _exchange.remove(session);
    _turnStart[session] = length;
    _history[session] ??= [];
  }

  /// [user]'s prompt, with its [images] and [audios], reached the
  /// generator.
  void prefilled(
    int? session,
    String user, {
    List<Uint8List> images = const [],
    List<Uint8List> audios = const [],
  }) => _exchange[session] = (
    {
      'role': 'user',
      'content': user,
      if (images.isNotEmpty) onnxImagesKey: images,
      if (audios.isNotEmpty) onnxAudiosKey: audios,
    },
    StringBuffer(),
  );

  /// Whether [session]'s history holds an image or an audio clip: a
  /// generator created for it must be given them again
  /// (`OgaGenerator_SetInputs`).
  bool hasMedia(int? session) =>
      (_history[session] ?? const []).any(_holdsMedia);

  /// The images [session]'s history holds: what a generator created for it,
  /// for a media turn or a rebuild, is given besides the turn's own.
  int imagesHeld(int? session) =>
      onnxMediaOf(_history[session] ?? const [], onnxImagesKey).length;

  static bool _holdsMedia(Map<String, Object> message) =>
      message.containsKey(onnxImagesKey) || message.containsKey(onnxAudiosKey);

  /// A decoded piece of the reply.
  void emitted(int? session, String piece) =>
      _exchange[session]?.$2.write(piece);

  /// The turn ended on its own with [token].
  void finished(int token) {
    if (!endOfTurnFixed) endOfTurnToken = token;
  }

  /// The session is gone (released, or reset for a first turn).
  void forget(int? session) {
    _history.remove(session);
    _turnStart.remove(session);
    _exchange.remove(session);
  }

  /// Settles [session]'s last turn on [generator] (null: it has none) as
  /// [how] says. [drop] destroys the session's generator, so its next turn
  /// rebuilds it from [history]. Returns false when a rewind failed and the
  /// generator was dropped.
  bool settle(
    int? session,
    AfterTurn how, {
    required GeneratorOps? generator,
    required void Function() drop,
  }) {
    final exchange = _exchange.remove(session);
    final start = _turnStart.remove(session);
    final history = _history[session];
    final media = exchange != null && _holdsMedia(exchange.$1);
    void remember() {
      if (exchange == null || history == null) return;
      history
        ..add(exchange.$1)
        ..add({'role': 'assistant', 'content': exchange.$2.toString()});
    }

    switch (how) {
      case AfterTurn.keep:
        remember();
        return true;
      case AfterTurn.rewind:
        return _rewind(generator, start, drop, history, media: media);
      case AfterTurn.keepStopped:
        return _closeStopped(
          generator,
          start,
          exchange,
          drop,
          remember,
          history,
          takeBackWithoutText: true,
          media: media,
        );
      case AfterTurn.keepCut:
        return _closeStopped(
          generator,
          start,
          exchange,
          drop,
          remember,
          history,
          takeBackWithoutText: false,
          media: media,
        );
    }
  }

  /// [generator] back to [start], the turn gone from it and from the
  /// history. Where the model cannot rewind, it is dropped: the history
  /// (which never got the turn) rebuilds it.
  ///
  /// A first turn starts at 0, its prompt carrying the system message and a
  /// replayed seed, which only the history holds once the turn is gone. A
  /// generator rewound to 0 while [history] holds something is dropped too,
  /// else the next turn would meet an empty generator and never be given
  /// them. So is the generator of a turn that brought [media]: it was
  /// created for that turn, and the media its first inputs gave the model's
  /// state are not taken back by a rewind; the next turn creates another.
  /// A text turn on a generator rebuilt from a history with media is not
  /// [media], but that generator starts at 0 with the history, so
  /// `emptyWithHistory` drops it.
  bool _rewind(
    GeneratorOps? generator,
    int? start,
    void Function() drop,
    List<Map<String, Object>>? history, {
    bool media = false,
  }) {
    if (generator == null || start == null) return true;
    final emptyWithHistory = start == 0 && (history?.isNotEmpty ?? false);
    if (media) {
      drop();
      return true;
    }
    if (generator.length == start && !emptyWithHistory) return true;
    try {
      if (generator.length != start) generator.rewindTo(start);
      if (emptyWithHistory) drop();
      return true;
    } catch (e) {
      drop();
      onRewindFailure(e);
      return false;
    }
  }

  /// A turn cut short ([AfterTurn.keepStopped], [AfterTurn.keepCut]): its
  /// tokens stay — the
  /// prompt and the reply as far as the user saw it — closed with
  /// [endOfTurnToken], so the context is that of a turn whose reply ended
  /// there. The last token is rewound and appended again with the end token:
  /// the rewind resets a guided session's grammar, and tokens appended after
  /// a rewind are never committed into it.
  ///
  /// A generator holding the whole window — a window filled during decode —
  /// has no room for the end token: it keeps the turn as it is, and the
  /// grammar was already reset when the generator became done at
  /// max_length. Where a stop streamed no text ([takeBackWithoutText]: core's
  /// chat takes such a turn back), nothing was prefilled, or no end token is
  /// known, the turn is rewound to [start] instead — its prompt too — gone
  /// from the context and so not recorded. A turn cut by the model's limits
  /// with no text keeps its prompt, closed with the end token, as core's
  /// chat keeps its message. Where a rewind throws, the generator is dropped
  /// and the exchange recorded, so the rebuild from the history holds it.
  bool _closeStopped(
    GeneratorOps? generator,
    int? start,
    (Map<String, Object>, StringBuffer)? exchange,
    void Function() drop,
    void Function() remember,
    List<Map<String, Object>>? history, {
    required bool takeBackWithoutText,
    bool media = false,
  }) {
    if (generator == null || start == null) return true;
    final length = generator.length;
    final end = endOfTurnToken;
    // A stop that streamed no text is one core's chat takes back: nothing of
    // it stays, its prompt included.
    if (exchange == null ||
        (takeBackWithoutText && exchange.$2.isEmpty) ||
        end == null ||
        length <= start) {
      return _rewind(generator, start, drop, history, media: media);
    }
    // Rewinding one token and appending two needs one free place; an
    // AppendTokens may fill the window exactly.
    if (length >= contextWindow) {
      remember();
      return true;
    }
    try {
      final last = generator.tokenAt(length - 1);
      generator
        ..rewindTo(length - 1)
        ..append([last, end]);
      remember();
      return true;
    } catch (e) {
      // The generator may be anywhere between the two calls: rebuild it from
      // the history, which keeps the exchange.
      drop();
      remember();
      onRewindFailure(e);
      return false;
    }
  }
}
