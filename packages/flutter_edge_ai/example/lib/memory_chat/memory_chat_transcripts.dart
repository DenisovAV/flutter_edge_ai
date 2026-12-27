import 'dart:convert';

import 'package:flutter_edge_ai/flutter_edge_ai.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../constants/app_keys.dart';

/// A saved conversation, as the list of saved conversations shows it.
final class SavedConversation {
  const SavedConversation({
    required this.id,
    required this.title,
    required this.updatedAt,
    required this.messageCount,
  });

  final String id;
  final String title;
  final DateTime updatedAt;
  final int messageCount;

  Map<String, Object?> toJson() => {
    'id': id,
    'title': title,
    'updatedAt': updatedAt.toUtc().toIso8601String(),
    'messageCount': messageCount,
  };

  /// A [FormatException] for anything [toJson] does not write.
  static SavedConversation fromJson(Object? json) {
    if (json case {
      'id': final String id,
      'title': final String title,
      'updatedAt': final String updatedAt,
      'messageCount': final int messageCount,
    }) {
      return SavedConversation(
        id: id,
        title: title,
        updatedAt: DateTime.parse(updatedAt),
        messageCount: messageCount,
      );
    }
    throw FormatException('not a saved conversation', json);
  }
}

/// Where the screen keeps its saved transcripts: a string per key.
abstract interface class MemoryChatKeyValueStore {
  Future<String?> read(String key);
  Future<void> write(String key, String value);
  Future<void> delete(String key);
}

/// Saved conversations: each transcript is what the user saw (their own
/// messages and the replies), written with [MessageTranscriptCodec]. It is
/// not the model's context: the recalled snippets a turn was given are not
/// in it, and reopening replays it into a new session.
///
/// The app keeps each transcript as one shared-preferences string, rewritten
/// on every turn: enough for an example, while a real app would keep them
/// in files.
final class MemoryChatTranscripts {
  /// The saved conversations of embedding space [profileId]: each space has
  /// its own list, as it has its own memory, so "Delete and forget" always
  /// reaches the memory of everything it lists.
  MemoryChatTranscripts(this._store, {required this.profileId}) {
    if (profileId.isEmpty) {
      throw ArgumentError.value(profileId, 'profileId', 'must not be empty');
    }
  }

  final MemoryChatKeyValueStore _store;
  final String profileId;

  // Text only: the codec's media would go inline as base64.
  static const _codec = MessageTranscriptCodec();

  /// The saved conversations, the most recently updated first.
  Future<List<SavedConversation>> list() async {
    final json = await _store.read(_listKey);
    if (json == null || json.isEmpty) return const [];
    final saved = jsonDecode(json);
    if (saved is! List) {
      throw const FormatException('the saved conversation list is not a list');
    }
    final conversations = <SavedConversation>[];
    for (final (i, entry) in saved.indexed) {
      try {
        conversations.add(SavedConversation.fromJson(entry));
      } on FormatException catch (e) {
        throw FormatException(
          'saved conversation $i of the list: ${e.message}',
          e.source,
        );
      }
    }
    conversations.sort((a, b) => b.updatedAt.compareTo(a.updatedAt));
    return conversations;
  }

  /// Saves [messages] as conversation [id], replacing what it held.
  Future<SavedConversation> save({
    required String id,
    required List<Message> messages,
    DateTime? now,
  }) async {
    final transcript = await _codec.encode(messages);
    await _store.write(_transcriptKey(id), jsonEncode(transcript));
    final saved = SavedConversation(
      id: id,
      title: titleOf(messages),
      updatedAt: now ?? DateTime.now(),
      messageCount: messages.length,
    );
    await _writeList([
      for (final other in await list())
        if (other.id != id) other,
      saved,
    ]);
    return saved;
  }

  /// The messages of conversation [id]. A transcript that is missing or does
  /// not decode is a [FormatException], never an empty conversation.
  Future<List<Message>> load(String id) async {
    final json = await _store.read(_transcriptKey(id));
    if (json == null) {
      throw FormatException('conversation $id has no saved transcript');
    }
    return _codec.decode(jsonDecode(json));
  }

  /// Deletes conversation [id] and its transcript.
  Future<void> delete(String id) async {
    await _store.delete(_transcriptKey(id));
    await _writeList([
      for (final other in await list())
        if (other.id != id) other,
    ]);
  }

  /// The first user message, cut to a line of 60 characters (never inside
  /// a surrogate pair).
  static String titleOf(List<Message> messages) {
    final first = messages.where((m) => m.isUser).firstOrNull?.text.trim();
    if (first == null || first.isEmpty) return 'Untitled conversation';
    final line = first.split('\n').first.runes;
    return line.length <= 60
        ? String.fromCharCodes(line)
        : '${String.fromCharCodes(line.take(57))}...';
  }

  Future<void> _writeList(List<SavedConversation> conversations) => _store
      .write(_listKey, jsonEncode([for (final c in conversations) c.toJson()]));

  // U+001F, which no profile id may contain, ends the profile id.
  String get _listKey => '${AppKeys.memoryChatConversations}\u001F$profileId';

  String _transcriptKey(String id) =>
      '${AppKeys.memoryChatTranscriptPrefix}$profileId\u001F$id';
}

/// [MemoryChatKeyValueStore] over the app's shared preferences.
final class PreferencesMemoryChatStore implements MemoryChatKeyValueStore {
  const PreferencesMemoryChatStore();

  @override
  Future<String?> read(String key) async =>
      (await SharedPreferences.getInstance()).getString(key);

  @override
  Future<void> write(String key, String value) async {
    final saved = await (await SharedPreferences.getInstance()).setString(
      key,
      value,
    );
    if (!saved) throw StateError('Could not save $key.');
  }

  @override
  Future<void> delete(String key) async {
    final removed = await (await SharedPreferences.getInstance()).remove(key);
    if (!removed) throw StateError('Could not delete $key.');
  }
}
