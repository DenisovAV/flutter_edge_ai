import 'image_processor.dart';
import 'utils/edge_ai_log.dart';

/// Handles proper image tokenization for multimodal AI models to prevent
/// "Prompt contained 0 image tokens but received 1 images" errors and
/// corruption that causes repeating text patterns.
class ImageTokenizer {
  /// Creates a properly structured message object for multimodal AI models
  /// that prevents tokenization errors and image corruption.
  static Map<String, dynamic> createImageMessage({
    required String text,
    required ProcessedImage processedImage,
    required String role,
  }) {
    try {
      edgeAiLog('ImageTokenizer: Creating structured image message...');

      // Validate inputs
      if (text.isEmpty) {
        throw const ImageTokenizationException('Text content cannot be empty');
      }

      if (processedImage.base64String.isEmpty) {
        throw const ImageTokenizationException(
          'Processed image Base64 string cannot be empty',
        );
      }

      // Create structured message following multimodal AI model requirements
      final message = {
        'role': role,
        'content': [
          {'type': 'text', 'text': text},
          {
            'type': 'image',
            'image_data': {
              'data': processedImage.base64String,
              'format': processedImage.format,
            },
          },
        ],
      };

      edgeAiLog(
        'ImageTokenizer: Structured message created with '
        '${(message['content'] as List).length} content items',
      );

      return message;
    } catch (e) {
      edgeAiLog('ImageTokenizer: Error creating image message - $e');
      throw ImageTokenizationException('Failed to create image message: $e');
    }
  }

  /// Creates a properly formatted prompt for models that expect
  /// specific image token patterns.
  static String createImagePrompt({
    required String text,
    required ProcessedImage processedImage,
    required ModelType modelType,
  }) {
    try {
      edgeAiLog('ImageTokenizer: Creating image prompt for $modelType...');

      switch (modelType) {
        case ModelType.gemmaIt:
          return _createGemmaImagePrompt(text, processedImage);
        case ModelType.deepSeek:
          return _createDeepSeekImagePrompt(text, processedImage);
        case ModelType.general:
          return _createGeneralImagePrompt(text, processedImage);
      }
    } catch (e) {
      edgeAiLog('ImageTokenizer: Error creating image prompt - $e');
      throw ImageTokenizationException('Failed to create image prompt: $e');
    }
  }

  /// Creates Gemma-specific image prompt format
  static String _createGemmaImagePrompt(
    String text,
    ProcessedImage processedImage,
  ) {
    // Gemma models expect specific formatting to avoid tokenization errors
    final prompt = StringBuffer();

    // Add text content with proper formatting
    prompt.write('<start_of_turn>user\n');
    prompt.write(text);
    prompt.write('\n');

    // Add image token in Gemma-compatible format
    // This prevents the "0 image tokens but received 1 images" error
    prompt.write('<image>');
    prompt.write(processedImage.base64String);
    prompt.write('</image>');
    prompt.write('\n<start_of_turn>model\n');

    final result = prompt.toString();
    edgeAiLog('ImageTokenizer: Created Gemma prompt (${result.length} chars)');
    return result;
  }

  /// Creates DeepSeek-specific image prompt format
  static String _createDeepSeekImagePrompt(
    String text,
    ProcessedImage processedImage,
  ) {
    // DeepSeek models use different tokenization patterns
    final prompt = StringBuffer();

    prompt.write('<｜begin▁of▁sentence｜><｜User｜>');
    prompt.write(text);
    prompt.write('<｜image｜>');
    prompt.write(processedImage.base64String);
    prompt.write('<｜/image｜><｜Assistant｜>');

    final result = prompt.toString();
    edgeAiLog(
      'ImageTokenizer: Created DeepSeek prompt (${result.length} chars)',
    );
    return result;
  }

  /// Creates general-purpose image prompt format
  static String _createGeneralImagePrompt(
    String text,
    ProcessedImage processedImage,
  ) {
    // General format that works with most vision-language models
    final prompt = StringBuffer();

    prompt.write('<start_of_turn>user\n');
    prompt.write(text);
    prompt.write('\n[IMAGE]');
    prompt.write(processedImage.base64String);
    prompt.write('[/IMAGE]\n');
    prompt.write('<start_of_turn>model\n');

    final result = prompt.toString();
    edgeAiLog(
      'ImageTokenizer: Created general prompt (${result.length} chars)',
    );
    return result;
  }

