import 'package:flutter_edge_ai/flutter_edge_ai.dart';

import 'memory_chat_recall.dart';
import 'memory_chat_transcripts.dart';

/// One exchange of the conversation on screen.
final class MemoryChatTurn {
  const MemoryChatTurn({
    required this.user,
    required this.reply,
    this.recalled = const [],
  });

  /// What the user typed; the model was given it after the recalled block.
  final String user;
  final String reply;

  /// What recall gave the model for this turn. Empty for a turn of a reopened
  /// conversation: the saved transcript is what the user saw, not the model's
  /// prompts.
  final List<RecalledExchange> recalled;
}

/// The part of [InferenceChat] the controller drives; tests pass a fake.
abstract interface class MemoryChatModel {
  Future<void> addQuery(Message message);
  Stream<ModelResponse> generateChatResponseAsync();
  Future<void> clearHistory({List<Message>? replayHistory});
  Future<void> close();
}

/// [MemoryChatModel] over a real chat.
final class InferenceChatModel implements MemoryChatModel {
  const InferenceChatModel(this.chat);

  final InferenceChat chat;

  @override
  Future<void> addQuery(Message message) => chat.addQuery(message);

  @override
  Stream<ModelResponse> generateChatResponseAsync() =>
      chat.generateChatResponseAsync();

  @override
  Future<void> clearHistory({List<Message>? replayHistory}) =>
      chat.clearHistory(replayHistory: replayHistory);

  @override
  Future<void> close() => chat.close();
}

/// A turn the user saw that was not saved or not remembered: it stays on
/// screen and in the model's context.
final class MemoryChatTurnNotKeptException implements Exception {
  const MemoryChatTurnNotKeptException(this.what, this.cause);

  /// `saved, so not remembered` (a turn no list shows is never
  /// remembered) or `remembered`.
  final String what;
  final Object cause;

  @override
  String toString() => 'The reply was not $what: $cause';
}

/// The Memory chat screen without its widgets: one chat, the conversation's
/// turns, long-term [memory] and saved [transcripts].
///
/// A turn recalls exchanges of earlier conversations, gives the model the
/// user's text after them ([promptWithRecall]), then saves the transcript and
/// remembers the exchange. Reopening a conversation replays its transcript
/// through `clearHistory(replayHistory:)`, so the model holds what the user
/// saw and none of the old recalled blocks.
///
/// The chat, the turns and the transcript agree after every call, also one
/// that throws: a turn that fails before its reply is kept puts the chat back
/// to the transcript.
final class MemoryChatController {
  MemoryChatController({
    required this.chat,
    required this.memory,
    required this.transcripts,
    String Function()? newConversationId,
    this.recallLimit = 3,
  }) : _newId = newConversationId ?? _timeId {
    if (recallLimit <= 0) {
      throw ArgumentError.value(
        recallLimit,
        'recallLimit',
        'must be greater than 0',
      );
    }
    _conversationId = _newId();
  }

  final MemoryChatModel chat;
  final MemoryChatRecall memory;
  final MemoryChatTranscripts transcripts;
  final int recallLimit;
  final String Function() _newId;

  late String _conversationId;
  final _turns = <MemoryChatTurn>[];
  var _closed = false;

  /// The clearHistory running now: [close] waits for it, since core's
  /// restart opens a new session even on a chat closed meanwhile.
  Future<void>? _clearing;

  /// Whether [close] was called.
  bool get isClosed => _closed;

  String get conversationId => _conversationId;
  List<MemoryChatTurn> get turns => List.unmodifiable(_turns);

  /// What the user saw, as messages: the transcript that is saved.
  List<Message> get transcript => [
    for (final turn in _turns) ...[
      Message(text: turn.user, isUser: true),
      Message(text: turn.reply),
    ],
  ];

