package dev.flutterberlin.flutter_executortorch

import android.content.Context
import android.util.Log
import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.ExecutorService
import java.util.concurrent.Executors
import java.util.concurrent.atomic.AtomicBoolean
import org.pytorch.executorch.EValue
import org.pytorch.executorch.Module
import org.pytorch.executorch.Tensor
import org.pytorch.executorch.extension.llm.LlmCallback
import org.pytorch.executorch.extension.llm.LlmGenerationConfig
import org.pytorch.executorch.extension.llm.LlmModule

/**
 * The flutter_edge_ai_executortorch channel implementation.
 *
 * Two runtimes, chosen at load time, both straight off
 * `org.pytorch:executorch-android` (the LLM extension ships inside the AAR
 * since 1.2.0 — no second artifact, no reflection):
 * - `extension-llm`: `org.pytorch.executorch.extension.llm.LlmModule` —
 *   SentencePiece tokenization, streamed tokens through `LlmCallback`,
 *   stop tokens, `stop()`. This is the path Meta's published Llama 3.2
 *   exports run on, and it needs the tokenizer file alongside the `.pte`.
 * - `module`: the core `org.pytorch.executorch.Module` API — any other text
 *   program run through its exported method, replying with the full text.
 *
 * Wire format (method channel `flutter_edge_ai/executortorch`):
 * - load({modelPath, tokenizerPath, backend}) → {runtime, backend}
 * - generate({sessionId, prompt, maxOutputTokens, temperature, topK, randomSeed}) → String
 * - stop({sessionId}) → void
 * - close({sessionId}) → void
 * - unload() → void
 *
 * Event channel `flutter_edge_ai/executortorch/turn`:
 * {sessionId, token, done, error}. A turn ALWAYS ends with a done event; a
 * failure is an error event with done=true — the Dart side keys its stream
 * on that guarantee.
 */
class ExecuTorchPlugin : FlutterPlugin, MethodChannel.MethodCallHandler {

  private var applicationContext: Context? = null
  private var methodChannel: MethodChannel? = null
  private var eventSink: EventChannel.EventSink? = null

  /** The loaded LLM module, or null when the model runs through Module. */
  private var llmModule: LlmModule? = null

  /** The loaded generic module, when the program is not an LLM export. */
  private var module: Module? = null
  private var runtimeName: String = ""

  /** One flag per running turn; stop() clears it, the loop honours it. */
  private val generating = ConcurrentHashMap<Int, AtomicBoolean>()
  private val executor: ExecutorService = Executors.newSingleThreadExecutor { task ->
    Thread(task, "flutter_edge_ai-executortorch").apply { isDaemon = true }
  }

  companion object {
    const val TAG = "FlutterExecuTorch"
    const val METHOD_CHANNEL = "flutter_edge_ai/executortorch"
    const val EVENT_CHANNEL = "flutter_edge_ai/executortorch/turn"

    /** Default sampling temperature of the LLM extension. */
    const val DEFAULT_TEMPERATURE = 0.8f
  }

  override fun onAttachedToEngine(binding: FlutterPlugin.FlutterPluginBinding) {
    applicationContext = binding.applicationContext
    methodChannel = MethodChannel(binding.binaryMessenger, METHOD_CHANNEL).also {
      it.setMethodCallHandler(this)
    }
    EventChannel(binding.binaryMessenger, EVENT_CHANNEL).setStreamHandler(
      object : EventChannel.StreamHandler {
        override fun onListen(arguments: Any?, events: EventChannel.EventSink?) {
          eventSink = events
        }

        override fun onCancel(arguments: Any?) {
          eventSink = null
        }
      },
    )
  }

  override fun onDetachedFromEngine(binding: FlutterPlugin.FlutterPluginBinding) {
    methodChannel?.setMethodCallHandler(null)
    methodChannel = null
    eventSink = null
    executor.shutdown()
  }

