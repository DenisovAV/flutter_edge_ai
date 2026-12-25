## Unreleased
- Non-ASCII text in an MCP server's SSE replies is no longer garbled (#1068).
- `create_calendar_event` and `read_calendar_events` refuse dates and times that do not exist (#1072).

## 0.5.0
- **Breaking**: UI widgets are built on `package:material_ui`; needs Flutter 3.47.
- **Breaking**: `flutter_local_notifications` 23; Android apps need `compileSdk` 37 and AGP 9.1.0.
- `AgentLoop.run` with an image or audio the chat does not take names the chat flag it needs; needs core 2.9.0.

## 0.4.4
- Removes a stray line from the `kitchen-adventure` example skill.

## 0.4.3
- The UI widgets work in a `package:material_ui` app under `MaterialUiCompatibilityBridge`.
- `McpManagerView` no longer throws on "Add server" without a `clientFactory`.

## 0.4.2
- `AgentSession.fromModel` opens its owned chat through `openChat`.

## 0.4.1
- README: each intent's platforms; desktop calendar events open a Google Calendar page.

## 0.4.0
- **Breaking**: `schedule_notification` needs `NativeIntentExecutor(notifications:)`; the agent never initializes the plugin.
- Email and SMS intents write spaces as `%20`, not `+`; README lists each intent's platform declarations.

## 0.3.0
- **Breaking** for exhaustive switches: `EmptyAnswerRetryEvent`; an empty answer after `loadSkill` is retried (`emptyAfterSkillRetries`).
- `NativeIntentExecutor(validators:)`: intents added through `handlers:` no longer fail validation.
- **Behaviour change**: `runIntent`/`runMcp` with a `skillName` run the action they name; `runJs`/`runMcpTool` accepted.
- SKILL.md parsing fixes; object tool arguments reach executors as JSON.

## 0.2.10
- `AgentSession.ask` and `AgentLoop.run` take `audioBytes`: ask with a recording.

## 0.2.9
- Require `flutter_edge_ai` ^2.3.0 (imports its engine library).

## 0.2.8
- Unset sampling values reach the engine unset (#572).
- Require `flutter_edge_ai` ^2.2.0.

## 0.2.7
- Bundled SKILL.md files now ship; `AssetSkillSource.load()` throws when one is missing.
- Require `flutter_edge_ai` 2.x.

## 0.2.6
- Renamed from `flutter_gemma_agent`.

- README: web native-intent behaviour, Android release builds, and installing the agent skills.

## 0.2.5

- fix: drop runSkill's required scriptName — the script comes from the skill's SKILL.md.

## 0.2.4

- docs: document the imageBytes vision API in the package README.

## 0.2.3

- feat: AgentSession.ask / AgentLoop.run accept an optional imageBytes — vision-capable agent turns (requires supportImage: true).
- feat: McpClient advertises MCP protocol revision 2025-11-25 + negotiated-version header on every request.

## 0.2.2

- AgentLoop delegates its tool loop to core generateChatResponseWithTools (single balancing impl); fed-back tool-response now carries the model's original call name.

## 0.2.1

- AgentSession.ask now streams the final answer token-by-token (VoiceSession parity); balance pending tool-calls on a mid-stream error.

## 0.2.0

- Add optional isCancelled to AgentLoop.run / AgentSession.ask for barge-in / cancellation.

## 0.1.0

* Initial pure-Dart foundation: Skill model + SKILL.md parser (Gallery-compatible).
* Sealed SkillResult (text/image/widget/webview/error) + SkillExecutor probe-chain abstraction.
* SkillRegistry (select/discovery string) + in-memory SecretStore (never in prompt).
* Agent loop over existing function-calling: 4 built-in tools, parallel-call dispatch, maxIterations guard.
* AgentSession facade (ask → AgentEvent stream) with two-stage skill discovery + injected secrets.
* TextSkillExecutor (0 deps): text-only persona skills resolve to a no-op acknowledgement.
* McpSkillExecutor + McpClient: call MCP tools over Streamable HTTP with a per-call permission hook (default-deny).
* NativeIntentExecutor: whitelist of 6 OS intents (email/SMS/calendar/notification/date) with param validation, behind user confirm.
* AgentChatView: chat widget over the AgentEvent stream with a collapsible progress panel + inline image/webview/widget results.
* Adaptive SkillManagerView + McpManagerView (bottom sheet on narrow, side panel on wide).
* SecretEditorDialog, McpToolCallPermissionDialog, SkillTesterView, and the add-skill security disclaimer.
* Bundled 8 starter skills (Gallery, Apache-2.0): JS/intent/text covering all four mechanisms.
* AssetSkillSource: load bundled SKILL.md skills + wire JsSkillExecutor to their bundled HTML.
* Verified on Android, iOS, macOS, and Windows; the agent is not supported on web yet (browser LLM runtimes don't reliably emit tool calls).
