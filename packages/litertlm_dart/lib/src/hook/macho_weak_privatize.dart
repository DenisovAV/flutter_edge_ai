// Keeps the weak definitions of a Mach-O dylib private to it, for
// hook/build.dart.
//
// Google's iOS LiteRT-LM framework (`CLiteRTLM.framework`, LiteRT-LM v0.20.1)
// exports its own Abseil (and other C++ templates) as weak definitions under
// Abseil's unversioned names, and binds its own uses of them by weak lookup.
// dyld resolves a weak lookup to the first loaded image that defines the
// name (dyld-1378 `Loader::resolveSymbol`, `BIND_SPECIAL_DYLIB_WEAK_LOOKUP`:
// every loader with `hasWeakDefs`, in load order), so in an app that already
// links another Abseil (MediaPipe Tasks GenAI's) the framework runs that
// Abseil's code on its own data and crashes in its static initializers. The
// macOS dylib of the same release exports no Abseil symbol at all.
//
// This edit binds each such use to the framework's own definition and takes
// the framework out of other images' weak lookups, without moving a byte:
// - chained fixups (the device slice): an import whose library ordinal is
//   BIND_SPECIAL_DYLIB_WEAK_LOOKUP (-3) and whose name the image exports gets
//   BIND_SPECIAL_DYLIB_SELF (0), which dyld resolves in the image itself;
// - opcode fixups (the simulator slice): the weak-bind stream, whose entries
//   dyld resolves by weak lookup, keeps only the entries of names the image
//   does not define, re-encoded with absolute addresses and padded with
//   BIND_OPCODE_DONE to its old size; the image's own uses keep the address
//   of its own definition that the rebases already give them;
// - the header loses MH_WEAK_DEFINES, so no other image's weak lookup
//   considers this one (dyld reads `hasWeakDefs` from that flag alone, so the
//   export trie's weak flags no longer matter); MH_BINDS_TO_WEAK stays while
//   any weak lookup is left (libc++'s typeinfo and operator delete).
//
// Anything else than this shape is refused: the edit is pinned to the
// published input bytes, and the hook checks its output against a pinned
// sha256 too.
import 'dart:convert';
import 'dart:typed_data';

import 'package:litertlm_dart/src/runtime/macho.dart';
import 'package:meta/meta.dart' show visibleForTesting;

const _mhWeakDefines = 0x8000;
const _mhBindsToWeak = 0x10000;
const _lcDyldInfoOnly = 0x80000022;
const _lcDyldExportsTrie = 0x80000033;
const _lcDyldChainedFixups = 0x80000034;
const _weakLookup = -3;

/// What [privatizeWeakDefinitions] changed.
typedef WeakPrivatization = ({
  Uint8List bytes,
  int importsBoundToSelf,
  int weakLookupsLeft,
  int weakBindEntriesDropped,
});

