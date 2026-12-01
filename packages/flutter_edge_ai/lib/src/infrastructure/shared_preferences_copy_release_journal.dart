import 'package:flutter_edge_ai/src/infrastructure/checked_prefs_writes.dart';
import 'package:flutter_edge_ai/src/model_management/constants/preferences_keys.dart';
import 'package:flutter_edge_ai/src/model_management/storage/copy_release_journal.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// [CopyReleaseJournal] under 2.8's `pending_copy_releases` key.
final class SharedPreferencesCopyReleaseJournal implements CopyReleaseJournal {
  const SharedPreferencesCopyReleaseJournal();

  @override
  Future<String?> read() async => (await SharedPreferences.getInstance())
      .getString(PreferencesKeys.pendingCopyReleases);

  @override
  Future<void> write(String? encoded) async {
    final prefs = await SharedPreferences.getInstance();
    if (encoded == null) {
      if (!prefs.containsKey(PreferencesKeys.pendingCopyReleases)) return;
      await checkedRemove(prefs, PreferencesKeys.pendingCopyReleases);
    } else {
      await checkedSetString(
        prefs,
        PreferencesKeys.pendingCopyReleases,
        encoded,
      );
    }
  }
}
