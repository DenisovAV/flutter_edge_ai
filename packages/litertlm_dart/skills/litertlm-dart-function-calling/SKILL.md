---
name: litertlm-dart-function-calling
description: Use when adding function calling (tool calling) with litertlm_dart — declaring a Tool with a JSON Schema, letting the conversation run Tool.execute itself (automaticToolCalling), running the calls yourself with ToolCall and Message.tool, Content.toolResponse, forcing or forbidding calls with ToolChoice, streaming tool calls, or tool call ids. Also use when a send fails after 25 tool rounds, a ToolChoice throws ArgumentError or UnsupportedError, the model gets a Tool not found error, or Gemma 4 answers a tool result with no text. Engine and conversation basics are in litertlm-dart-inference.
---

# Function calling with litertlm_dart

Loading the engine is in litertlm-dart-inference. This skill starts from an `Engine`.

## Rules

1. Import `package:litertlm_dart/litertlm_dart.dart` only.
2. Declare `Tool.parameters` as a JSON Schema object and write `description` as the action the tool performs: the model matches the request against it.
3. A tool with `execute` is run by the conversation (`automaticToolCalling: true`, the default). A tool without it, or `automaticToolCalling: false`, hands the calls to you.
4. `execute` returns any JSON value (a map, a list, a string, a number, a bool or null) and may be `async`. Return errors as data; an exception (a bug in `execute` included) reaches the model only as `Error: …` text and a printed warning, so test `execute` on its own.
5. A `ToolChoice` other than `ToolChoice.auto` works only on Gemma 3, Gemma 3n, Gemma 4 and FunctionGemma bundles; every other model family drops it, so it is refused there.
6. A tool response on a conversation that declares no tools is an `ArgumentError`.

## Automatic: the conversation runs the tools

```dart
import 'package:litertlm_dart/litertlm_dart.dart';

final weather = Tool(
  name: 'get_current_weather',
  description: 'Get the current weather for a city.',
  parameters: {
    'type': 'object',
    'properties': {
      'city': {'type': 'string', 'description': 'The city name.'},
    },
    'required': ['city'],
  },
  execute: (arguments) =>
      {'city': arguments['city'], 'temperature': 25, 'condition': 'sunny'},
);
final engine = await Engine.create(EngineConfig(modelPath: modelPath));
final conversation = await engine.createConversation(
  ConversationConfig(tools: [weather]),
);

final reply = await conversation.sendMessage(
  Message.user("What's the weather like in London?"),
);
print(reply.text);
```

- It runs every call of a reply in order, sends the results back as one `Message.tool`, and continues the same message until a reply calls no tool.
- `sendMessage` returns the last answer; `sendMessageStream` streams the text and thought of every round, not the calls it ran.
- A call to a name no tool declares gets `Error: Tool not found: <name>` and the loop goes on. Errors and non-JSON results are also printed as warnings.
- After 25 rounds of calls in one message the send fails with `TurnFailedException`.
- A stop (`cancel()` or a cancelled subscription) also stops the loop. A stop while the tools run ends the reply with their calls: they have run, only their results were not sent — do not run them again blindly. A close while the tools run ends the reply with `ConversationClosedException`, and the calls after the one running are not run.
- Natively, with a `responseFormat`, a message goes without it while a tool has `execute`, so the model can call it; the replies to tool results keep it. So a reply that calls no tool comes back unconstrained: validate it, or run the tools yourself and send the final turn on a conversation with the format.

## Manual: you run the calls

Leave `execute` out (a reply calling such a tool is returned with nothing run, even beside calls that have it) or set `automaticToolCalling: false`. The calls arrive in `reply.toolCalls`; answer them with `Message.tool`:

```dart
import 'package:litertlm_dart/litertlm_dart.dart';

final weather = Tool(
  name: 'get_current_weather',
  description: 'Get the current weather for a city.',
  parameters: {
    'type': 'object',
    'properties': {
      'city': {'type': 'string', 'description': 'The city name.'},
    },
    'required': ['city'],
  },
);
final engine = await Engine.create(EngineConfig(modelPath: modelPath));
final conversation = await engine.createConversation(
  ConversationConfig(tools: [weather], automaticToolCalling: false),
);
var reply = await conversation.sendMessage(
  Message.user("What's the weather like in London?"),
);
// Bound the loop as the automatic path does (25 rounds).
for (var round = 0; reply.toolCalls.isNotEmpty; round++) {
  if (round == 25) throw StateError('The model kept calling tools.');
  reply = await conversation.sendMessage(
    Message.tool([
      for (final call in reply.toolCalls)
        Content.toolResponse(
          call.name,
          {
            'city': call.arguments['city'],
            'temperature': 25,
            'condition': 'sunny',
          },
          id: call.id,
        ),
    ]),
  );
}
print(reply.text);
```

`ToolCall.id` is the call's id when the model gives one; pass it back as `id:` on `Content.toolResponse`.

## Tool choice

`sendMessage` and `sendMessageStream` take a `toolChoice` for one message:

| Choice | Effect |
|---|---|
| `ToolChoice.auto` | text, calls or both; sent as an explicit auto choice |
| `ToolChoice.none` | no call (the model may still write one as text) |
| `ToolChoice.required` | at least one call |
| `ToolChoice.forcedFunction(name)` | a call of that tool |
| `ToolChoice.allowedTools(names, required: ...)` | only those tools; with `required: true`, one of them (the list is kept as passed, not copied: pass a const list) |

```dart
import 'package:litertlm_dart/litertlm_dart.dart';

Future<Message> askWeather(Conversation conversation) =>
    conversation.sendMessage(
      Message.user("What's the weather like in London?"),
      toolChoice: const ToolChoice.forcedFunction('get_current_weather'),
    );
```

- It applies to the message's first round only; the rounds answering tool results go with no choice, so `required` cannot loop.
- A choice other than `auto` needs a conversation with tools, a send without the response format, and tool names the conversation has; otherwise `ArgumentError`. On a model family other than Gemma 3, 3n, 4 and FunctionGemma, or a bundle whose family cannot be read, it is an `UnsupportedError`.
- Any explicit choice, `ToolChoice.auto` included, builds a constraint: where constrained decoding is not qualified (every NPU, Linux arm64, an unidentified Android GPU; see litertlm-dart-inference) the send fails with `ConstraintUnsupportedException`. Leave `toolChoice` null there.
- On a GPU_ARTISAN bundle (`*-gpu.litertlm`) and on the web, only `auto` is accepted.

## Streaming tool calls

`ConversationConfig(enableToolCallStreaming: true)` streams the tokens of a tool call as `channels['tool_call']` before the call itself arrives in `toolCalls`.

## Traps

- **Gemma 4 answers a tool result with no text.** After an action tool's result (`{'status': 'success'}`, say) Gemma 4 E2B can decide the request is done and end its reply empty; tools that return data were answered. Thinking on (`ThinkingConfig()`) makes a text answer much more likely: natively a conversation with tools keeps the thought behind each call in its context, and litert-community's Gemma 4 E2B and E4B files run with LiteRT-LM's canonical template. A conversation rebuilt from its history replays no thoughts.
- **Thoughts cost context.** With thinking on, four tool turns of Gemma 4 E2B left 1,018 tokens in the KV cache instead of 695.
- **Web.** Tool results go to the model as user text (`Tool <name> returned: <JSON>`); see litertlm-dart-web.
