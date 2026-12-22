import 'dart:ffi' show Abi;
import 'dart:io' show Platform;

/// This process's `Abi`, as the catalog names hosts.
String? get catalogHostAbi => '${Abi.current()}';

/// The macOS major version (`15` for "Version 15.2 (Build 24C101)"); null
/// off macOS or when the version string does not start with a number.
int? get catalogHostMacOsMajor {
  if (!Platform.isMacOS) return null;
  final match = RegExp(
    r'(\d+)(?:\.\d+)*',
  ).firstMatch(Platform.operatingSystemVersion);
  return match == null ? null : int.tryParse(match.group(1)!);
}