/// A copy of the 64-bit Mach-O dylib [input] whose own weak definitions are
/// bound to itself and hidden from other images' weak lookups (see the file
/// comment). Throws [FormatException] for a file it does not know how to
/// edit.
WeakPrivatization privatizeWeakDefinitions(Uint8List input) {
  final out = Uint8List.fromList(input);
  final data = ByteData.sublistView(out);
  final commands = machOLoadCommands(out);
  const mhDylib = 6;
  if (data.getUint32(12, Endian.little) != mhDylib) {
    throw const FormatException('not a dylib (MH_DYLIB)');
  }
  void inFile(int off, int size, String what) {
    if (off < 0 || size < 0 || off + size > out.length) {
      throw FormatException('$what runs past the end of the file');
    }
  }

  MachOLoadCommand? one(int cmd) {
    final found = [
      for (final c in commands)
        if (c.cmd == cmd) c,
    ];
    if (found.length > 1) {
      throw FormatException(
        'more than one load command 0x${cmd.toRadixString(16)}',
      );
    }
    return found.isEmpty ? null : found.single;
  }

  final chained = one(_lcDyldChainedFixups);
  final dyldInfo = one(_lcDyldInfoOnly);
  if ((chained == null) == (dyldInfo == null)) {
    throw const FormatException(
      'expected either chained fixups or LC_DYLD_INFO_ONLY, not both or none',
    );
  }
  final trie = dyldInfo != null
      ? (
          off: data.getUint32(dyldInfo.offset + 40, Endian.little),
          size: data.getUint32(dyldInfo.offset + 44, Endian.little),
        )
      : switch (one(_lcDyldExportsTrie)) {
          final c? => (
            off: data.getUint32(c.offset + 8, Endian.little),
            size: data.getUint32(c.offset + 12, Endian.little),
          ),
          null => throw const FormatException('no export trie'),
        };
  inFile(trie.off, trie.size, 'the export trie');
  final exported = machOExportedNames(out, trie.off, trie.size);

  var toSelf = 0, left = 0, dropped = 0;
  if (chained != null) {
    final off = data.getUint32(chained.offset + 8, Endian.little);
    final size = data.getUint32(chained.offset + 12, Endian.little);
    inFile(off, size, 'the chained fixups');
    (toSelf, left) = _rewriteChainedImports(out, data, off, size, exported);
  } else {
    final c = dyldInfo!.offset;
    for (final (off, size) in [
      (
        data.getUint32(c + 16, Endian.little),
        data.getUint32(c + 20, Endian.little),
      ),
      (
        data.getUint32(c + 32, Endian.little),
        data.getUint32(c + 36, Endian.little),
      ),
    ]) {
      inFile(off, size, 'a bind stream');
      if (_bindsBy(out, off, size).any((b) => b.ordinal == _weakLookup)) {
        throw const FormatException(
          'a bind or lazy bind by weak lookup outside the weak-bind stream',
        );
      }
    }
    final weakOff = data.getUint32(c + 24, Endian.little);
    final weakSize = data.getUint32(c + 28, Endian.little);
    inFile(weakOff, weakSize, 'the weak-bind stream');
    (dropped, left) = _rewriteWeakBinds(out, weakOff, weakSize, exported);
  }

  var flags = data.getUint32(24, Endian.little);
  if (flags & _mhWeakDefines == 0) {
    throw const FormatException('the image defines no weak symbols');
  }
  flags &= ~_mhWeakDefines;
  if (left == 0) flags &= ~_mhBindsToWeak;
  data.setUint32(24, flags, Endian.little);
  return (
    bytes: out,
    importsBoundToSelf: toSelf,
    weakLookupsLeft: left,
    weakBindEntriesDropped: dropped,
  );
}

/// The names the export trie at [off] (of [size] bytes) of [bytes] exports.
Set<String> machOExportedNames(Uint8List bytes, int off, int size) {
  final names = <String>{};
  final end = off + size;
  void walk(int node, List<int> prefix, int depth) {
    if (depth > 4096) throw const FormatException('export trie too deep');
    var p = off + node;
    if (p >= end) throw const FormatException('export trie node out of range');
    final (terminal, afterSize) = _uleb(bytes, p);
    if (terminal > 0) names.add(utf8.decode(prefix));
    p = afterSize + terminal;
    if (p >= end) throw const FormatException('export trie node out of range');
    final children = bytes[p++];
    for (var i = 0; i < children; i++) {
      final nul = bytes.indexOf(0, p);
      if (nul < 0 || nul >= end) throw const FormatException('bad trie edge');
      final edge = bytes.sublist(p, nul);
      final (child, next) = _uleb(bytes, nul + 1);
      p = next;
      walk(child, [...prefix, ...edge], depth + 1);
    }
  }

  walk(0, const [], 0);
  return names;
}

