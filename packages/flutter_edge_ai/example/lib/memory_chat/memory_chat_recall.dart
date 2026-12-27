import 'dart:convert';

import 'package:flutter_edge_ai_rag/flutter_edge_ai_rag.dart';

/// The metadata fields of a remembered exchange, which recall filters on.
final kMemoryChatFilterSchema = FilterSchema(
  fields: [FilterField(name: 'conversation', type: FilterFieldType.string)],
);

/// The longest snippet of one recalled exchange the model is given, in
/// characters: three of them must leave room in a 1024-token context.
const kMemoryChatSnippetLength = 300;

/// One exchange of an earlier conversation, found for the current message.
final class RecalledExchange {
  const RecalledExchange({
    required this.conversationId,
    required this.turn,
    required this.text,
    required this.score,
    this.vectorRank,
    this.textRank,
    this.vectorSimilarity,
  });

  factory RecalledExchange.fromHit(HybridSearchResult hit) {
    final (conversation, turn) = MemoryChatRecall._metadataOf(hit);
    return RecalledExchange(
      conversationId: conversation,
      turn: turn,
      text: hit.content,
      score: hit.rrfScore,
      vectorRank: hit.vectorRank,
      textRank: hit.textRank,
      vectorSimilarity: hit.vectorSimilarity,
    );
  }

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

  /// Cosine similarity to the message, null where the vector leg did not
  /// find it.
  final double? vectorSimilarity;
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
  /// `RagIndex` exposes neither, so they are not checked here: an index
  /// without the schema fails the first recall with an [ArgumentError]
  /// naming `conversation`, one without text search with a [StateError].
  final RagIndex index;

  /// The id of exchange [turn] of [conversationId].
  static String exchangeId(String conversationId, int turn) =>
      '$conversationId#$turn';

  /// The stored text of an exchange.
  static String exchangeText(String user, String reply) =>
      'User: ${user.trim()}\nAssistant: ${reply.trim()}';

  /// Remembers exchange [turn] of [conversationId]. Remembering a turn again
  /// replaces it. Flushed before it returns: on the web a write is not on
  /// disk until then.
  Future<void> remember({
    required String conversationId,
    required int turn,
    required String user,
    required String reply,
  }) async {
    final text = exchangeText(user, reply);
    await index.add(
      id: exchangeId(conversationId, turn),
      document: EmbeddingInput(text: text),
      content: text,
      metadata: jsonEncode({'conversation': conversationId, 'turn': turn}),
    );
    await index.flush();
  }

  /// The [limit] exchanges of other conversations that best match [query],
  /// best first. [currentConversationId]'s own exchanges are never returned:
  /// the model already has them in its context.
  Future<List<RecalledExchange>> recall(
    String query, {
    required String currentConversationId,
    int limit = 3,
  }) async {
    if (limit <= 0) {
      throw ArgumentError.value(limit, 'limit', 'must be greater than 0');
    }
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
    return [for (final hit in hits) RecalledExchange.fromHit(hit)];
  }

  /// Forgets every exchange of [conversationId] in this index (this
  /// embedding space); returns how many. Flushed before it returns.
  Future<int> forget(String conversationId) async {
    final removed = await index.removeWhere(
      Filter(
        must: [FieldEquals(key: 'conversation', value: conversationId)],
      ),
    );
    await index.flush();
    return removed;
  }

  /// [remember] writes both fields on every exchange: anything else in the
  /// index is corruption, never a hit to drop.
  static (String, int) _metadataOf(HybridSearchResult hit) {
    final metadata = hit.metadata;
    if (metadata != null) {
      if (jsonDecode(metadata) case {
        'conversation': final String conversation,
        'turn': final int turn,
      }) {
        return (conversation, turn);
      }
    }
    throw FormatException(
      'remembered exchange ${hit.id} has no conversation and turn',
      metadata,
    );
  }
}

/// The message the model is given for [userText]: the recalled exchanges as
/// a short block first, then the user's own text. Without [recalled] it is
/// [userText] alone.
String promptWithRecall(String userText, List<RecalledExchange> recalled) {
  if (recalled.isEmpty) return userText;
  final notes = [
    for (final exchange in recalled) '- ${_snippet(exchange.text)}',
  ].join('\n');
  return 'From earlier conversations (use them only if they help):\n'
      '$notes\n\n'
      '$userText';
}

/// [text] on one line, cut to [kMemoryChatSnippetLength] characters (never
/// inside a surrogate pair).
String _snippet(String text) {
  final line = text.replaceAll('\n', ' ');
  final runes = line.runes;
  if (runes.length <= kMemoryChatSnippetLength) return line;
  return '${String.fromCharCodes(runes.take(kMemoryChatSnippetLength - 3))}...';
}
