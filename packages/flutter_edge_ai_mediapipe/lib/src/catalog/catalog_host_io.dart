import 'dart:ffi' show Abi;

/// This process's `Abi`, as the catalog names hosts.
String? get catalogHostAbi => '${Abi.current()}';
