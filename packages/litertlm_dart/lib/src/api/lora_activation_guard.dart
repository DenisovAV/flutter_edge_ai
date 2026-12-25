// Native only: the web engine refuses LoRA adapters.
import 'dart:async';
import 'dart:io' show File, FileStat, FileSystemEntityType, Platform;

import '../runtime/errors.dart' show LiteRtLmNativeException;
import 'config.dart' show LoraConfig;

/// The LoRA adapters an engine has activated, and those LiteRT-LM failed to
/// activate, which the engine refuses from then on.
///
/// LiteRT-LM keeps an id per adapter file on an engine. When an adapter
/// fails to activate (its tensors do not fit the model's LoRA inputs, it was
/// made for another model, memory runs out), LiteRT-LM keeps the id but not
/// the adapter's data, and the next conversation or session that uses the
/// file dereferences a null pointer. So before the first conversation or
/// session with an adapter is created, [activate] activates it once with a
/// throwaway conversation; a native failure there refuses that file on this
/// engine for good, and an activated adapter stays usable.
///
/// LiteRT-LM tells a file by device, inode, size and modification time
/// (Windows: volume, file index and size). An adapter is trusted as
/// activated only when its resolved path, size, modification and change
/// times all match an activated one; it is refused when its size and
/// modification second (Windows: size and creation time) match a failed
/// one, so another path to the same file, a rename or an in-place rewrite is
/// refused too, and so is a different file of the same size written in the
/// same second.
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
  /// adapter not yet activated, alone, so a failure is the adapter's own. A
  /// [LiteRtLmNativeException] from [activate] refuses that adapter, as an
  /// [ArgumentError] naming it; any other error is rethrown and refuses
  /// nothing.
  Future<void> activate(
    LoraConfig lora,
    Future<void> Function({String? loraPath, String? audioLoraPath}) activate,
  ) async {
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
      if (_running case final running?) {
        // Its outcome may refuse or activate these files: look again.
        await running;
        continue;
      }
      final done = Completer<void>();
      _running = done.future;
      try {
        for (final a in pending) {
          try {
            await (a.audio
                ? activate(audioLoraPath: a.path)
                : activate(loraPath: a.path));
          } on LiteRtLmNativeException catch (e) {
            _failures[a.failed] = '$e';
            throw a.refusal('$e');
          }
          _activated.add(a.activated);
        }
        return;
      } finally {
        _running = null;
        done.complete();
      }
    }
  }
}

/// One adapter of a [LoraConfig], with the file's identity read now.
final class _Adapter {
  factory _Adapter(String name, String path) {
    final stat = FileStat.statSync(path);
    if (stat.type == FileSystemEntityType.notFound) {
      throw ArgumentError.value(path, name, 'is not a file');
    }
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
          ? '$size|$changed'
          : '$size|${modified.millisecondsSinceEpoch ~/ 1000}',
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

  /// Matches every file LiteRT-LM could take for this one.
  final String failed;

  ArgumentError refusal(String failure) => ArgumentError.value(
    path,
    name,
    'could not be activated on this engine: LiteRT-LM failed to activate '
    'this adapter, or another file of the same size and modification time '
    '($failure). LiteRT-LM keeps a broken entry for that file afterwards, '
    'and using it again would crash the process, so this engine refuses it. '
    'Check that the adapter was made for this model (its LoRA tensors must '
    'match the model\'s LoRA inputs); a new engine can try it again',
  );
}
