import 'dart:convert';

import 'package:flutter_edge_ai_rag/flutter_edge_ai_rag.dart';

/// The metadata fields of a remembered exchange, which recall filters on.
final kMemoryChatFilterSchema = FilterSchema(
  fields: [
    FilterField(name: 'conversation', type: FilterFieldType.string),
    FilterField(name: 'turn', type: FilterFieldType.number),
  ],
);

/// One exchange of an earlier conversation, found for the current message.
final class RecalledExchange {
  const RecalledExchange({
    required this.conversationId,
    required this.turn,
    required this.text,
    required this.score,
    this.vectorRank,
    this.textRank,
  });

  final String conversationId;

  /// The exchange's place in its conversation, from 0.
  final int turn;

  /// The exchange as stored: `User: …` then `Assistant: …`.
  final String text;

  /// Its reciprocal-rank-fusion score.
  final double score;

  /// Its rank in each leg of the hybrid search, null where that leg did not
  /// find it.
  final int? vectorRank;
  final int? textRank;
}

/// Long-term memory across conversations: every finished exchange (the
/// user's message and the reply) is a document of a text [RagIndex] with
/// text search on, and recall is a hybrid search over the other
/// conversations. The model is given the recalled text, not its old context,
/// so this works on every engine.
final class MemoryChatRecall {
  MemoryChatRecall(this.index) {
    if (index.documents != EmbeddingModality.text) {
      throw ArgumentError.value(
        index.documents,
        'index',
        'must hold text documents',
      );
    }
  }

  /// Opened with [kMemoryChatFilterSchema] and `enableTextSearch: true`.
  final RagIndex index;

  /// The id of exchange [turn] of [conversationId].
  static String exchangeId(String conversationId, int turn) =>
      '$conversationId#$turn';

  /// The stored text of an exchange.
  static String exchangeText(String user, String reply) =>
      'User: ${user.trim()}\nAssistant: ${reply.trim()}';

  /// Remembers exchange [turn] of [conversationId]. Remembering a turn again
  /// replaces it.
  Future<void> remember({
    required String conversationId,
    required int turn,
    required String user,
    required String reply,
  }) {
    final text = exchangeText(user, reply);
    return index.add(
      id: exchangeId(conversationId, turn),
      document: EmbeddingInput(text: text),
      content: text,
      metadata: jsonEncode({'conversation': conversationId, 'turn': turn}),
    );
  }

  /// The [limit] exchanges of other conversations that best match [query],
  /// best first. [currentConversationId]'s own exchanges are never returned:
  /// the model already has them in its context.
  Future<List<RecalledExchange>> recall(
    String query, {
    required String currentConversationId,
    int limit = 3,
  }) async {
    if (query.trim().isEmpty) return const [];
    final hits = await index.searchHybrid(
      text: query,
      topK: limit,
      filter: Filter(
        mustNot: [
          FieldEquals(key: 'conversation', value: currentConversationId),
        ],
      ),
    );
    return [
      for (final hit in hits)
        if (_metadataOf(hit.metadata) case (final conversation, final turn))
          RecalledExchange(
            conversationId: conversation,
            turn: turn,
            text: hit.content,
            score: hit.rrfScore,
            vectorRank: hit.vectorRank,
            textRank: hit.textRank,
          ),
    ];
  }

  /// Forgets every exchange of [conversationId]; returns how many.
  Future<int> forget(String conversationId) => index.removeWhere(
    Filter(
      must: [FieldEquals(key: 'conversation', value: conversationId)],
    ),
  );

  static (String, int)? _metadataOf(String? metadata) {
    if (metadata == null) return null;
    final json = jsonDecode(metadata);
    if (json case {
      'conversation': final String conversation,
      'turn': final num turn,
    }) {
      return (conversation, turn.toInt());
    }
    return null;
  }
}

/// The message the model is given for [userText]: the recalled exchanges as
/// a short block first, then the user's own text. Without [recalled] it is
/// [userText] alone.
String promptWithRecall(String userText, List<RecalledExchange> recalled) {
  if (recalled.isEmpty) return userText;
  final notes = [
    for (final exchange in recalled) '- ${exchange.text.replaceAll('\n', ' ')}',
  ].join('\n');
  return 'From earlier conversations (use them only if they help):\n'
      '$notes\n\n'
      '$userText';
}
