// The Decider API is experimental in flutter_edge_ai.
// ignore_for_file: experimental_member_use

import 'dart:async';
import 'dart:convert';

import 'package:flutter_edge_ai/flutter_edge_ai.dart' as gemma;
import 'package:genkit/plugin.dart';
import 'package:http/http.dart' as http;

import 'converters/embedding_input_converter.dart';
import 'converters/request_converter.dart';
import 'flutter_edge_ai_options.dart';
import 'options_parse.dart';
import 'role_queue.dart';
import 'runtime_errors.dart';

/// What a `flutter-edge-ai/decider/<name>` action advertises. Its reply is
/// JSON text, which Genkit's `json` format parses; that format writes no
/// schema instructions into the prompt (`defaultInstructions: false`). A
/// part Genkit marks as output instructions (`metadata.purpose: 'output'`)
/// is left out of what is classified all the same.
const Map<String, dynamic> kDeciderSupports = {
  'multiturn': true,
  'media': true,
  'tools': false,
  'toolChoice': false,
  'systemRole': false,
  'constrained': true,
  'output': ['json'],
};

/// One named decider of the plugin: [loader] runs on the first request (or
/// warm-up), its decider is kept, and the loader runs again when that
/// decider is closed or its load failed.
class DeciderSlot {
  DeciderSlot(this.loader);

  final ModelLoader<gemma.Decider> loader;
  Future<gemma.Decider>? _current;

  /// The kept decider, loading it when there is none or it is closed.
  Future<gemma.Decider> get() async {
    final current = _current;
    if (current != null) {
      try {
        final decider = await current;
        if (!decider.isClosed) return decider;
      } catch (_) {
        // A failed load; its error went to the requests waiting for it.
      }
      if (!identical(_current, current)) return get();
    }
    final load = Future.sync(loader);
    _current = load;
    load.then(
      (_) {},
      onError: (Object _) {
        if (identical(_current, load)) _current = null;
      },
    );
    return load;
  }
}

/// Creates `flutter-edge-ai/decider/<name>` over [slot]'s decider
/// (experimental, as core's Decider is).
///
/// The last user message (its text, images and audio) is the decider's
/// input; earlier messages are its context, which only a decider whose
/// `capabilities.supportsContext` is true takes (INVALID_ARGUMENT
/// otherwise). The options' `among` and `topK` go to `choose`. The reply is
/// one text part holding the answer as Jev JSON (`DeciderAnswer.toJevJson`),
/// which `output: {format: 'json'}` parses; an abstain is an answer with
/// `choice: null`, not an error. A decider closed under the request (a refit
/// or its model closed) is loaded again once.
Model<FlutterEdgeAiDecideOptions> createDeciderModel({
  required String name,
  required DeciderSlot slot,
  http.Client? httpClient,
}) {
  final queue = RoleQueue();
  return Model<FlutterEdgeAiDecideOptions>(
    name: name,
    customOptions: FlutterEdgeAiDecideOptions.$schema,
    metadata: {
      'model': {'supports': kDeciderSupports, 'stage': 'experimental'},
    },
    fn: (request, context) async {
      final cancel = context.cancel;
      cancel?.throwIfCancelled();
      final options = await parseOptions(
        request.config,
        FlutterEdgeAiDecideOptions.$schema,
        FlutterEdgeAiDecideOptions.fromJson,
        what: 'decider options',
      );
      if (request.tools?.isNotEmpty ?? false) {
        throw GenkitException(
          'A decider takes no tools.',
          status: StatusCode.invalidArgument,
        );
      }
      final messages = request.messages;
      if (messages.any((m) => m.role == Role.system)) {
        // Nothing a decider reads takes a system instruction: refused
        // rather than dropped.
        throw GenkitException(
          'A decider takes no system message.',
          status: StatusCode.invalidArgument,
        );
      }
      if (messages.isEmpty || messages.last.role != Role.user) {
        throw GenkitException(
          'A decider classifies the last message, which must be a user '
          'message.',
          status: StatusCode.invalidArgument,
        );
      }
      final history = messages.sublist(0, messages.length - 1);
      final downloads = MediaDownloads(client: httpClient, cancel: cancel);
      final gemma.EmbeddingInput input;
      final List<gemma.Message> context0;
      try {
        input = (await convertDocuments([
          DocumentData(
            content: [
              for (final part in messages.last.content)
                if (part.metadata?['purpose'] != 'output') part,
            ],
          ),
        ], downloads)).single;
        context0 = history.isEmpty
            ? const []
            : await convertMessages(
                history,
                httpClient: httpClient,
                cancel: cancel,
              );
      } finally {
        downloads.close();
      }

      return queue.run(cancel, () async {
        Future<gemma.DeciderAnswer> choose(gemma.Decider decider) async {
          if (context0.isNotEmpty && !decider.capabilities.supportsContext) {
            throw GenkitException(
              'This decider takes no conversation context; send only the '
              'message to classify.',
              status: StatusCode.invalidArgument,
            );
          }
          final token = gemma.CancelToken();
          final detach = cancel?.onCancel(
            () => token.cancel('Genkit cancelled'),
          );
          try {
            return await decider.choose(
              gemma.DeciderInput(input, context: context0),
              among: options?.among,
              topK: options?.topK ?? 5,
              cancelToken: token,
            );
          } finally {
            detach?.call();
          }
        }

        final stopwatch = Stopwatch()..start();
        final answer = await withRuntimeErrors(
          'The on-device decider failed',
          () async {
            final decider = await slot.get();
            cancel?.throwIfCancelled();
            try {
              return await choose(decider);
            } catch (error) {
              // Closed under the request: a refit, or its model closed.
              final closed =
                  decider.isClosed &&
                  (error is StateError ||
                      (error is gemma.DeciderCancelledException &&
                          !(cancel?.isCancelled ?? false)));
              if (!closed) rethrow;
              final again = await slot.get();
              if (identical(again, decider)) rethrow;
              return choose(again);
            }
          },
          cancel: cancel,
        );
        return ModelResponse(
          message: Message(
            role: Role.model,
            content: [TextPart(text: jsonEncode(answer.toJevJson()))],
          ),
          finishReason: FinishReason.stop,
          latencyMs: stopwatch.elapsedMilliseconds.toDouble(),
        );
      });
    },
  );
}