  /// Answers [text]; [onRecalled] hears what recall found before the model
  /// runs, [onPartial] the reply as it streams. Returns the finished turn.
  ///
  /// A failed recall or reply (an empty one included) leaves nothing
  /// changed. A turn whose transcript save or memory write fails stays, and
  /// [MemoryChatTurnNotKeptException] says which.
  Future<MemoryChatTurn> send(
    String text, {
    void Function(List<RecalledExchange> recalled)? onRecalled,
    void Function(String partial)? onPartial,
  }) async {
    _ensureOpen();
    final user = text.trim();
    if (user.isEmpty) throw ArgumentError.value(text, 'text', 'is empty');
    final recalled = await memory.recall(
      user,
      currentConversationId: _conversationId,
      limit: recallLimit,
    );
    // Closed while recall ran: the turn must not reach the closed chat.
    _ensureOpen();
    onRecalled?.call(recalled);

    final String reply;
    try {
      await chat.addQuery(
        Message(text: promptWithRecall(user, recalled), isUser: true),
      );
      final buffer = StringBuffer();
      await for (final response in chat.generateChatResponseAsync()) {
        if (response is TextResponse) {
          buffer.write(response.token);
          onPartial?.call(buffer.toString());
        }
      }
      // An engine that reports no turn end just ends the stream on a close.
      if (_closed) {
        throw StateError('The memory chat was closed during the reply.');
      }
      reply = buffer.toString().trim();
      if (reply.isEmpty) throw StateError('The model gave an empty reply.');
    } catch (error, stack) {
      await _restoreChat(error, stack);
      rethrow;
    }

    final turn = MemoryChatTurn(user: user, reply: reply, recalled: recalled);
    final number = _turns.length;
    _turns.add(turn);
    // Remembered only once saved: a conversation that is not in the saved
    // list cannot be deleted, so nothing of it may be recalled.
    try {
      await transcripts.save(id: _conversationId, messages: transcript);
    } catch (e) {
      throw MemoryChatTurnNotKeptException('saved, so not remembered', e);
    }
    try {
      await memory.remember(
        conversationId: _conversationId,
        turn: number,
        user: user,
        reply: reply,
      );
    } catch (e) {
      throw MemoryChatTurnNotKeptException('remembered', e);
    }
    return turn;
  }

  /// Starts a new conversation; the saved ones stay remembered.
  Future<void> newConversation() async {
    _ensureOpen();
    try {
      await _clearHistory();
    } finally {
      // clearHistory resets the history before anything that can fail.
      _turns.clear();
      _conversationId = _newId();
    }
  }

  /// Reopens saved conversation [id]: its transcript is replayed into a new
  /// session, and later turns continue it. A transcript that does not read
  /// changes nothing; a replay that fails leaves a new, empty conversation.
  Future<void> open(String id) async {
    _ensureOpen();
    final messages = await transcripts.load(id);
    // Closed while the transcript loaded: a replay now would open a session
    // on the closed chat.
    _ensureOpen();
    final turns = _turnsOf(id, messages);
    try {
      await _clearHistory(replayHistory: messages);
    } catch (_) {
      _turns.clear();
      _conversationId = _newId();
      rethrow;
    }
    _turns
      ..clear()
      ..addAll(turns);
    _conversationId = id;
  }

  /// Forgets saved conversation [id], then deletes its transcript, so a
  /// failed forget leaves it listed and deletable again. The conversation on
  /// screen starts over when it is the one deleted.
  Future<void> delete(String id) async {
    _ensureOpen();
    await memory.forget(id);
    await transcripts.delete(id);
    if (id == _conversationId) await newConversation();
  }

  /// Closes the chat. A turn still running then fails without restoring
  /// it: a closed chat has nothing to restore, and a replay would open a
  /// session nobody closes.
  Future<void> close() async {
    _closed = true;
    try {
      await _clearing;
    } catch (_) {
      // Its error is the call's that started it.
    }
    await chat.close();
  }

  void _ensureOpen() {
    if (_closed) throw StateError('The memory chat is closed.');
  }

  Future<void> _clearHistory({List<Message>? replayHistory}) {
    final clearing = chat.clearHistory(replayHistory: replayHistory);
    _clearing = clearing;
    return clearing;
  }

  /// Puts the chat back to [transcript] after a failed turn, so the model
  /// holds no exchange the user does not see. This drops the recalled blocks
  /// of the earlier turns from the model's context, as reopening does. (On
  /// an engine failure core already took the message back; an empty reply it
  /// keeps.)
  Future<void> _restoreChat(Object error, StackTrace stack) async {
    if (_closed) return;
    try {
      await _clearHistory(replayHistory: transcript);
    } catch (restoreError) {
      // Core left the chat on a new, empty session: so is the screen.
      _turns.clear();
      _conversationId = _newId();
      Error.throwWithStackTrace(
        StateError(
          '$error; the conversation could not be restored afterwards: '
          '$restoreError',
        ),
        stack,
      );
    }
  }

  /// [messages] as turns: user, reply, user, reply. Anything else is not a
  /// transcript this controller saved.
  static List<MemoryChatTurn> _turnsOf(String id, List<Message> messages) {
    if (messages.length.isOdd) {
      throw FormatException(
        'conversation $id has ${messages.length} messages, not pairs',
      );
    }
    return [
      for (var i = 0; i < messages.length; i += 2)
        if (messages[i].isUser && !messages[i + 1].isUser)
          MemoryChatTurn(user: messages[i].text, reply: messages[i + 1].text)
        else
          throw FormatException(
            'message ${i + 1} of conversation $id does not start an exchange',
          ),
    ];
  }

  static String _timeId() => 'c${DateTime.now().microsecondsSinceEpoch}';
}
