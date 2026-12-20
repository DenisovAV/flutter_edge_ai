// Messages, their parts, tool declarations and calls: LiteRT-LM's Kotlin and
// Swift `Message`, `Content`, `ToolCall`, with the Conversation API JSON they
// are sent and read as (`messageJson`, `messageFromJson`), internal.

import 'dart:async' show FutureOr;
import 'dart:convert' show base64Encode, jsonDecode, jsonEncode;
import 'dart:typed_data' show Uint8List;

import 'package:meta/meta.dart' show immutable;

/// Who said a message.
enum Role {
  system('system'),
  user('user'),
  model('assistant'),
  tool('tool');

  const Role(this.wireName);

  /// The `role` of the Conversation API JSON.
  final String wireName;

  static Role _fromWire(Object? name) => switch (name) {
    'system' => Role.system,
    'user' => Role.user,
    'tool' => Role.tool,
    _ => Role.model,
  };
}

/// Executor stats reported on the end-of-turn [Message]: LiteRT-LM's
/// `ExecutorStats` (Kotlin/Swift/JS 0.21.0).
@immutable
final class ExecutorStats {
  ExecutorStats({
    this.moduleName = '',
    Map<String, double> metrics = const {},
    Map<String, int> latenciesInMicroseconds = const {},
    List<ExecutorStats> substats = const [],
  }) : metrics = Map.unmodifiable(metrics),
       latenciesInMicroseconds = Map.unmodifiable(latenciesInMicroseconds),
       substats = List.unmodifiable(substats);

  final String moduleName;
  final Map<String, double> metrics;
  final Map<String, int> latenciesInMicroseconds;
  final List<ExecutorStats> substats;

  @override
  bool operator ==(Object other) {
    if (identical(this, other)) return true;
    if (other is! ExecutorStats ||
        other.moduleName != moduleName ||
        other.metrics.length != metrics.length ||
        other.latenciesInMicroseconds.length !=
            latenciesInMicroseconds.length ||
        other.substats.length != substats.length) {
      return false;
    }
    for (final entry in metrics.entries) {
      if (other.metrics[entry.key] != entry.value) return false;
    }
    for (final entry in latenciesInMicroseconds.entries) {
      if (other.latenciesInMicroseconds[entry.key] != entry.value) return false;
    }
    for (var i = 0; i < substats.length; i++) {
      if (other.substats[i] != substats[i]) return false;
    }
    return true;
  }

  @override
  int get hashCode => Object.hash(
    moduleName,
    Object.hashAllUnordered(
      metrics.entries.map((e) => Object.hash(e.key, e.value)),
    ),
    Object.hashAllUnordered(
      latenciesInMicroseconds.entries.map((e) => Object.hash(e.key, e.value)),
    ),
    Object.hashAll(substats),
  );

  @override
  String toString() =>
      'ExecutorStats(moduleName: $moduleName, metrics: $metrics, '
      'latenciesInMicroseconds: $latenciesInMicroseconds, '
      'substats: $substats)';
}

/// One message: its [role], its parts in order, the calls a model reply
/// made, its channel contents (a reply's thought is `channels['thought']`),
/// and on an end-of-turn message [finishReason] and [executorStats].
///
/// A streamed reply arrives as several messages, each a piece of it, ending
/// with a content-less message carrying [finishReason] (and optional
/// [executorStats]) when reported by the runtime.
@immutable
final class Message {
  Message({
    required this.role,
    List<Content> contents = const [],
    List<ToolCall> toolCalls = const [],
    Map<String, String> channels = const {},
    this.finishReason,
    this.executorStats,
  }) : contents = List.unmodifiable(contents),
       toolCalls = List.unmodifiable(toolCalls),
       channels = Map.unmodifiable(channels);

  /// A user message of [text] alone.
  factory Message.user(String text) =>
      Message(role: Role.user, contents: [Content.text(text)]);

  /// A model reply of [text] alone (for history).
  factory Message.model(String text) =>
      Message(role: Role.model, contents: [Content.text(text)]);

  /// A system message of [text].
  factory Message.system(String text) =>
      Message(role: Role.system, contents: [Content.text(text)]);

  /// The answer to a reply's tool calls: one [ToolResponseContent] per call.
  factory Message.tool(List<Content> contents) =>
      Message(role: Role.tool, contents: contents);

  final Role role;
  final List<Content> contents;
  final List<ToolCall> toolCalls;
  final Map<String, String> channels;

