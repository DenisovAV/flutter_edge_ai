// Native only: the web engine refuses LoRA adapters.
import 'dart:async';
import 'dart:io' show File, FileStat, FileSystemEntityType, Platform;

import 'config.dart' show LoraConfig;

/// What [LoraActivationGuard.activate] runs for one adapter: activates it
/// on the engine and returns LiteRT-LM's failure to, with its stack, or null
/// when it activated. A thrown error is not such a failure.
typedef LoraActivation =
    Future<({Object error, StackTrace stack})?> Function({
      String? loraPath,
      String? audioLoraPath,
    });

/// The LoRA adapters an engine has activated, and those LiteRT-LM failed to
/// activate, which the engine refuses from then on.
///
/// LiteRT-LM keeps an id per adapter file on an engine. When an adapter
/// fails to activate (its tensors do not fit the model's LoRA inputs, it was
/// made for another model, memory runs out), LiteRT-LM keeps the id but not
/// the adapter's data, and the next conversation or session that uses the
/// file dereferences a null pointer. So before the first conversation or
/// session with an adapter is created, [activate] activates it once with a
/// throwaway conversation; a failure there refuses that file on this engine
/// for good, and an activated adapter stays usable.
///
/// LiteRT-LM tells a file by device, inode, size and modification time
/// (Windows: volume, file index and size). An adapter is trusted as
/// activated only when its resolved path, size, modification and change
/// times all match an activated one; it is refused when its kind (text or
/// audio), size and modification second (Windows: size and creation time)
/// match a failed one, so another path to the same file, a rename or an
/// in-place rewrite is refused too, and so is a different file of the same
/// size written in the same second.
final class LoraActivationGuard {
  /// Activated adapters, by [_Adapter.activated].
  final _activated = <String>{};

  /// The first failure of each refused file, by [_Adapter.failed].
  final _failures = <String, String>{};

  /// The activation running now: one at a time, so no conversation uses an
  /// adapter whose activation has not ended.
  Future<void>? _running;

  /// Refuses [lora] when one of its adapters failed to activate on this
  /// engine, and runs [activate] (the throwaway conversation) for each
  /// adapter not yet activated, alone, so a failure is the adapter's own.
  /// A failure [activate] returns refuses that adapter for good, as an
  /// [ArgumentError] naming it, thrown with the failure's stack; an error
  /// [activate] throws is rethrown and refuses nothing.
  ///
  /// Every file is read again once all are activated, right before the
  /// caller creates its conversation or session: one that changed since its
  /// activation is an [ArgumentError], since what LiteRT-LM activated may
  /// not be what it opens next. A failed one is refused as it was read
  /// before its activation and as it is after it.
  Future<void> activate(LoraConfig lora, LoraActivation activate) async {
    // The adapters this call activated, by name.
    final activatedNow = <String>{};
    while (true) {
      final adapters = [
        if (lora.loraPath case final path?) _Adapter('loraPath', path),
        if (lora.audioLoraPath case final path?)
          _Adapter('audioLoraPath', path),
      ];
      for (final a in adapters) {
        if (_failures[a.failed] case final failure?) throw a.refusal(failure);
      }
      final pending = [
        for (final a in adapters)
          if (!_activated.contains(a.activated)) a,
      ];
      if (pending.isEmpty) return;
      for (final a in pending) {
        // Changed since this call activated it.
        if (activatedNow.contains(a.name)) throw a.changed();
      }
      if (_running case final running?) {
        // Its outcome may refuse or activate these files: look again.
        await running;
        continue;
      }
      final done = Completer<void>();
      _running = done.future;
      try {
        for (final a in pending) {
          final failure = await (a.audio
              ? activate(audioLoraPath: a.path)
              : activate(loraPath: a.path));
          if (failure != null) {
            // Under the identity LiteRT-LM may have read: the file as it was
            // read before the activation, or as it is after a change.
            _failures[a.failed] = '${failure.error}';
            if (_Adapter.ifFile(a.name, a.path) case final after?) {
              _failures[after.failed] = '${failure.error}';
            }
            Error.throwWithStackTrace(
              a.refusal('${failure.error}'),
              failure.stack,
            );
          }
          _activated.add(a.activated);
          activatedNow.add(a.name);
        }
      } finally {
        _running = null;
        done.complete();
      }
      // Read every file again before the caller's create.
    }
  }
}

/// One adapter of a [LoraConfig], with the file's identity read now.
final class _Adapter {
  factory _Adapter(String name, String path) =>
      ifFile(name, path) ??
      (throw ArgumentError.value(path, name, 'is not a file'));

  /// The adapter at [path], or null when there is no file there.
  static _Adapter? ifFile(String name, String path) {
    final stat = FileStat.statSync(path);
    if (stat.type == FileSystemEntityType.notFound) return null;
    String resolved;
    try {
      resolved = File(path).resolveSymbolicLinksSync();
    } on Object {
      // A path realpath cannot resolve (an Android /proc/self/fd link to a
      // file outside the app) is only never trusted as activated across
      // spellings; the refusal does not use the path.
      resolved = File(path).absolute.path;
    }
    final size = stat.size;
    final modified = stat.modified;
    final changed = stat.changed.microsecondsSinceEpoch;
    return _Adapter._(
      name,
      path,
      activated:
          '$name|$resolved|$size|${modified.microsecondsSinceEpoch}|$changed',
      // On Windows FileStat.changed is the creation time, which an in-place
      // rewrite keeps, as it keeps the file index LiteRT-LM tells a file by.
      failed: Platform.isWindows
          ? '$name|$size|$changed'
          : '$name|$size|${modified.millisecondsSinceEpoch ~/ 1000}',
    );
  }

  _Adapter._(
    this.name,
    this.path, {
    required this.activated,
    required this.failed,
  });

  final String name;
  final String path;

  bool get audio => name == 'audioLoraPath';

  /// Matches only this file as it is now.
  final String activated;

  /// Matches every file of this kind LiteRT-LM could take for this one.
  final String failed;

  ArgumentError refusal(String failure) => ArgumentError.value(
    path,
    name,
    'activation failed on this engine: $failure. LiteRT-LM keeps a broken '
    'entry for this file (and for any it takes for it: another of the same '
    'size and modification time) afterwards, and using it again would crash '
    'the process, so this engine refuses it; a new engine can try it again',
  );

  ArgumentError changed() => ArgumentError.value(
    path,
    name,
    'changed while it was being activated on this engine; use it again once '
    'it is no longer being written',
  );
}
