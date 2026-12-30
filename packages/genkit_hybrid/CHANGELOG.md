# Changelog

## 0.5.3

- Docs: a rule decides before the classifier; samples no longer put `inputSize` before one.

## 0.5.2

- README: genkit_flutter_edge_ai 0.13's role refs and its plugin instance's `warmUp`.

## 0.5.1

- README links the full documentation; the showcase link is in the core README only.

## 0.5.0

- Remove the deprecated composite-model API and `RoutingStrategy` family.

## 0.4.0

- `defineHybridRouter`: one decision per call, rules then a classifier, cloud reachable only through it.
- `HybridRouter.warmUp()` loads classifiers and on-device targets before the first request.
- Deprecate `hybridModel`, `cascadeModel` and the `RoutingStrategy` family; removed in 0.5.0.

## 0.3.1

- A cancel ends a cascade before or during its `accept`, never with a success.
- `UNIMPLEMENTED` falls back to the next branch: another model may have the capability.

## 0.3.0

- **Breaking:** require `genkit` ^1.0.0; each branch runs in its own trace span and honours cancellation.

## 0.2.2

- Update package documentation for the Flutter Edge AI rename.

## 0.2.1

- Widen the `genkit` constraint to `>=0.15.1 <0.17.0` so it works on both genkit 0.15 and 0.16 (no code change — uses only Model/generate/ModelRequest).

## 0.2.0

- Add `CapabilityStrategy`: route by request-required capabilities (vision/audio/tools/json).
- Add `CostStrategy`: budget-gate a premium branch against an app-supplied signal.
- Add `cascadeModel`: escalate to a premium branch when an `accept` predicate rejects the cheap response (non-streaming v1).

## 0.1.1

- Bump `genkit` to `^0.15.1` (from `^0.14.1`). No API or behavioral changes; 32 tests green.

## 0.1.0

Initial release.

- `hybridModel(branches, strategy)` — combine N named Genkit `Model` actions behind one routing policy; returns an ordinary `Model`.
- `hybridModelOnDeviceCloud(onDevice, cloud, strategy)` — binary façade with `kOnDevice` / `kCloud` keys.
- `RoutingStrategy` interface returning an ordered list of branch keys (single = pre-routing, multi = fallback, empty = no decision).
- Built-in strategies: `PreRoutingStrategy`, `FallbackStrategy`, `ConnectivityStrategy`, `InputSizeStrategy`, and combinators `FirstMatch`, `WithFallback`.
- Streaming fallback only before the first emitted token.
- Transient-vs-permanent error policy: fallback on availability errors, immediate propagation of permanent ones.
