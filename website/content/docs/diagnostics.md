---
title: Memory Diagnostics
description: "Read process memory diagnostics on Android, iOS, macOS, Linux and Windows: footprint or commit, resident file-backed pages and available memory, with flutter_edge_ai_diagnostics."
meta:
  - property: og:image
    content: https://flutteredge.ai/images/og-image.png
---

`flutter_edge_ai_diagnostics` helps explain what an on-device model costs in
memory. It reads process memory counters and available memory from the OS on
**Android, iOS, macOS, Linux and Windows**, returning a `MemorySnapshot`. It has no native code and no
dependency on `flutter_edge_ai` — it measures the process, whichever engine runs
in it.

## Why not the memory number your profiler shows?

The first "memory used" number people reach for is usually **RSS**, the
*resident set size* — the `RES` column in `top`, `ps -o rss`: every page of the
app that is sitting in physical RAM right now. It is the obvious thing to look
at when a model makes an app heavy, and for a model it answers the wrong
question. (Xcode's memory gauge is the exception: on iOS it already shows the
footprint this package reports.)

RSS adds together two kinds of memory that the OS treats in opposite ways.

**File-backed pages the OS can take back.** LiteRT-LM maps a `.litertlm` file
into memory (`mmap`) instead of reading it into a buffer. Pages of the weights
that the model has touched count in RSS, but they are still just a view of the
file on disk. When memory gets tight the OS drops them and reads them from the
file again later. They are reclaimable, but not free: a model reads weights
on every token, so dropped pages must be read back from storage. Android lmkd
can kill under refault thrashing; the kernel does not necessarily discard every
file page before reclaiming anonymous memory.

**Anonymous memory without a reloadable model file.** Everything the app built itself
and that exists nowhere else: the heap, a copy of the weights in a buffer or on
the GPU, the KV cache, activations. The OS can compress or swap anonymous pages,
but it cannot simply discard live contents and reload them from the model file.

Mapped weights and weights copied into the heap can show similar RSS while
producing different footprint readings. A mapped model still needs a working
set that fits the device to avoid repeated storage reads. On iOS, jetsam enforces
its per-app limit on the footprint rather than RSS.

So this package does not report RSS. It reports:

- **`anonymousBytes`** — the platform's footprint, the Windows commit charge, or `Private_Dirty + SwapPss`;
- **`fileBackedBytes`** (Android, Linux and Windows) — on Android and Linux resident clean pages: mapped files on a CPU backend, and GPU driver buffers too on some GPU backends; on Windows the shareable working set, modified shared pages included. Null on iOS and macOS;
- **`anonymousPeakBytes`** (iOS, macOS and Windows) — the highest footprint (commit on Windows) since the process started. Null on Android and Linux;
- **`availableBytes`** — headroom on iOS, a machine-wide estimate on Android, Linux and Windows, null on macOS.

Take readings before loading, after loading, and during generation. Their
changes help explain the model's memory cost, with the limits below.

## Setup

```
dependencies:
  flutter_edge_ai_diagnostics: ^0.6.1
```

If only `test/` or `integration_test/` uses it, put it under `dev_dependencies`
instead. Neither section strips anything from a release build: what keeps the
package out is not importing it from `lib/`.

```dart
import 'package:flutter_edge_ai_diagnostics/flutter_edge_ai_diagnostics.dart';

if (FlutterEdgeAiDiagnostics.isSupported) {
  final snapshot = await FlutterEdgeAiDiagnostics.memorySnapshot();
  print(snapshot.anonymousBytes);
  print(snapshot.availableBytes);
}
```

## What each field means

