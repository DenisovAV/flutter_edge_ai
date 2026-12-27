// The C API a test plays: native callables handed to the client as its
// bindings, closed when the test ends.
import 'dart:ffi';

import 'package:litertlm_dart/src/ffi/litert_lm_bindings.dart';
import 'package:test/test.dart';

/// [callable]'s native function; the callable is closed when the test ends.
Pointer<NativeFunction<T>> keepCallable<T extends Function>(
  NativeCallable<T> callable,
) {
  addTearDown(callable.close);
  return callable.nativeFunction;
}

/// Bindings that resolve each C function from [symbols]; any other is an
/// ArgumentError naming it.
LiteRtLmBindings fakeBindings(Map<String, Pointer<NativeType>> symbols) =>
    LiteRtLmBindings.fromLookup(
      <T extends NativeType>(String name) =>
          (symbols[name] ?? (throw ArgumentError('no fake for $name')))
              .cast<T>(),
    );