  /// Why the turn ended, or null for messages that do not end one: `'stop'`
  /// (the model finished, or the reply reached `maxOutputTokens`) or
  /// `'max_tokens'` (the context window filled and cut the reply off).
  /// LiteRT-LM may add values. Never sent back in [messageJson].
  final String? finishReason;

  /// Executor stats for the turn that this message ends, or null when none.
  /// Never sent back in [messageJson].
  final ExecutorStats? executorStats;

  /// The text parts, joined.
  String get text =>
      contents.whereType<TextContent>().map((c) => c.text).join();

  @override
  String toString() =>
      'Message(${role.name}, $contents'
      '${toolCalls.isEmpty ? '' : ', toolCalls: $toolCalls'}'
      '${channels.isEmpty ? '' : ', channels: $channels'}'
      '${finishReason == null ? '' : ', finishReason: $finishReason'}'
      '${executorStats == null ? '' : ', executorStats: $executorStats'})';
}

/// One part of a message. Built with the factories; matched on the
/// subclasses.
@immutable
sealed class Content {
  const Content._();

  const factory Content.text(String text) = TextContent;

  /// An encoded image (JPEG, PNG, …) in memory.
  factory Content.imageBytes(Uint8List bytes) = ImageBytesContent;

  /// An image file LiteRT-LM reads itself.
  const factory Content.imageFile(String path) = ImageFileContent;

  /// Encoded audio (WAV, MP3, FLAC, …) in memory.
  factory Content.audioBytes(Uint8List bytes) = AudioBytesContent;

  /// An audio file LiteRT-LM reads itself.
  const factory Content.audioFile(String path) = AudioFileContent;

  /// Video as frames the app decoded: Kotlin's `Content.VideoFrames`. All
  /// must have one size. A frame is placed by its timestamp, else by [fps],
  /// else at 2 frames per second.
  ///
  /// In LiteRT-LM 0.21.0 only Qwen4 bundles exported with temporal vision
  /// inputs take video (run on Qwen4-35B-A3B, macOS Metal); Gemma 4 E2B fails
  /// the turn with "Video input is not supported by this model". Refused on
  /// the web and in `EmbeddingEngine`.
  factory Content.videoFrames(List<VideoFrame> frames, {double? fps}) =
      VideoFramesContent;

  /// The result of the tool call named [name]. A map is formatted as the
  /// call's fields; anything else goes in as it is. [id] is the call's
  /// [ToolCall.id], sent as the response's `id` when set: Swift's
  /// `Content.toolResponse(name:response:id:)` (Message.swift), which writes
  /// it only when not empty, as here. On the web it goes as
  /// `Tool <name> returned: <JSON>` user text (see the README, "On the
  /// web").
  const factory Content.toolResponse(
    String name,
    Object? response, {
    String? id,
  }) = ToolResponseContent;
}

final class TextContent extends Content {
  const TextContent(this.text) : super._();
  final String text;
  @override
  String toString() =>
      'text(${text.length > 40 ? '${text.substring(0, 40)}…' : text})';
}

final class ImageBytesContent extends Content {
  ImageBytesContent(Uint8List bytes)
    : bytes = Uint8List.fromList(bytes),
      super._();
  final Uint8List bytes;
  @override
  String toString() => 'image(${bytes.length} bytes)';
}

final class ImageFileContent extends Content {
  const ImageFileContent(this.path) : super._();
  final String path;
  @override
  String toString() => 'image($path)';
}

final class AudioBytesContent extends Content {
  AudioBytesContent(Uint8List bytes)
    : bytes = Uint8List.fromList(bytes),
      super._();
  final Uint8List bytes;
  @override
  String toString() => 'audio(${bytes.length} bytes)';
}

final class AudioFileContent extends Content {
  const AudioFileContent(this.path) : super._();
  final String path;
  @override
  String toString() => 'audio($path)';
}

void _checkVideoTimestamp(double? timestamp) {
  if (timestamp != null && (!timestamp.isFinite || timestamp < 0)) {
    throw ArgumentError.value(
      timestamp,
      'timestamp',
      'must be a non-negative finite number or null',
    );
  }
}

/// One pre-decoded frame of [VideoFramesContent]: LiteRT-LM's Kotlin
/// `VideoFrame`.
@immutable
sealed class VideoFrame {
  const VideoFrame._(this.timestamp);

  /// Optional non-negative presentation time in seconds; null uses `index / fps`.
  final double? timestamp;

  Map<String, Object?> _toJson();

  /// Encoded image bytes (JPEG, PNG, …).
  factory VideoFrame.imageBytes(Uint8List bytes, {double? timestamp}) =
      VideoFrameImageBytes;