| Field | iOS and macOS | Android and Linux | Windows |
|---|---|---|---|
| `anonymousBytes` | `phys_footprint` from `task_info(TASK_VM_INFO)`: on iOS the value jetsam enforces, including IOKit/GPU (Metal) allocations and compressed memory; on macOS the figure Activity Monitor calls "Memory", with no kill limit behind it | `Private_Dirty + SwapPss` from `/proc/self/smaps_rollup`. GPU memory (KGSL, Mali, dmabuf) is mostly outside it; on Adreno most of it is in `fileBackedBytes` instead. On desktop Linux GPU memory is in neither field (see below) | `PagefileUsage` of `K32GetProcessMemoryInfo`, the commit charge (Microsoft documents it as `PrivateUsage`): private memory the process owns, resident, compressed or paged out. Counted when allocated, not when touched, so it reads higher than the other platforms' figures (see below) |
| `fileBackedBytes` | null | `Private_Clean + Shared_Clean` from `/proc/self/smaps_rollup`: resident clean pages (mapped files on a CPU backend, plus GPU driver buffers on some GPU backends, see below). Counts shared pages in full | `WorkingSetSize − PrivateWorkingSetSize`: the shareable working set, every resident page that is not private: mapped files and DLL pages, and modified shared pages too. Null on a Windows that does not fill the extended struct |
| `anonymousPeakBytes` | `ledger_phys_footprint_peak` from the same `task_info` reply: the highest `phys_footprint` since the process started (a lifetime mark, never reset) | null: the kernel keeps no anonymous-only peak | `PeakPagefileUsage`: the highest commit since the process started (a lifetime mark, never reset) |
| `availableBytes` | iOS: `os_proc_available_memory()`, headroom before **this app** hits its limit; null on macOS, which has no per-app limit | `MemAvailable` from `/proc/meminfo`: available on **the whole device or machine**, an optimistic upper bound. On Linux it ignores a cgroup `memory.max` | `ullAvailPhys` from `GlobalMemoryStatusEx`: physical memory available on **the whole machine**, not this app's headroom: Windows does not kill for low memory, and an allocation fails at the commit limit instead (see below) |

On Android and Linux, clean does not mean exclusively file-backed. `Private_Clean` can include anonymous pages read back from swap (zram on Android) and not written since, and `MADV_FREE` pages.  Loading a model under memory pressure can therefore move cold heap memory from `anonymousBytes` into `fileBackedBytes`; the delta is not an exact count of mapped weights.

**Windows commit.** `anonymousBytes` is the commit charge: memory is counted when it is allocated, not when it is touched, so it reads higher than the resident figure and is not comparable with the other platforms. Most of a CPU model's commit arrives at load, while much of its resident memory arrives with the first prompt, when the weights are faulted in.

