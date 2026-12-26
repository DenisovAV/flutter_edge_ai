// Native only: the web engine refuses LoRA adapters.
import 'dart:async';
import 'dart:io'
    show
        Directory,
        File,
        FileStat,
        FileSystemEntityType,
        FileSystemException,
        Platform;

import 'package:meta/meta.dart' show visibleForTesting;

import '../runtime/errors.dart' show LiteRtLmNativeException;
import 'config.dart' show LoraConfig;
import 'windows_file_identity.dart' show windowsFileKey;

/// LiteRT-LM's report that an adapter did not activate, with its stack.
typedef LoraActivationFailure = ({
  LiteRtLmNativeException error,
  StackTrace stack,
});

/// What [LoraActivationGuard.open] runs to activate one adapter on the
/// engine, given as [loraPath] or [audioLoraPath] (the other null): returns
/// LiteRT-LM's failure to activate it, or null when it activated. A thrown
/// error is not such a failure.
typedef LoraActivation =
    Future<LoraActivationFailure?> Function({
      String? loraPath,
      String? audioLoraPath,
    });

/// The LoRA adapters an engine has activated, and those LiteRT-LM failed to
/// activate, which the engine refuses from then on.
///
/// LiteRT-LM keeps an id per adapter file on an engine. When an adapter
/// fails to activate (for example its tensors do not fit the model's LoRA
/// inputs), LiteRT-LM can keep the id but not the adapter's data, and the
/// next conversation or session that uses the file dereferences a null
/// pointer. So before the first conversation or session with an adapter is
/// created, [open] activates it once with a throwaway conversation; a
/// failure LiteRT-LM reports there (an audio adapter's create, a text
/// adapter's first use) refuses that file on this engine for good, any
/// other error refuses nothing, and an activated adapter stays usable.
///
/// LiteRT-LM tells a file by device, inode, size and modification second
/// (Windows: volume, file index and size), text and audio adapters apart.
/// An adapter is trusted as activated only when its kind, resolved path,
/// size and modification time match an activated one, and refused when it
/// matches a failed one by its kind and LiteRT-LM's key: on Windows the key
/// itself, read from the file; elsewhere Dart reads no device or inode, so
/// size and modification second, which another path to the same file, a
/// rename or an in-place rewrite keep too, and so does a different file
/// this key cannot tell from it.
final class LoraActivationGuard {
  /// A guard that keys files on Windows by [windowsKey]; [windows] and
  /// [windowsKey] are for tests.
  LoraActivationGuard({
    @visibleForTesting bool? windows,
    @visibleForTesting String? Function(String path)? windowsKey,
  }) : _read = _FileReader(
         windows ?? Platform.isWindows,
         windowsKey ?? windowsFileKey,
       );

  final _FileReader _read;

  /// Paths whose identity could not be read after LiteRT-LM failed on them,
  /// with that failure, by [_FileReader.placeOf]: refused by path, as the
  /// key LiteRT-LM may have broken is not known.
  final _unreadable = <String, String>{};

  /// Activated adapters, by [_Adapter.activated].
  final _activated = <String>{};

  /// The [_Adapter.coarse] key each activated path had, by [_Adapter.place].
  final _activatedAt = <String, String>{};

  /// A failure of each refused file, by [_Adapter.coarse].
  final _failures = <String, String>{};

  /// The activation running now: one at a time, so no conversation uses an
  /// adapter whose activation has not ended.
  Future<void>? _running;

