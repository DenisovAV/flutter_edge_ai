# Advanced GGUF usage

Start with the [chat quick start](../README.md). This guide
covers model-specific features and session behavior.

`openSession`/`openChat` keep independent conversations over the same weights.
Inference and tokenization share one serialized runtime queue; sessions do not
run inference in parallel or allocate separate native KV caches.
`maxConcurrentSessions` limits live sessions. Close every returned handle;
closing a model closes all of its sessions.

The chat examples below assume an already loaded `model`, as in the quick start.
Keep it open while using a chat and close it when your feature ends.

## Sampling

Leave `temperature`, `topK`, `topP` and `randomSeed` unset to use core's defaults
for the installed model family and `enableThinking` mode. Chats may override
`modelType`; that override also selects their sampling defaults. Unknown families
use temperature 0.8, top-k 40, top-p 0.95 and seed 1. The pinned llamadart API does
not expose sampling defaults from the GGUF file itself.

Explicit values override defaults field by field. Use `temperature: 0` or
`topK: 1` for greedy output. An explicit temperature or top-p with no top-k skips
a greedy family default, so a request for sampling remains sampling. Non-finite
or negative temperatures, top-k below 1, and top-p outside `(0, 1]` throw
`ArgumentError` before a usable legacy session is replaced.

`repetitionPenalty` on `openChat`/`openSession` is llama.cpp's repeat penalty,
from 0.001 to 100 (natively over the last 64 tokens); another value throws
`ArgumentError`.
Unset, llamadart's own 1.1 applies; pass 1.0 for none. It counts the prompt's
tokens too, except in a conversation with an image or audio, and when tools or a
response format attach a grammar: then only the reply counts (LFM2's automatic
tool calls still count the prompt).

## Tools and thinking

Pass tools with object JSON Schemas and `ToolChoice.auto`, `required`, or `none`.
The connector forwards the complete schemas to llamadart and uses its typed
outputs, without Edge AI's model-family parser or a synthetic LiteRT JSON
response. A compatible model/template/runtime is still required. `required`
uses llamadart's grammar path where supported and fails if no call is returned.
Malformed or undeclared calls are rejected before history is committed.

```dart
final chat = await model.openChat(tools: [
  const Tool(name: 'weather', description: 'Get weather', parameters: {
    'type': 'object',
    'properties': {'city': {'type': 'string'}},
    'required': ['city'],
  }),
]);
await chat.addQuery(Message.text(text: 'Weather in Montreal?', isUser: true));
await for (final response in chat.generateChatResponseWithTools(
  onToolCall: (call) async => {'temperature': 18},
)) {
  if (response is TextResponse) print(response.token);
}
```

The bounded Edge AI tool loop is inherited. For manual execution, calls are
core `FunctionCallResponse` instances retaining the call ID. Answer with
`Message.toolResponse(toolCallId: call.id, toolName: call.name, response: result)`.
Ordinary `Message.toolResponse` remains compatible, matching unanswered calls
by name in emission order. Use explicit IDs for out-of-order results when
several calls have the same name. Reused runtime call IDs are remapped to keep IDs unique across turns.
Calls commit before being delivered; all
calls must be answered before the next generation.

Thinking deltas become `ThinkingResponse` only when `enableThinking` is true.
String session methods omit typed reasoning with either flag value; use chat
`generateChatResponseAsync()` for typed thinking and tools. With thinking off,
the connector hides SDK reasoning-channel deltas. From 0.0.6
(llamadart 0.17.5+), the SDK can classify new `<think>` blocks as content after a
prompt-ending empty thought. For affected Hermes, DeepSeek V3 and Qwen3 Coder XML
templates, the adapter also hides consecutive leading thought blocks across
stream chunks, preserving the earlier thinking-off behavior. Templates without
that empty-thought ending are unaffected. Later literal tags and structured
tool arguments remain unchanged. Unmarked reasoning cannot be detected, and
the model can ignore the switch; hidden reasoning still consumes runtime/output
budget. Thinking off therefore does not guarantee reasoning-free content.
The synchronous chat response follows Edge AI's
single-response API: it returns a call group when present, otherwise joined text.