**Windows commit after a GPU model is closed.** It falls with a delay: it can stay hundreds of MiB above its start for some seconds after `close()` returns ([#749](https://github.com/DenisovAV/flutter_edge_ai/issues/749)). Read it until it stops falling before you compare.

**Windows GPU memory.** Part of a GPU model's memory may be in `anonymousBytes`. `gpuMemory()` returns null on Windows.

**Linux GPU memory.** On desktop Linux, GPU memory is in neither field. On an integrated GPU it is still system RAM that the snapshot does not show. `gpuMemory()` returns null on Linux.

**GPU backends.** On a GPU backend on Adreno, the driver's buffers are mapped through `/dev/kgsl-3d0` and are mostly clean pages, so they are counted here too. A Gemma 4 E2B load adds close to 1 GiB there. With a GPU backend `fileBackedBytes` is therefore not a model-file figure: compare with a run of the same app on the CPU, or subtract `GpuMemoryReading.inFileBackedBytes` from `FlutterEdgeAiDiagnostics.gpuMemory()` (experimental, see below).

The baseline includes every clean mapped file the process has touched. Take a reading before loading and subtract, while interpreting both counters together. Singly mapped dirty file pages count in `Private_Dirty` (inside `anonymousBytes`); `Shared_Dirty` is in neither field. Clean pages and dirty pages do not form a complete split of anonymous and file-backed memory.

The platforms enforce memory differently, and the numbers reflect it:

- **iOS** gives each app a hard limit. `anonymousBytes` is what that limit is
  measured against, and `availableBytes` is how far away it is.
- **Android** has no per-app limit. lmkd kills based on device-wide pressure and
  process priority, and starts well before `MemAvailable` reaches zero. There,
  `anonymousBytes` is what the app holds, not a kill threshold — and a model on
  the GPU backend looks cheaper than it is, because GPU memory is mostly not in
  it.
- **Linux** has no per-app limit either; the OOM killer acts on machine-wide
  (or cgroup) pressure. `anonymousBytes` is what the app holds, not a kill
  threshold.
- **Windows** does not kill a process when RAM runs low. An allocation fails
  once the machine's commit reaches the commit limit (RAM plus the page files),
  not when RAM runs out. `anonymousBytes` is what the app has committed.
  `availableBytes` is machine-wide physical memory, not that headroom: the
  headroom is `ullAvailPageFile` of the same call, "the maximum amount of memory
  the current process can commit" per Microsoft, which this package does not
  read.

## Measure what a model costs

Take a snapshot before loading, after loading, and a few times during
generation. On Android and Linux, neither process counter alone measures the model's
entire memory cost.

```dart
import 'package:flutter/foundation.dart';
import 'package:flutter_edge_ai/flutter_edge_ai.dart';
import 'package:flutter_edge_ai_diagnostics/flutter_edge_ai_diagnostics.dart';

Future<InferenceModel> loadAndMeasure() async {
  if (!FlutterEdgeAiDiagnostics.isSupported) {
    return FlutterEdgeAi.getActiveModel(maxTokens: 1024);
  }
  final before = await FlutterEdgeAiDiagnostics.memorySnapshot();
  final model = await FlutterEdgeAi.getActiveModel(maxTokens: 1024);
  final loaded = await FlutterEdgeAiDiagnostics.memorySnapshot();

  if ((before.anonymousBytes, loaded.anonymousBytes)
      case (final int from, final int to)) {
    debugPrint('model load: anonymousBytes delta ${to - from} bytes');
  }
  debugPrint('still available: ${loaded.availableBytes}');
  return model;
}
```

On Android a snapshot walks the process's page tables: the reads are
asynchronous, so they do not block the isolate, but one costs about 150 ms on a
low-end device (and before Linux 5.10 it stalls the process's mmap calls). On iOS
it is a Mach call that takes microseconds, and on Windows two `kernel32` calls.
Either way, sample during generation on a timer
(at most once a second) rather than every so many chunks, and never on every
frame.

On iOS, compare what a model needs with `availableBytes` before loading it: if
it needs more than the headroom, jetsam kills the app during load. The
**Increased Memory Limit** entitlement raises that limit; **Extended Virtual
Addressing** does not add headroom, it gives the app more address space to map
a large model. Large models need both — see
[Installation → iOS](/docs/installation#ios). On Android
there is no per-app number to compare against: measure on the smallest device
you support and treat `availableBytes` as a best case.

## Null versus an exception

- **A null field** means the value is not reported on this platform or OS version:
  - `anonymousBytes` and `fileBackedBytes` on an Android or Linux kernel without
    `/proc/self/smaps_rollup`. Mainline Linux added it in 4.14, but vendor
    kernels may backport it;
  - `fileBackedBytes` on iOS and macOS, always, and on a Windows that does not fill `PrivateWorkingSetSize`;
  - `anonymousPeakBytes` on Android and Linux, always (the kernel keeps no anonymous-only
    peak), and on an iOS or macOS version whose `task_info` reply predates the
    field;
  - `gpuMemory()` returns null when the device has no reader: always on iOS, macOS, Linux and Windows, and on an Android phone with no `/dev/kgsl-3d0` (a Mali GPU, for one). On an Adreno phone it returns zeros before the process has used the GPU;
  - `availableBytes` on macOS, always: it has no per-app limit;
  - `availableBytes` on iOS when the call returns 0. Apple returns 0 both when
    no limit applies (the simulator) and when the limit is already exceeded, and
    the two cannot be told apart.
- **`MemoryReadException`** means the value should exist and the read failed: a
  kernel error, a permission or I/O error, or a file that lacks a field it
  always carries (for `gpuMemory()`, a missing or unparseable
  `/proc/self/smaps`). On Linux this includes a confined app (a Snap under
  AppArmor) that is refused `/proc/self/smaps_rollup`; on Windows, a
  `K32GetProcessMemoryInfo` that fails with every struct size, a reply that
  lacks a field every Windows writes, or one whose private working set is
  larger than its working set. Do not turn it into zeros.
- **`UnsupportedError`** is thrown by `memorySnapshot()` and `gpuMemory()` off Android, iOS, macOS, Linux and Windows,
  rather than returning empty values. Check `FlutterEdgeAiDiagnostics.isSupported`
  first.

## Web

On the web both calls throw `UnsupportedError`, because the browser does not
expose the memory a model uses. On Chrome, neither `performance.memory`
nor `performance.measureUserAgentSpecificMemory()` (which exists only on a
cross-origin isolated page) counted a `WebAssembly.Memory` or a WebGPU buffer
([#788](https://github.com/DenisovAV/flutter_edge_ai/issues/788)). An app that
holds a `WebAssembly.Memory` can read its `buffer.byteLength`, but that is the
size the memory has grown to: it never shrinks, so it does not fall when a model
closes, and an engine's own memory is usually inside its module, out of the app's
reach. GPU memory is not observable from a page.

## Platforms

Android, iOS, macOS, Linux and Windows. Everything is read through `dart:io` and `dart:ffi`, so the
package has no Kotlin, Swift, Gradle, podspec or CMake.

## GPU memory (experimental)

`FlutterEdgeAiDiagnostics.gpuMemory()` returns a `GpuMemoryReading`, or null when there is no reader for this device. It is a separate call, not a `MemorySnapshot` field, because it costs more and may change.

| Field | Meaning |
|---|---|
| `inAnonymousBytes` | `Private_Dirty` of the process's `kgsl-3d0` mappings: already in `anonymousBytes` |
| `inFileBackedBytes` | `Private_Clean + Shared_Clean` of the same mappings: already in `fileBackedBytes`; subtract it to get the non-GPU file-backed memory |
| `outsideSnapshotBytes` | GPU memory held for the process without a mapping in it. Always null: an app cannot read the per-process counters |

- **What it covers.** Only the Adreno memory that is mapped into the process. A leak in GPU buffers the process never maps does not show here.
- **When it is null.** Always on iOS, macOS, Linux and Windows (Apple's GPU memory is already inside `phys_footprint`), and on an Android phone with no `/dev/kgsl-3d0` (a Mali GPU, for one). On an Adreno phone it is never null: a process that has not used the GPU yet gets zeros. Elsewhere (the web) it throws `UnsupportedError`.
- **How it is read.** From the `kgsl-3d0` mappings in `/proc/self/smaps`. Malformed input, or a missing `smaps`, throws `MemoryReadException` instead of giving a number.
- **Cost.** The kernel builds per-mapping `smaps` mapping by mapping while holding the process's `mmap_lock`, so it can stall the process's other `mmap` calls, on every kernel; do not call it per frame or per token. It takes 0.2 to 0.4 s on a low-end phone. The file is read asynchronously, but decoding and scanning it run on the calling isolate.
- **A reading, not a delta.** It includes what the app's own rendering maps (about 6 MiB in a Flutter app). Take one before loading a model and subtract.
- **Subtracting it from a snapshot is approximate.** `fileBackedBytes` and `inFileBackedBytes` come from two reads of `/proc` a fraction of a second apart, and a GPU mapping grows by hundreds of MiB while a model loads, so the difference can come out negative. Take both back to back while the app is idle, and treat the difference as approximate; the same holds for `inAnonymousBytes` and `anonymousBytes`. `Shared_Dirty` pages of the GPU mappings are in neither.

## Teach your AI assistant

The `flutter-edge-ai-diagnostics` agent skill ships inside `flutter_edge_ai`. Install
it with the others — see [Package Skills](/docs/package-skills).