  /// Activates [lora]'s adapters with [activate], then runs [create], the
  /// caller's conversation or session.
  ///
  /// Refuses [lora] when one of its adapters failed to activate on this
  /// engine, and activates each adapter not yet activated, alone, so a
  /// failure is the adapter's own. A failure [activate] returns refuses that
  /// adapter for good, as an [ArgumentError] naming it (the first one thrown
  /// with the failure's stack); an error [activate] throws is rethrown and
  /// refuses nothing.
  ///
  /// Every file is read again before and after [create]: LiteRT-LM opens
  /// it in [create], perhaps after waiting for another conversation's turn.
  /// A file that is no longer the one activated is an [ArgumentError] for
  /// this call only: what [create] made goes to [discard] before its first
  /// use, which is where LiteRT-LM activates a text adapter (a failure of
  /// [discard] is printed), and the next call activates the file as it is
  /// then; so is a file gone after [create]. When [create] fails with a
  /// LiteRT-LM error on such files, each of them as it is now is refused for
  /// good, as LiteRT-LM may have activated it in [create], and the path of
  /// one gone by then is refused on this engine. A file changed and changed
  /// back, or moved away, within one native call is not seen.
  ///
  /// On Windows a file's identity is read from the file system: a failed read
  /// before the activation is that [FileSystemException]; after [create]
  /// succeeded, an [ArgumentError] for this call; after LiteRT-LM failed on
  /// the file, its path is refused on this engine (its key is not known). A
  /// file the system cannot even stat is not a file to `dart:io`.
  Future<T> open<T>(
    LoraConfig lora,
    LoraActivation activate,
    Future<T> Function() create,
    Future<void> Function(T created) discard,
  ) async {
    await _activate(lora, activate);
    final T created;
    try {
      created = await create();
    } on LiteRtLmNativeException catch (e, stack) {
      // Every file that is no longer the one activated: LiteRT-LM may have
      // activated each of them in the create. One that is gone or whose
      // identity cannot be read is refused by its path: the key LiteRT-LM
      // may have broken is not known.
      final changed = <_Adapter>[];
      ArgumentError? unreadable;
      for (final (name, path) in _paths(lora)) {
        String? read;
        try {
          final a = _read.ifFile(name, path);
          if (a == null) {
            read = 'no file is there now';
          } else if (!_activated.contains(a.activated)) {
            changed.add(a);
          }
        } on FileSystemException catch (r) {
          read = '$r';
        }
        if (read != null) {
          // Every such path is refused; the first one is the error.
          final refusal = _markUnreadable(name, path, '$e', read);
          unreadable ??= refusal;
        }
      }
      for (final a in changed) {
        _failures.putIfAbsent(a.coarse, () => '$e');
      }
      if (unreadable != null) Error.throwWithStackTrace(unreadable, stack);
      if (changed.isEmpty) rethrow;
      Error.throwWithStackTrace(changed.first.createFailed('$e'), stack);
    }
    for (final (name, path) in _paths(lora)) {
      final ArgumentError refusal;
      try {
        final a = _read.ifFile(name, path);
        if (a != null && _activated.contains(a.activated)) continue;
        refusal = a?.changed() ?? _Adapter.changedAt(name, path);
      } on FileSystemException catch (r) {
        await _discard(discard, created, path);
        throw ArgumentError.value(
          path,
          name,
          'could not be read after this engine opened it ($r); use it again '
          'once it can be read',
        );
      }
      await _discard(discard, created, path);
      throw refusal;
    }
    return created;
  }

  /// Runs [discard] on what a create made with the adapter at [path]; a
  /// failure is printed, so the refusal that follows stays the error.
  static Future<void> _discard<T>(
    Future<void> Function(T created) discard,
    T created,
    String path,
  ) async {
    try {
      await discard(created);
    } on Object catch (e, stack) {
      // ignore: avoid_print
      print(
        '[litertlm_dart] WARNING: the conversation or session created with '
        'the LoRA adapter $path, which changed meanwhile, could not be '
        'deleted: $e\n$stack',
      );
    }
  }

  /// Refuses [path] on this engine by its path after LiteRT-LM failed with
  /// [failure] and its identity could not be read (why: [read]), and returns
  /// the refusal.
  ArgumentError _markUnreadable(
    String name,
    String path,
    String failure,
    String read,
  ) {
    final reason = '$failure, and its identity could not be read ($read)';
    _unreadable.putIfAbsent(_read.placeOf(name, path), () => reason);
    return _Adapter.unreadableRefusal(name, path, reason);
  }

  Future<void> _activate(LoraConfig lora, LoraActivation activate) async {
    // The adapters this call activated, by name.
    final activatedNow = <String>{};
    while (true) {
      for (final (name, path) in _paths(lora)) {
        if (_unreadable[_read.placeOf(name, path)] case final reason?) {
          throw _Adapter.unreadableRefusal(name, path, reason);
        }
      }
      final adapters = _adapters(lora);
      for (final a in adapters) {
        if (_failures[a.coarse] case final failure?) throw a.refusal(failure);
      }
      final pending = [
        for (final a in adapters)
          if (!_activated.contains(a.activated)) a,
      ];
      if (pending.isEmpty) return;
      for (final a in pending) {
        // Changed since this call activated it.
        if (activatedNow.contains(a.name)) throw a.changed();
        // Rewritten where LiteRT-LM still knows it as the file it activated:
        // it would run the old weights.
        if (_activatedAt[a.place] == a.coarse) throw a.stale();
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
            final refusal = a.refusal('${failure.error}');
            // Under the identity LiteRT-LM may have read: the file as it was
            // read before the activation, or as it is after a change.
            _failures.putIfAbsent(a.coarse, () => '${failure.error}');
            try {
              if (_read.ifFile(a.name, a.path) case final after?) {
                _failures.putIfAbsent(after.coarse, () => '${failure.error}');
              }
            } on FileSystemException catch (r) {
              _markUnreadable(a.name, a.path, '${failure.error}', '$r');
            }
            Error.throwWithStackTrace(refusal, failure.stack);
          }
          _activated.add(a.activated);
          _activatedAt[a.place] = a.coarse;
          activatedNow.add(a.name);
        }
      } finally {
        _running = null;
        done.complete();
      }
      // Read every file again: one may have changed meanwhile.
    }
  }

  /// [lora]'s adapters as their files are now.
  List<_Adapter> _adapters(LoraConfig lora) => [
    for (final (name, path) in _paths(lora))
      _read.ifFile(name, path) ??
          (throw ArgumentError.value(path, name, 'is not a file')),
  ];

  static List<(String, String)> _paths(LoraConfig lora) => [
    if (lora.loraPath case final path?) ('loraPath', path),
    if (lora.audioLoraPath case final path?) ('audioLoraPath', path),
  ];
}