  /// Path to an encoded image file.
  factory VideoFrame.imageFile(String absolutePath, {double? timestamp}) =
      VideoFrameImageFile;

  /// Raw RGB888 HWC uint8 pixels (`width * height * 3` bytes).
  factory VideoFrame.pixels(
    Uint8List bytes, {
    required int width,
    required int height,
    double? timestamp,
  }) = VideoFramePixels;
}

/// [VideoFrame.imageBytes].
final class VideoFrameImageBytes extends VideoFrame {
  VideoFrameImageBytes(Uint8List bytes, {double? timestamp})
    : bytes = Uint8List.fromList(bytes),
      super._(timestamp) {
    _checkVideoTimestamp(timestamp);
  }

  final Uint8List bytes;

  @override
  Map<String, Object?> _toJson() => {
    'blob': base64Encode(bytes),
    if (timestamp != null) 'timestamp': timestamp,
  };

  @override
  String toString() =>
      'VideoFrame.imageBytes(${bytes.length} bytes'
      '${timestamp == null ? '' : ', timestamp: $timestamp'})';
}

/// [VideoFrame.imageFile].
final class VideoFrameImageFile extends VideoFrame {
  VideoFrameImageFile(this.absolutePath, {double? timestamp})
    : super._(timestamp) {
    _checkVideoTimestamp(timestamp);
  }

  final String absolutePath;

  @override
  Map<String, Object?> _toJson() => {
    'path': absolutePath,
    if (timestamp != null) 'timestamp': timestamp,
  };

  @override
  String toString() =>
      'VideoFrame.imageFile($absolutePath'
      '${timestamp == null ? '' : ', timestamp: $timestamp'})';
}

/// [VideoFrame.pixels].
final class VideoFramePixels extends VideoFrame {
  VideoFramePixels(
    Uint8List bytes, {
    required this.width,
    required this.height,
    double? timestamp,
  }) : bytes = _checkedPixels(bytes, width, height),
       super._(timestamp) {
    _checkVideoTimestamp(timestamp);
  }

  static Uint8List _checkedPixels(Uint8List bytes, int width, int height) {
    if (width <= 0 || height <= 0) {
      throw ArgumentError(
        'Video frame width and height must be positive, got ${width}x$height.',
      );
    }
    if (bytes.length % 3 != 0 ||
        (bytes.length ~/ 3) ~/ width != height ||
        (bytes.length ~/ 3) % width != 0) {
      throw ArgumentError(
        'Video frame pixels must have width * height * 3 bytes '
        '(for ${width}x$height), got ${bytes.length}.',
      );
    }
    return Uint8List.fromList(bytes);
  }

  final Uint8List bytes;
  final int width;
  final int height;

  @override
  Map<String, Object?> _toJson() => {
    'pixels': base64Encode(bytes),
    'width': width,
    'height': height,
    if (timestamp != null) 'timestamp': timestamp,
  };

  @override
  String toString() =>
      'VideoFrame.pixels(${width}x$height, ${bytes.length} bytes'
      '${timestamp == null ? '' : ', timestamp: $timestamp'})';
}

/// [Content.videoFrames].
final class VideoFramesContent extends Content {
  VideoFramesContent(List<VideoFrame> frames, {this.fps})
    : frames = List.unmodifiable(frames),
      super._() {
    if (frames.isEmpty) {
      throw ArgumentError.value(
        frames,
        'frames',
        'A video must have at least one frame.',
      );
    }
    final rate = fps;
    if (rate != null && (!rate.isFinite || rate <= 0)) {
      throw ArgumentError.value(
        rate,
        'fps',
        'Video fps must be a positive finite number or null.',
      );
    }
  }

  final List<VideoFrame> frames;
  final double? fps;

  @override
  String toString() =>
      'video(${frames.length} frames${fps == null ? '' : ', fps: $fps'})';
}

final class ToolResponseContent extends Content {
  const ToolResponseContent(this.name, this.response, {this.id}) : super._();
  final String name;
  final Object? response;

  /// The id of the call this answers; null or empty sends none.
  final String? id;
  @override
  String toString() => 'toolResponse($name${id == null ? '' : ', id: $id'})';
}

/// A call a model reply made: the function's [name], its [arguments], and
/// the call's [id] when the reply gave one.
@immutable
final class ToolCall {
  /// [id] is Swift's `ToolCall.id` (Message.swift): read from the call's
  /// `id` in the reply, written back as its `id` when the call is part of a
  /// message sent (history, `initialMessages`); null when the reply gave
  /// none. Kotlin's `ToolCall` has no id.
  ToolCall(this.name, Map<String, Object?> arguments, {this.id})
    : arguments = Map.unmodifiable(arguments);