(int, int) _rewriteChainedImports(
  Uint8List bytes,
  ByteData data,
  int header,
  int size,
  Set<String> exported,
) {
  if (size < 28) throw const FormatException('chained fixups header too short');
  final version = data.getUint32(header, Endian.little);
  final importsOffset = data.getUint32(header + 8, Endian.little);
  final symbolsOffset = data.getUint32(header + 12, Endian.little);
  final count = data.getUint32(header + 16, Endian.little);
  final format = data.getUint32(header + 20, Endian.little);
  final symbolsFormat = data.getUint32(header + 24, Endian.little);
  if (version != 0 || symbolsFormat != 0) {
    throw FormatException(
      'chained fixups version $version, symbols format $symbolsFormat',
    );
  }
  final (stride, ordinalBits) = switch (format) {
    1 => (4, 8), // DYLD_CHAINED_IMPORT
    2 => (8, 8), // DYLD_CHAINED_IMPORT_ADDEND
    3 => (16, 16), // DYLD_CHAINED_IMPORT_ADDEND64
    _ => throw FormatException('chained imports format $format'),
  };
  final ordinalMask = (1 << ordinalBits) - 1;
  if (importsOffset + count * stride > size || symbolsOffset > size) {
    throw const FormatException('chained imports run past the fixups data');
  }
  var toSelf = 0, left = 0;
  for (var i = 0; i < count; i++) {
    final at = header + importsOffset + i * stride;
    final value = format == 3
        ? data.getUint64(at, Endian.little)
        : data.getUint32(at, Endian.little);
    var ordinal = value & ordinalMask;
    if (ordinal > ordinalMask - 16) ordinal -= ordinalMask + 1;
    if (ordinal != _weakLookup) continue;
    final nameOffset = format == 3 ? value >> 32 : value >> 9;
    final start = header + symbolsOffset + nameOffset;
    final nul = start < header + size ? bytes.indexOf(0, start) : -1;
    if (nul < 0 || nul >= header + size) {
      throw const FormatException('import name outside the fixups data');
    }
    final name = utf8.decode(bytes.sublist(start, nul));
    if (!exported.contains(name)) {
      left++;
      continue;
    }
    // BIND_SPECIAL_DYLIB_SELF is 0: clear the ordinal field.
    if (format == 3) {
      data.setUint64(at, value & ~ordinalMask, Endian.little);
    } else {
      data.setUint32(at, value & ~ordinalMask, Endian.little);
    }
    toSelf++;
  }
  return (toSelf, left);
}

/// One bind of an opcode stream: where, and against what.
typedef _Bind = ({
  int ordinal,
  String name,
  int symbolFlags,
  int type,
  int addend,
  int segment,
  int offset,
});

List<_Bind> _bindsBy(Uint8List b, int off, int size, {bool weak = false}) {
  final binds = <_Bind>[];
  var i = off;
  final end = off + size;
  var ordinal = weak ? _weakLookup : 0, symbolFlags = 0, type = 1;
  var addend = 0, segment = 0, offset = 0;
  var name = '';
  void bind() => binds.add((
    ordinal: ordinal,
    name: name,
    symbolFlags: symbolFlags,
    type: type,
    addend: addend,
    segment: segment,
    offset: offset,
  ));
  while (i < end) {
    final op = b[i] & 0xf0, imm = b[i] & 0x0f;
    i++;
    switch (op) {
      case 0x00: // DONE
        if (weak) return binds;
      case 0x10: // SET_DYLIB_ORDINAL_IMM
        ordinal = imm;
      case 0x20: // SET_DYLIB_ORDINAL_ULEB
        (ordinal, i) = _uleb(b, i);
      case 0x30: // SET_DYLIB_SPECIAL_IMM
        ordinal = imm == 0 ? 0 : imm - 16;
      case 0x40: // SET_SYMBOL_TRAILING_FLAGS_IMM
        final nul = b.indexOf(0, i);
        if (nul < 0 || nul >= end) throw const FormatException('bad symbol');
        name = utf8.decode(b.sublist(i, nul));
        symbolFlags = imm;
        i = nul + 1;
      case 0x50: // SET_TYPE_IMM
        type = imm;
      case 0x60: // SET_ADDEND_SLEB
        (addend, i) = _sleb(b, i);
      case 0x70: // SET_SEGMENT_AND_OFFSET_ULEB
        segment = imm;
        (offset, i) = _uleb(b, i);
      case 0x80: // ADD_ADDR_ULEB
        final int add;
        (add, i) = _uleb(b, i);
        offset += add;
      case 0x90: // DO_BIND
        bind();
        offset += 8;
      case 0xA0: // DO_BIND_ADD_ADDR_ULEB
        bind();
        final int add;
        (add, i) = _uleb(b, i);
        offset += add + 8;
      case 0xB0: // DO_BIND_ADD_ADDR_IMM_SCALED
        bind();
        offset += imm * 8 + 8;
      case 0xC0: // DO_BIND_ULEB_TIMES_SKIPPING_ULEB
        final int count, skip;
        (count, i) = _uleb(b, i);
        (skip, i) = _uleb(b, i);
        for (var k = 0; k < count; k++) {
          bind();
          offset += skip + 8;
        }
      default:
        throw FormatException('bind opcode 0x${op.toRadixString(16)}');
    }
  }
  return binds;
}

