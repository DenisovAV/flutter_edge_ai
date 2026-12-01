/// The copy-release journal: core's copies an install replaced and could not
/// delete yet (design 5.1, r17 3.8). Its one implementation keeps 2.8's
/// `pending_copy_releases` key and format; `install_rule.dart` encodes and
/// decodes the entries.
abstract interface class CopyReleaseJournal {
  /// The encoded journal, or null when none is stored.
  Future<String?> read();

  /// Stores [encoded], or removes the journal when it is null. Throws when the
  /// write fails.
  Future<void> write(String? encoded);
}