`toolChoice` and `allowedTools` on `generateChatResponse` and its siblings
replace the chat's for one message. The model is sent only the allowed tools,
and a call to another one fails the turn. In a chat opened with
`ToolChoice.none`, a message that asks for another choice is refused with
`UnsupportedError` when the model's grammar cannot hold the schemas of its
tools. Nothing is sent, and the message stays queued.

`thinkingTokenBudget` on `openChat`/`openSession` caps each reasoning block with
llama.cpp's reasoning-budget sampler: at the cap the closing tag is forced and
the answer follows. A reply with several blocks gets the budget for each. It
works on the reasoning tags llamadart recognises in the model's template, needs
`enableThinking: true`, and is refused with `UnsupportedError` where the runtime
does not report the sampler, for GPT-OSS, Harmony and Muse templates, whose tags
llamadart does not recognise, and for a message with an image or audio on that
chat.

## Turn reports

After a turn, `chat.lastTurnEnd`, `chat.lastTurnMetrics` and
`chat.contextTokens()` carry llamadart's numbers; a value it does not give is
null.

| Value | What it is |
| --- | --- |
| `inputTokens` | Prompt tokens this turn evaluated. A conversation is replayed through one shared context, so this includes history that was not cached, for example after another chat's turn |
| `outputTokens` | Tokens generated, thinking included, the end token not |
| `timeToFirstToken` | From the send to the first text or thinking, the wait for another chat's turn included; null when a tool call came first |
| `tokensPerSecond` | Tokens decoded after the first text over the time after it; prefill is not in it |
| `contextTokens()` | The last turn's prompt and reply; null before the first turn, after a replayed history, while a turn runs and after a stopped or failed one |

A stopped or failed turn has no metrics. Natively `TurnEnd.endOfSequence` can
also be a reply cut short: llamadart reports no error when llama.cpp fails to decode a
token mid-reply. In a chat with tools, a reply cut at `maxOutputTokens` or by a
full context throws `StateError`, because a tool call in it may be incomplete.
On the web the bridge does not say why
every reply ended, so `lastTurnEnd` is null when a limit cannot be ruled out,
and after a turn with images or audio `inputTokens` and `contextTokens()` are
null.

`session.getSessionMetrics()` keeps its meaning: its speed includes prefill.

## Copying a chat

`chat.clone()` copies the history, the options and messages not sent yet. The
copy counts toward `maxConcurrentSessions`. Both replay their own
history through the shared context, so a turn after the other chat's may read
more of it again.

## Response formats