/// Test seam: [_rewriteWeakBinds] on a bare weak-bind stream.
@visibleForTesting
(int, int) rewriteWeakBindStreamForTest(
  Uint8List b,
  int off,
  int size,
  Set<String> exported,
) => _rewriteWeakBinds(b, off, size, exported);

/// Test seam: the binds of a weak-bind stream, as dyld reads them.
@visibleForTesting
List<({String name, int flags, int type, int addend, int segment, int offset})>
weakBindsForTest(Uint8List b, int off, int size) => [
  for (final x in _bindsBy(b, off, size, weak: true))
    (
      name: x.name,
      flags: x.symbolFlags,
      type: x.type,
      addend: x.addend,
      segment: x.segment,
      offset: x.offset,
    ),
];

(int, int) _rewriteWeakBinds(
  Uint8List b,
  int off,
  int size,
  Set<String> exported,
) {
  final binds = _bindsBy(b, off, size, weak: true);
  // An entry flagged as a strong definition overrides other images' weak
  // ones; this edit has no rule for it, so it is refused rather than dropped.
  const nonWeakDefinition = 0x8;
  if (binds.any((bind) => bind.symbolFlags & nonWeakDefinition != 0)) {
    throw const FormatException(
      'a weak-bind entry declares a strong definition',
    );
  }
  final kept = [
    for (final bind in binds)
      if (!exported.contains(bind.name)) bind,
  ];
  final droppedNames = {
    for (final bind in binds)
      if (exported.contains(bind.name)) bind.name,
  };
  final encoded = BytesBuilder();
  String? lastName;
  int? lastFlags;
  // dyld keeps the addend across entries: it is written whenever it changes,
  // back to 0 included.
  var lastAddend = 0;
  for (final bind in kept) {
    if (bind.name != lastName || bind.symbolFlags != lastFlags) {
      encoded
        ..addByte(0x40 | bind.symbolFlags)
        ..add(utf8.encode(bind.name))
        ..addByte(0);
      lastName = bind.name;
      lastFlags = bind.symbolFlags;
    }
    encoded.addByte(0x50 | bind.type);
    if (bind.addend != lastAddend) {
      encoded
        ..addByte(0x60)
        ..add(_slebBytes(bind.addend));
      lastAddend = bind.addend;
    }
    encoded
      ..addByte(0x70 | bind.segment)
      ..add(_ulebBytes(bind.offset))
      ..addByte(0x90);
  }
  encoded.addByte(0x00);
  final stream = encoded.takeBytes();
  if (stream.length > size) {
    throw const FormatException('the kept weak binds do not fit');
  }
  b.setRange(off, off + stream.length, stream);
  b.fillRange(off + stream.length, off + size, 0);
  final keptNames = {for (final bind in kept) bind.name};
  return (droppedNames.length, keptNames.length);
}

(int, int) _uleb(Uint8List b, int i) {
  var result = 0, shift = 0;
  while (true) {
    if (i >= b.length) throw const FormatException('uleb past the end');
    final x = b[i++];
    result |= (x & 0x7f) << shift;
    shift += 7;
    if (x < 0x80) return (result, i);
    if (shift > 63) throw const FormatException('uleb too long');
  }
}

(int, int) _sleb(Uint8List b, int i) {
  var result = 0, shift = 0;
  while (true) {
    if (i >= b.length) throw const FormatException('sleb past the end');
    final x = b[i++];
    result |= (x & 0x7f) << shift;
    shift += 7;
    if (x < 0x80) {
      if (shift < 64 && (x & 0x40) != 0) result |= -1 << shift;
      return (result, i);
    }
    if (shift > 63) throw const FormatException('sleb too long');
  }
}

List<int> _ulebBytes(int value) {
  final out = <int>[];
  var v = value;
  do {
    var byte = v & 0x7f;
    v = v >>> 7;
    if (v != 0) byte |= 0x80;
    out.add(byte);
  } while (v != 0);
  return out;
}

List<int> _slebBytes(int value) {
  final out = <int>[];
  var v = value;
  while (true) {
    final byte = v & 0x7f;
    v >>= 7;
    final done = (v == 0 && byte & 0x40 == 0) || (v == -1 && byte & 0x40 != 0);
    out.add(done ? byte : byte | 0x80);
    if (done) return out;
  }
}