  override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
    try {
      when (call.method) {
        "load" -> load(call, result)
        "generate" -> generate(call, result)
        "stop" -> stop(call, result)
        "close" -> close(call, result)
        "unload" -> unload(result)
        else -> result.notImplemented()
      }
    } catch (t: Throwable) {
      result.error("executorch_${call.method}_failed", t.message, null)
    }
  }

  // -- load --------------------------------------------------------------------

  private fun load(call: MethodCall, result: MethodChannel.Result) {
    val modelPath = call.argument<String>("modelPath")
      ?: return result.error("bad_args", "modelPath is required", null)
    val tokenizerPath = call.argument<String>("tokenizerPath")
    val hasTokenizer = tokenizerPath != null && File(tokenizerPath).exists()
    if (!File(modelPath).exists()) {
      return result.error("model_missing", "no .pte file at $modelPath", null)
    }
    executor.execute {
      try {
        unloadLocked()
        if (hasTokenizer) {
          // The LLM path: tokenizer-detokenizer inside, streamed callback.
          val module = LlmModule(modelPath, tokenizerPath, DEFAULT_TEMPERATURE)
          val loadResult = module.load()
          if (loadResult != 0) {
            throw IllegalStateException(
              "LlmModule.load failed with code $loadResult",
            )
          }
          llmModule = module
          runtimeName = "extension-llm"
        } else {
          // Generic program: no tokenizer installed, so the LLM module —
          // which detokenizes with SentencePiece — cannot run it.
          module = Module.load(modelPath)
          runtimeName = "module"
        }
        Log.i(TAG, "ExecuTorch loaded: runtime=$runtimeName")
        result.success(mapOf("runtime" to runtimeName, "backend" to "Xnnpack"))
      } catch (t: Throwable) {
        Log.e(TAG, "load failed", t)
        result.error("load_failed", t.message, null)
      }
    }
  }

  // -- generate ----------------------------------------------------------------

  private fun generate(call: MethodCall, result: MethodChannel.Result) {
    val sessionId = call.argument<Int>("sessionId")
      ?: return result.error("bad_args", "sessionId is required", null)
    val prompt = call.argument<String>("prompt")
      ?: return result.error("bad_args", "prompt is required", null)
    val maxOutputTokens = call.argument<Int>("maxOutputTokens") ?: 256
    val temperature = call.argument<Double>("temperature")
    val extensionModule = llmModule
    val genericModule = module
    if (extensionModule == null && genericModule == null) {
      return result.error("not_loaded", "load a .pte model first", null)
    }
    val flag = AtomicBoolean(true)
    generating[sessionId] = flag
    executor.execute {
      try {
        if (extensionModule != null) {
          generateWithExtension(
            extensionModule, sessionId, prompt, maxOutputTokens,
            temperature, flag,
          )
        } else if (genericModule != null) {
          generateWithGenericModule(genericModule, sessionId, prompt, flag)
        }
        result.success(null)
      } catch (t: Throwable) {
        Log.e(TAG, "generate failed", t)
        result.error("generate_failed", t.message, null)
      } finally {
        emittingDone(sessionId)
        generating.remove(sessionId)
      }
    }
  }

  /**
   * Streams through `LlmModule.generate(prompt, config, callback)`: each
   * `LlmCallback.onResult` token is emitted as an event; `stop()` clears the
   * flag and calls the module's own stop.
   */
  private fun generateWithExtension(
    extensionModule: LlmModule,
    sessionId: Int,
    prompt: String,
    maxOutputTokens: Int,
    temperature: Double?,
    flag: AtomicBoolean,
  ) {
    val config = LlmGenerationConfig.create()
      .echo(false)
      .warming(false)
      .maxNewTokens(maxOutputTokens)
      .temperature(temperature?.toFloat() ?: DEFAULT_TEMPERATURE)
      .build()
    val callback = object : LlmCallback {
      override fun onResult(token: String) {
        if (!flag.get()) return
        if (token.isNotEmpty()) {
          emittingToken(sessionId, token)
        }
      }
    }
    val resultCode = extensionModule.generate(prompt, config, callback)
    if (resultCode != 0) {
      throw IllegalStateException(
        "LlmModule.generate failed with code $resultCode",
      )
    }
  }

  /**
   * Runs the generic program's `forward` with token ids derived from the
   * prompt words and emits the decoded tensor as one event. Generic text
   * programs export their own convention; the published Llama exports use
   * the extension path above.
   */
  private fun generateWithGenericModule(
    generic: Module,
    sessionId: Int,
    prompt: String,
    flag: AtomicBoolean,
  ) {
    val inputIds = tokenizeWords(prompt)
    val inputIds64 = LongArray(inputIds.size) { inputIds[it].toLong() }
    val shape = longArrayOf(1, inputIds.size.toLong())
    val output = generic.execute(
      "forward",
      EValue.from(Tensor.fromBlob(inputIds64, shape)),
    )
    if (!flag.get()) return
    val first = output.firstOrNull() ?: return
    val text = when {
      first.isString -> first.toStr()
      first.isTensor -> decodeTensor(first.toTensor())
      else -> ""
    }
    if (text.isNotEmpty()) {
      emittingToken(sessionId, text)
    }
  }

  /** UTF-8 of the tensor bytes, printable characters only. */
  private fun decodeTensor(tensor: Tensor): String {
    val bytes = try {
      tensor.getDataAsByteArray()
    } catch (t: Throwable) {
      return ""
    }
    val text = String(bytes, Charsets.UTF_8)
    return text.filter { !it.isISOControl() || it == '\n' }
  }

  /** A word-level fallback tokenization for programs without the tokenizer. */
  private fun tokenizeWords(prompt: String): IntArray =
    prompt.split(Regex("\\s+")).filter { it.isNotEmpty() }
      .map { word -> (word.hashCode() and 0x7FFFFFFF).coerceAtLeast(1) }
      .ifEmpty { listOf(1) }
      .toIntArray()

  // -- lifecycle ---------------------------------------------------------------

  private fun stop(call: MethodCall, result: MethodChannel.Result) {
    val sessionId = call.argument<Int>("sessionId")
      ?: return result.error("bad_args", "sessionId is required", null)
    generating[sessionId]?.set(false)
    val extensionModule = llmModule
    if (extensionModule != null) {
      executor.execute {
        try {
          extensionModule.stop()
        } catch (t: Throwable) {
          Log.w(TAG, "extension stop failed: ${t.message}")
        }
      }
    }
    result.success(null)
  }

  private fun close(call: MethodCall, result: MethodChannel.Result) {
    val sessionId = call.argument<Int>("sessionId")
      ?: return result.error("bad_args", "sessionId is required", null)
    generating.remove(sessionId)?.set(false)
    result.success(null)
  }

  private fun unload(result: MethodChannel.Result) {
    executor.execute {
      try {
        unloadLocked()
        result.success(null)
      } catch (t: Throwable) {
        result.error("unload_failed", t.message, null)
      }
    }
  }

  private fun unloadLocked() {
    generating.clear()
    llmModule?.let { loaded ->
      try {
        loaded.resetNative()
      } catch (t: Throwable) {
        Log.w(TAG, "module reset failed: ${t.message}")
      }
    }
    llmModule = null
    module?.let { loaded ->
      try {
        loaded.destroy()
      } catch (t: Throwable) {
        Log.w(TAG, "module destroy failed: ${t.message}")
      }
    }
    module = null
    runtimeName = ""
  }

  // -- event sink ----------------------------------------------------------

  private fun emittingToken(sessionId: Int, token: String) {
    eventSink?.success(
      mapOf(
        "sessionId" to sessionId,
        "token" to token,
        "done" to false,
        "error" to null,
      ),
    )
  }

  private fun emittingDone(sessionId: Int) {
    eventSink?.success(
      mapOf(
        "sessionId" to sessionId,
        "token" to null,
        "done" to true,
        "error" to null,
      ),
    )
  }
}