/// Reads adapter files: their identity as LiteRT-LM keys them.
final class _FileReader {
  _FileReader(this.windows, this.windowsKey);

  final bool windows;
  final String? Function(String path) windowsKey;

  /// The kind and resolved path of [path].
  String placeOf(String name, String path) {
    try {
      return '$name|${File(path).resolveSymbolicLinksSync()}';
    } on FileSystemException {
      return '$name|${_resolveGone(File(path).absolute.path)}';
    }
  }

  /// [path], whose file realpath cannot resolve, through its nearest
  /// ancestor that resolves: a path refused while its file (or directory)
  /// is gone is the same place once it is there again.
  static String _resolveGone(String path) {
    var ancestor = Directory(path).parent;
    while (true) {
      try {
        var place = ancestor.resolveSymbolicLinksSync();
        // The rest as realpath reads it: each segment that resolves is
        // resolved, and `..` goes up from the place reached so far.
        for (final segment
            in path
                .substring(ancestor.path.length)
                .split(RegExp(Platform.isWindows ? r'[\\/]+' : '/+'))) {
          if (segment.isEmpty || segment == '.') continue;
          if (segment == '..') {
            place = Directory(place).parent.path;
            continue;
          }
          final sep = Platform.pathSeparator;
          place = place.endsWith(sep) || place.endsWith('/')
              ? '$place$segment'
              : '$place$sep$segment';
          try {
            place = File(place).resolveSymbolicLinksSync();
          } on FileSystemException {
            // Not there: kept as written.
          }
        }
        return place;
      } on FileSystemException {
        final up = ancestor.parent;
        // A path no ancestor of which resolves (an Android /proc/self/fd link
        // to a file outside the app) is only never trusted as activated
        // across spellings, and refused by path as written.
        if (up.path == ancestor.path) return path;
        ancestor = up;
      }
    }
  }

  /// The adapter at [path], or null when there is no file there. On Windows
  /// a failed read of its identity is a [FileSystemException].
  _Adapter? ifFile(String name, String path) {
    final stat = FileStat.statSync(path);
    if (stat.type == FileSystemEntityType.notFound) return null;
    final place = placeOf(name, path);
    final size = stat.size;
    final modified = stat.modified;
    // Read after the stat: a file gone in between is no file either.
    final key = windows ? windowsKey(path) : null;
    if (windows && key == null) return null;
    return _Adapter._(
      name,
      path,
      place: place,
      // Not the change time: a chmod or an extended attribute leaves the
      // file LiteRT-LM opens as it was. On Windows LiteRT-LM's key too: a
      // file replaced with the same size and time has another one.
      activated: '$place|$size|${modified.microsecondsSinceEpoch}|${key ?? ''}',
      // LiteRT-LM's own key on Windows; elsewhere Dart reads no device or
      // inode, so the part of LiteRT-LM's key it can read.
      coarse:
          '$name|${key ?? '$size|${modified.millisecondsSinceEpoch ~/ 1000}'}',
    );
  }
}

/// One adapter of a [LoraConfig], with the file's identity read now.
final class _Adapter {
  _Adapter._(
    this.name,
    this.path, {
    required this.place,
    required this.activated,
    required this.coarse,
  });

  final String name;
  final String path;

  bool get audio => name == 'audioLoraPath';

  /// The kind and resolved path.
  final String place;

  /// Matches only this file as it is now.
  final String activated;

  /// Matches this file under every identity LiteRT-LM could give it, and
  /// off Windows, other files of this kind and size modified in the same
  /// second.
  final String coarse;

  ArgumentError refusal(String failure) => ArgumentError.value(
    path,
    name,
    'activation failed on this engine, for this file or another this engine '
    'cannot tell from it (off Windows, one of the same size modified in the '
    'same second): $failure. LiteRT-LM can keep a broken '
    'entry for a file whose activation failed, and using it again would '
    'crash the process, so this engine refuses it; a new engine can try it '
    'again',
  );

  ArgumentError changed() => changedAt(name, path);

  static ArgumentError unreadableRefusal(
    String name,
    String path,
    String reason,
  ) => ArgumentError.value(
    path,
    name,
    'LiteRT-LM failed on this engine: $reason. LiteRT-LM may keep a broken '
    'entry for the file, so this engine refuses this path; a new engine can '
    'try it again',
  );

  static ArgumentError changedAt(String name, String path) =>
      ArgumentError.value(
        path,
        name,
        'changed while this engine activated it or opened it; use it again '
        'once it no longer changes',
      );

  ArgumentError createFailed(String failure) => ArgumentError.value(
    path,
    name,
    'changed while this engine opened it, and LiteRT-LM failed: $failure. '
    'LiteRT-LM may have activated it there and kept a broken entry, so this '
    'engine refuses it, and off Windows any file it cannot tell from it '
    '(same size, modified in the same second); a new engine can try it '
    'again',
  );

  ArgumentError stale() => ArgumentError.value(
    path,
    name,
    'was rewritten with the same size in the same second (on Windows: in '
    'place, with the same size, at any time) after this engine activated it, so '
    'LiteRT-LM would run the weights it activated before; a new engine reads '
    'the file again',
  );
}