`openSession(responseFormat:)` and `openChat(responseFormat:)` make every reply
a JSON value of a core `ResponseFormat`. The connector sends the schema to
llamadart as a strict `json_schema` (with the format's `name`, if any), whose
grammar constrains decoding, with thinking off; core then checks each reply and
throws `IncompleteStructuredOutputException` or
`NonConformingStructuredOutputException`. A format is enforced only where a
discriminating run passed: macOS arm64 on CPU and Metal, and Chrome on macOS
running a dart2wasm build on WebGPU (not llama.cpp's WebAssembly CPU runtime, a
dart2js build, another browser or another operating system). The web check ran on
llamadart 0.29.0 and 0.35.0, which this release uses (it was not re-run on
0.30.0), so web response formats rest on the 0.35.0 run.
Elsewhere, and on a model whose device the runtime does not report,
`structuredOutputSupport` is `none` and `openSession` throws
`ResponseFormatUnsupportedException`.

Within core's dialect, llamadart's converter refuses `minimum`/`maximum`
on a `number`, a one-sided integer bound it cannot build (`minimum: 105`), a
length or item bound above 2000, an `enum` or `const` beside another assertion,
and an `enum`/`const` value of another type than `type`. `refusalFor` returns
these with the keyword's JSON Pointer before a session opens.

```dart
final chat = await model.openChat(
  responseFormat: ResponseFormat.jsonSchema({
    'type': 'object',
    'properties': {
      'city': {'type': 'string'},
      'days': {'type': 'integer', 'minimum': 1, 'maximum': 7},
    },
    'required': ['city', 'days'],
    'additionalProperties': false,
  }, name: 'forecast_request'),
);
```

A structured turn that streamed a reply is recorded in the session's history
whatever its end, as core records the reply before it checks it: a turn cut by
`maxOutputTokens`, the context, a stop or a close ends with that reply in the
history. A turn with no reply (stopped before its first token) is not
recorded. An input that does not fit the context fails the turn with a
`ContextLimitException`, on plain and structured sessions alike, and nothing of
that turn is kept. A chat's structured turns drop
the oldest turns for `tokenBuffer` before the turn, as plain ones do, and
again after the reply until the kept history is under `maxTokens -
tokenBuffer`, so the chat does not rebuild its session every turn once the
context is full.

## Images, audio and LoRA

Configure a model-specific projector resolver on `LlamaEngineProvider`:

```dart
final provider = LlamaEngineProvider(
  projectorResolver: (spec, config) async =>
      '/absolute/mmproj.gguf',
);
await FlutterEdgeAi.initialize(inferenceEngines: [provider]);
```

Return a browser URL on Web, including an app-owned cached blob URL. Native
resolvers return an installed local path; SDK-managed downloads are not exposed. The app owns projector
installation and exact model/projector pairing: core has no GGUF projector
slot. The connector probes the loaded projector's vision/audio capabilities.
Set `supportImage`/`supportAudio` on `getActiveModel` and enable the corresponding
chat/session modality. Encoded image/audio bytes map directly to llamadart
content parts; `maxNumImages` is enforced per input message. The text-template
budget preflight does not estimate media embeddings; the runtime enforces its
actual multimodal context requirements. `visualTokenBudget` is refused:
llamadart sets image tokens when the projector loads, not per session. Video
(`Message.withVideo`) is refused too. Separate encoder backend overrides
are unavailable in llamadart and fail explicitly.

Installed native adapters load once with the model. Sessions may override them
with `loraPath`; the override is removed and the installed adapter restored before
a peer runs. Missing local override files fail before runtime mutation. Installed `InferenceModelSpec`
LoRA companions are resolved through core's file manager and used by default.
A rejected adapter remains recoverable if restoring the installed adapter succeeds.
Failed restoration or an SDK-reported unusable native context closes the model;
reload it before any peer can infer. Disposal/cleanup failures are reported,
and an inference error remains the primary error when cleanup also fails.
This connector does not wire Web LoRA, even when the bridge supports it.
Installed and per-session Web adapters are rejected explicitly.
Core restores the model and its paired LoRA after restart. If the adapter is
missing, it restores neither rather than silently loading the base model.
GGUF adapter filenames use `model__adapter.gguf`. Typed tool history was added
in core 2.4.0 and the embedding SPI in 2.5.0; connector 0.1.0 requires core
2.6.0 for response formats and the session SPI.

## Compatibility boundaries

Declare `ModelFileType.gguf`; the connector selects by type rather than filename.
MediaPipe does not claim this type, so provider registration order is irrelevant.
Core now owns imported-file restart restoration; the connector has no preference
reader or activation workaround. Engine contracts use `engine.dart`, and Web URL resolution uses
`engine_web.dart`. Shipped code imports no core internals.

Core 2.3.0 passes the real active model identity to the provider on Web.
The connector selects the supplied spec directly; unrelated binary formats
are rejected. Core reuses the loaded model for unchanged requests, and waits
for a closing model to finish teardown before loading its replacement.
Web resolves core's installed blob/network URLs. Use `WebStorageMode.cacheApi`
or `none`; this connector passes llamadart a URL and does not accept OPFS stream
handles (llamadart 0.32 added file-handle sources, which it does not wire).
Missing bridge assets, unavailable GPU, unsupported projector/template grammar
combinations and runtime capability skew fail with actionable errors. The NPU
is experimental on Android arm64 only ([Hexagon NPU](platforms.md#hexagon-npu)).
LiteRT activation/MTP controls and MediaPipe LoRA ranks remain unsupported for
this GGUF adapter. They describe other engines and cannot be meaningfully
forwarded to llama.cpp through this contract.

Backend reporting uses the runtime backend name, not the requested offload count.
Explicit GPU requests reject a reported CPU backend; unknown identity stays unknown. Runtime usage drives metrics; output tokens are zero/unknown when usage is not
reported. Throughput includes prefill. The demo labels missing output counts as unavailable. Completed turns commit history. Cancellation/errors remove pending user input and
partial assistant output; results of already committed tool calls are retained.

Omitted output caps use remaining rendered context. A truncated tool turn or an
empty completion throws and rolls back. Completed results of prior committed tool
calls survive interruption; replay groups thinking, text and calls in one assistant turn.

## Errors and restored history

Invalid configuration or replay payloads throw `ArgumentError`; unsupported
features throw `UnsupportedError`. Closed/invalid runtime state, empty answers,
malformed generated tools and incomplete tool turns throw `StateError`.
SDK unsupported/model-format/argument failures map to standard `UnsupportedError`
or `ArgumentError`; load-time `LlamaModelException` is preserved so callers can attempt resource-related
fallback (the SDK cannot distinguish corrupt weights from out-of-memory loads).
Other SDK failures map to `StateError`, retaining the original cause and stack. A failed shared-runtime recovery
closes the model so core can reload it; the original failure remains in diagnostics.

`fullHistory` retains committed visible turns across context trimming and close,
so it can be persisted or replayed into a replacement model. Only runtime history
is trimmed. `clearHistory(replayHistory: ...)` commits validated completed turns;
a trailing user input remains staged and rolls back on stop/error. Replayed tool calls read core's typed `Message.toolCalls` through `toolCallsOf`,
with owned argument copies. Text-only histories also accept core's `{"name": "search", "parameters": {"q": "value"}}`, a JSON list of
those objects, and the OpenAI `tool_calls` wrapper. Missing IDs are assigned by the
session; ordinary results pair unanswered calls by name in order. Use
`Message.toolResponse(toolCallId: ...)` when repeated names need results delivered
out of order; retain `toolCallId` when serializing an incompletely answered group. Completed
parallel results are recorded in call order so ordinary core Message fields replay
without losing their association.

Chat `tokenBuffer` must be nonnegative and smaller than `maxTokens`. It is a
trimming target, not a reservation that rejects a valid latest input. Output
caps must be positive and are reduced to the actual remaining rendered context.


Historical tool turns remain replayable under `ToolChoice.none`; that choice
forbids newly generated calls. While the history has no tool call or result, `none`
sends no tool declarations at all; once it has, they stay declared for the replay. Results are rendered and persisted in call order.
Missing, reused or non-nine-character-alphanumeric historical IDs receive unique
nine-character alphanumeric IDs, with explicit result references remapped together. An unanswered ID cannot
be reused. Core tool-result copies and equality retain `toolCallId`.

Tool declarations are preflighted against cached template metadata before replacing
an existing chat, without waiting for its running generation. A successful
replacement cancels that turn; an invalid tool declaration leaves it usable. GLM-4.5, Laguna and Hunyuan-V3 accept the SDK's typed parameter
subset; schemas requiring richer constraints fail explicitly for those grammars.
Other templates receive the full schema, but the grammar may enforce only part of it.
Measured on llamadart 0.20.1 and not rechecked on 0.29.0, 0.30.0 or 0.35.0, Qwen3-Coder and Qwen3.5 allow free text for top-level string
arguments, including strings with an `enum` or `pattern`; llamadart 0.30.0's changelog says its Qwen3-Coder XML
grammar now limits string `enum` and `const` arguments (not run here). Seed-OSS constrains the
tool name and, from llamadart 0.30.0, each tool's parameter names and their values, taken from
that tool's full schema: its changelog says the grammar holds each tool's arguments to their types
and string enums (not run here).
Validate argument values in the app before invoking either model’s tools.

If any tool cannot be represented as typed
parameters, the entire set omits that typed view so shared XML grammars do not
lose argument names. The adapter keeps its schema bridge: llamadart's
`ToolDefinition.fromJsonSchema` supports a narrower set of formats and rejects
formats such as Qwen3 Coder XML. XML nullable-string decoding is a separate SDK
limitation; nullable string arguments can come back as text instead of calls.
Use scalar string properties for those models until the SDK parser is fixed.

The connector rejects a loaded context smaller than requested; request a smaller
`maxTokens` explicitly rather than relying on a silent Web fallback. A fatal SDK
state failure during generation, tokenization or chat preflight closes and evicts
the model. Reload it, then replay the saved `fullHistory`.