  final String name;
  final Map<String, Object?> arguments;

  /// The call's id; null when the reply gave none.
  final String? id;

  @override
  String toString() =>
      'ToolCall($name, $arguments${id == null ? '' : ', id: $id'})';
}

/// A function the model may call: its [name], what it does, its parameters
/// as a JSON Schema object, and optionally the code that runs it.
@immutable
final class Tool {
  Tool({
    required this.name,
    this.description = '',
    Map<String, Object?> parameters = const {},
    this.execute,
  }) : parameters = Map.unmodifiable(parameters) {
    if (name.isEmpty) throw ArgumentError.value(name, 'name', 'is empty');
  }

  final String name;
  final String description;
  final Map<String, Object?> parameters;

  /// Runs a call of this tool with the call's arguments and returns its
  /// result: any JSON value (a map, a list, a string, a number, a bool or
  /// null), sent back to the model as the call's response. A map is
  /// formatted as the response's fields.
  ///
  /// With `ConversationConfig.automaticToolCalling` on (the default), the
  /// conversation calls it itself and continues the reply, as Kotlin's and
  /// Swift's do. If it throws, or returns a value that is not JSON, the
  /// model gets the error as text (`Error: …`) instead of a result and the
  /// reply continues. Null: the call reaches the caller, who answers it
  /// with `Message.tool`. On the web the result goes as
  /// `Tool <name> returned: <JSON>` user text.
  final FutureOr<Object?> Function(Map<String, Object?> arguments)? execute;
}

/// [message] as the Conversation API JSON object native reads.
Map<String, Object?> messageJson(Message message) => {
  'role': message.role.wireName,
  if (message.contents.isNotEmpty || message.toolCalls.isEmpty)
    'content': [for (final c in message.contents) _contentJson(c)],
  if (message.toolCalls.isNotEmpty)
    'tool_calls': [
      for (final call in message.toolCalls)
        {
          if (call.id case final id? when id.isNotEmpty) 'id': id,
          'type': 'function',
          'function': {'name': call.name, 'arguments': call.arguments},
        },
    ],
  if (message.channels.isNotEmpty) 'channels': message.channels,
};

Map<String, Object?> _contentJson(Content content) => switch (content) {
  TextContent(:final text) => {'type': 'text', 'text': text},
  ImageBytesContent(:final bytes) => {
    'type': 'image',
    'blob': base64Encode(bytes),
  },
  ImageFileContent(:final path) => {'type': 'image', 'path': path},
  AudioBytesContent(:final bytes) => {
    'type': 'audio',
    'blob': base64Encode(bytes),
  },
  AudioFileContent(:final path) => {'type': 'audio', 'path': path},
  VideoFramesContent(:final frames, :final fps) => {
    'type': 'video',
    'frames': [for (final f in frames) f._toJson()],
    'fps': ?fps,
  },
  ToolResponseContent(:final name, :final response, :final id) => {
    'type': 'tool_response',
    'name': name,
    'response': response,
    if (id != null && id.isNotEmpty) 'id': id,
  },
};

/// The `tools_json` native reads for [tools], or null for none.
String? toolsJson(List<Tool> tools) => tools.isEmpty
    ? null
    : jsonEncode([
        for (final tool in tools)
          {
            'type': 'function',
            'function': {
              'name': tool.name,
              'description': tool.description,
              'parameters': tool.parameters,
            },
          },
      ]);

/// The JSON native wrote for a message parsed from a reply chunk
/// ([messageFromChunk]).
final _rawJson = Expando<String>('rawJson');

/// The JSON native wrote for [message], when it was parsed from a reply
/// chunk: the Flutter adapter hands it to core's own parser, which reads what
/// [Message] does not keep (a call's id).
String? messageRawJson(Message message) => _rawJson[message];

/// The message one streamed chunk of a reply carries. A chunk that is not a
/// JSON object is text.
Message messageFromChunk(String chunk) {
  final Object? json;
  try {
    json = jsonDecode(chunk);
  } on FormatException {
    return Message.model(chunk);
  }
  if (json is! Map<String, Object?>) return Message.model(chunk);
  final message = messageFromJson(json);
  _rawJson[message] = chunk;
  return message;
}

