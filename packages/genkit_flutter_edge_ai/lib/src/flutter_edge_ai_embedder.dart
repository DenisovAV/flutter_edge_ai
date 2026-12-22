import 'package:flutter_edge_ai/flutter_edge_ai.dart' as gemma;
import 'package:genkit/plugin.dart';
import 'package:http/http.dart' as http;

import 'converters/embedding_input_converter.dart';
import 'converters/request_converter.dart';
import 'flutter_edge_ai_options.dart';
import 'options_parse.dart';
import 'role_queue.dart';
import 'runtime_errors.dart';

/// Creates the Genkit [Embedder] action over the embedder [loader] returns.
///
/// Each document becomes one `EmbeddingInput` (its text, images and audio
/// clip together) and gets one vector, through `embedAll`. Whether the
/// embedder takes images or audio is how the app's loader loaded it
/// (`getActiveEmbedder(supportImage: true)`); a modality it was loaded
/// without is FAILED_PRECONDITION.
///
/// The loader is asked on every call: core reuses the loaded embedder while
/// nothing changed. When the model was closed between that lookup and the
/// request (`EmbedderClosedException`, the request never ran), the loader is
/// asked again and the request retried once. A Genkit cancel stops the call
/// between inputs.
Embedder<FlutterEdgeAiEmbedderOptions> createFlutterEdgeAiEmbedder({
  required String name,
  required ModelLoader<gemma.EmbeddingModel> loader,
  http.Client? httpClient,
}) {
  return Embedder<FlutterEdgeAiEmbedderOptions>(
    name: name,
    customOptions: FlutterEdgeAiEmbedderOptions.$schema,
    fn: (request, context) async {
      final cancel = context.cancel;
      cancel?.throwIfCancelled();
      final options = await parseOptions(
        request.options,
        FlutterEdgeAiEmbedderOptions.$schema,
        FlutterEdgeAiEmbedderOptions.fromJson,
        what: 'embed options',
      );
      final taskName = options?.taskType;
      final taskType = taskName == null
          ? gemma.TaskType.retrievalQuery
          : gemma.TaskType.values.byName(taskName);

      // Documents are read before anything loads: a bad one fails at once.
      final downloads = MediaDownloads(client: httpClient, cancel: cancel);
      final List<gemma.EmbeddingInput> inputs;
      try {
        inputs = await convertDocuments(
          request.input,
          downloads,
          visionTokensPerImage: options?.visionTokensPerImage,
        );
      } finally {
        downloads.close();
      }

      final token = gemma.CancelToken();
      final detach = cancel?.onCancel(() => token.cancel('Genkit cancelled'));
      final List<List<double>> vectors;
      try {
        vectors = await withRuntimeErrors(
          'The on-device embedder failed',
          () => runOnLoaded(
            loader,
            'Could not load the on-device embedder',
            (embedder) => embedder.embedAll(
              inputs,
              taskType: taskType,
              cancelToken: token,
            ),
            cancel: cancel,
          ),
          cancel: cancel,
        );
      } finally {
        detach?.call();
      }
      cancel?.throwIfCancelled();
      if (vectors.length != inputs.length) {
        throw GenkitException(
          'The on-device embedder returned ${vectors.length} vectors for '
          '${inputs.length} documents.',
          status: StatusCode.internal,
        );
      }

      return EmbedResponse(
        embeddings: [
          for (final (index, vector) in vectors.indexed)
            Embedding(
              embedding: vector,
              metadata: request.input[index].metadata,
            ),
        ],
      );
    },
  );
}
