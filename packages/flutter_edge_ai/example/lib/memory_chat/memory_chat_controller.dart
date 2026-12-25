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

/// The Memory chat screen without its widgets: one [InferenceChat], the
/// conversation's turns, long-term [memory] and saved [transcripts].
///
/// A turn recalls exchanges of earlier conversations, gives the model the
/// user's text after them ([promptWithRecall]), then remembers the exchange
/// and saves the transcript. Reopening a conversation replays its transcript
/// through [InferenceChat.clearHistory], so the model holds what the user saw
/// and none of the old recalled blocks.
final class MemoryChatController {
  MemoryChatController({
    required this.chat,
    required this.memory,
    required this.transcripts,
    String Function()? newConversationId,
    this.recallLimit = 3,
  }) : _newId = newConversationId ?? _timeId,
       _conversationId = (newConversationId ?? _timeId)();

  final InferenceChat chat;
  final MemoryChatRecall memory;
  final MemoryChatTranscripts transcripts;
  final int recallLimit;
  final String Function() _newId;

  String _conversationId;
  final _turns = <MemoryChatTurn>[];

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
  Future<MemoryChatTurn> send(
    String text, {
    void Function(List<RecalledExchange> recalled)? onRecalled,
    void Function(String partial)? onPartial,
  }) async {
    final user = text.trim();
    if (user.isEmpty) throw ArgumentError.value(text, 'text', 'is empty');
    final recalled = await memory.recall(
      user,
      currentConversationId: _conversationId,
      limit: recallLimit,
    );
    onRecalled?.call(recalled);
    await chat.addQuery(
      Message(text: promptWithRecall(user, recalled), isUser: true),
    );
    final reply = StringBuffer();
    await for (final response in chat.generateChatResponseAsync()) {
      if (response is TextResponse) {
        reply.write(response.token);
        onPartial?.call(reply.toString());
      }
    }
    final turn = MemoryChatTurn(
      user: user,
      reply: reply.toString().trim(),
      recalled: recalled,
    );
    await memory.remember(
      conversationId: _conversationId,
      turn: _turns.length,
      user: turn.user,
      reply: turn.reply,
    );
    _turns.add(turn);
    await transcripts.save(id: _conversationId, messages: transcript);
    return turn;
  }

  /// Starts a new conversation; the saved ones stay remembered.
  Future<void> newConversation() async {
    await chat.clearHistory();
    _turns.clear();
    _conversationId = _newId();
  }

  /// Reopens saved conversation [id]: its transcript is replayed into a new
  /// session, and later turns continue it.
  Future<void> open(String id) async {
    final messages = await transcripts.load(id);
    await chat.clearHistory(replayHistory: messages);
    _turns
      ..clear()
      ..addAll(_turnsOf(messages));
    _conversationId = id;
  }

  /// Deletes saved conversation [id] and everything remembered from it. The
  /// conversation on screen starts over when it is the one deleted.
  Future<void> delete(String id) async {
    await transcripts.delete(id);
    await memory.forget(id);
    if (id == _conversationId) await newConversation();
  }

  static List<MemoryChatTurn> _turnsOf(List<Message> messages) {
    final turns = <MemoryChatTurn>[];
    for (var i = 0; i + 1 < messages.length; i += 2) {
      if (messages[i].isUser && !messages[i + 1].isUser) {
        turns.add(
          MemoryChatTurn(user: messages[i].text, reply: messages[i + 1].text),
        );
      }
    }
    return turns;
  }

  static String _timeId() => 'c${DateTime.now().microsecondsSinceEpoch}';
}