/// A Conversation API JSON object as a [Message]. Parts of a type it does not
/// know are left out.
Message messageFromJson(Map<String, Object?> json) {
  final contents = <Content>[];
  switch (json['content']) {
    case final String text:
      contents.add(Content.text(text));
    case final List<Object?> parts:
      for (final part in parts) {
        if (part case {'type': 'text', 'text': final String text}) {
          contents.add(Content.text(text));
        }
      }
    case null:
      break;
    case final other:
      throw StateError(
        'LiteRT-LM response content is ${other.runtimeType}, not a string '
        'or a list of parts: ${jsonEncode(json)}',
      );
  }
  final calls = switch (json['tool_calls']) {
    final List<Object?> list => _wholeTurn(list),
    _ => const <ToolCall>[],
  };
  final channels = <String, String>{};
  if (json['channels'] case final Map<String, Object?> map) {
    for (final MapEntry(:key, :value) in map.entries) {
      if (value is String) channels[key] = value;
    }
  }
  final rawFinishReason = json['finish_reason'];
  final finishReason = rawFinishReason is String ? rawFinishReason : null;
  final rawStats = json['executor_stats'];
  final executorStats = rawStats is Map<String, Object?>
      ? _executorStatsFromJson(rawStats)
      : null;
  return Message(
    role: Role._fromWire(json['role']),
    contents: contents,
    toolCalls: calls,
    channels: channels,
    finishReason: finishReason,
    executorStats: executorStats,
  );
}

/// Parses an `executor_stats` JSON object leniently: missing fields become
/// empty, non-finite doubles and wrong-typed entries are skipped.
ExecutorStats _executorStatsFromJson(Map<String, Object?> json) {
  final rawMetrics = json['metrics'];
  final metrics = <String, double>{};
  if (rawMetrics is Map<Object?, Object?>) {
    for (final MapEntry(:key, :value) in rawMetrics.entries) {
      if (key is String && value is num) {
        final d = value.toDouble();
        if (d.isFinite) metrics[key] = d;
      }
    }
  }
  final rawLatencies = json['latencies_us'];
  final latencies = <String, int>{};
  if (rawLatencies is Map<Object?, Object?>) {
    for (final MapEntry(:key, :value) in rawLatencies.entries) {
      if (key is String && value is int) {
        latencies[key] = value;
      }
    }
  }
  final rawSubstats = json['substats'];
  final substats = <ExecutorStats>[];
  if (rawSubstats is List<Object?>) {
    for (final item in rawSubstats) {
      if (item is Map<Object?, Object?>) {
        substats.add(
          _executorStatsFromJson({
            for (final MapEntry(:key, :value) in item.entries)
              if (key is String) key: value,
          }),
        );
      }
    }
  }
  final moduleName = json['module_name'];
  return ExecutorStats(
    moduleName: moduleName is String ? moduleName : '',
    metrics: metrics,
    latenciesInMicroseconds: latencies,
    substats: substats,
  );
}

/// Whether [message] is the one that ends a turn and holds nothing else.
bool isEndOfTurn(Message message) =>
    (message.finishReason != null || message.executorStats != null) &&
    message.contents.isEmpty &&
    message.toolCalls.isEmpty &&
    message.channels.isEmpty;

/// Every call of [items], or none when one of them cannot be read, as core's
/// parser reads a turn: a call with arguments that are not a JSON object
/// would run with none, and a reply cut mid-arguments by maxOutputTokens is
/// one. A call is OpenAI's `{type: function, function: {name, arguments}}`
/// or a flat `{name, arguments}`.
List<ToolCall> _wholeTurn(List<Object?> items) {
  final calls = <ToolCall>[];
  for (final item in items) {
    final call = _call(item);
    if (call == null) return const [];
    calls.add(call);
  }
  return calls;
}

ToolCall? _call(Object? raw) {
  if (raw is! Map<String, Object?>) return null;
  final function = switch (raw['function']) {
    final Map<String, Object?> function => function,
    _ => raw,
  };
  final name = function['name'];
  if (name is! String || name.isEmpty) return null;
  final arguments = _arguments(function['arguments']);
  if (arguments == null) return null;
  // The id sits beside `function` in OpenAI's shape (Swift reads
  // `item["id"]`), beside the name in the flat one.
  final id = raw['id'];
  return ToolCall(name, arguments, id: id is String ? id : null);
}

/// A call's arguments: absent or blank is none, an object, or a string
/// holding one; anything else cannot be read (null).
Map<String, Object?>? _arguments(Object? arguments) {
  if (arguments == null) return const {};
  if (arguments is Map<String, Object?>) return arguments;
  if (arguments is! String) return null;
  if (arguments.trim().isEmpty) return const {};
  try {
    return switch (jsonDecode(arguments)) {
      final Map<String, Object?> map => map,
      _ => null,
    };
  } on FormatException {
    return null;
  }
}