  /// One match per image: a tagged image first, so the Base64 inside it is
  /// consumed with it, then a structured message's `image_data` with a
  /// non-empty `data` value, whatever its length, then a bare Base64 run long
  /// enough to be image data.
  static final RegExp _imageCarriers = RegExp(
    r'<image>.*?</image>'
    r'|<｜image｜>.*?<｜/image｜>'
    r'|\[IMAGE\].*?\[/IMAGE\]'
    r'|image_data"?\s*:\s*\{\s*"?data"?\s*:\s*'
    r'(?:"[A-Za-z0-9+/]+={0,2}"|(?!null\b)[A-Za-z0-9+/]+={0,2})'
    r'|[A-Za-z0-9+/]{100,}={0,2}',
    dotAll: true,
  );

  /// Validates that a message contains proper image tokens
  static bool validateImageTokens(String prompt, int expectedImageCount) {
    try {
      edgeAiLog(
        'ImageTokenizer: Validating image tokens - expected: $expectedImageCount',
      );

      // One image is written in one of these shapes, and the shapes nest: a
      // tagged image holds its Base64, and a structured message holds the key
      // beside it. Scanning left to right with the tagged shapes first counts
      // each image once, where adding the patterns up counted a single image
      // twice and let one image satisfy an expected two.
      final imageTokenCount = _imageCarriers.allMatches(prompt).length;

      edgeAiLog(
        'ImageTokenizer: Found $imageTokenCount image tokens in prompt',
      );

      return imageTokenCount >= expectedImageCount;
    } catch (e) {
      edgeAiLog('ImageTokenizer: Error validating image tokens - $e');
      return false;
    }
  }

  /// Detects potential image corruption patterns in model responses
  static bool detectCorruptionPatterns(String response) {
    try {
      if (response.isEmpty) return false;

      // Patterns that indicate image corruption
      final corruptionPatterns = [
        RegExp(
          r'describe\.describe\.describe\.+',
        ), // Infinite "describe" repetition
        RegExp(r'^[₹]{10,}'), // Rupee symbol repetition
        RegExp(r'\bph\b.*\bph\b.*\bph\b'), // Repeating "ph" pattern
        RegExp(r'^(.)\1{10,}'), // Any single character repeated 10+ times
        RegExp(r'\b\w+\.\w+\.\w+\.+'), // Word repetition with dots
        RegExp(
          r'\b[a-zA-Z]{1,2}\s+[a-zA-Z]{1,2}\s+[a-zA-Z]{1,2}\b',
        ), // Short letter sequences as words
      ];

      for (final pattern in corruptionPatterns) {
        if (pattern.hasMatch(response)) {
          edgeAiLog(
            'ImageTokenizer: Detected corruption pattern - ${pattern.pattern}',
          );
          return true;
        }
      }

      // Check for excessive repetition of short sequences
      final words = response.split(RegExp(r'\s+'));
      if (words.length > 10) {
        final wordCounts = <String, int>{};
        for (final word in words) {
          if (word.length <= 3) {
            // Focus on short words that might be corrupted data
            wordCounts[word] = (wordCounts[word] ?? 0) + 1;
          }
        }

        // If any short word appears too frequently, it might be corruption
        for (final entry in wordCounts.entries) {
          if (entry.value > words.length * 0.3) {
            // More than 30% of words
            edgeAiLog(
              'ImageTokenizer: Detected excessive repetition of "${entry.key}" (${entry.value} times)',
              level: EdgeAiLogLevel.verbose,
            );
            return true;
          }
        }
      }

      return false;
    } catch (e) {
      edgeAiLog('ImageTokenizer: Error detecting corruption patterns - $e');
      return false;
    }
  }
}

/// Model types that require different tokenization approaches
enum ModelType { gemmaIt, deepSeek, general }

/// Exception thrown when image tokenization fails
class ImageTokenizationException implements Exception {
  final String message;
  final Exception? cause;

  const ImageTokenizationException(this.message, [this.cause]);

  @override
  String toString() => 'ImageTokenizationException: $message';
}
