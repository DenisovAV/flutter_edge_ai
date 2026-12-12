import '../skill_result.dart';
import 'notification_intent_settings.dart';
import 'notification_messages.dart';

/// Web (and any non-`dart:io`) build of `schedule_notification`.
///
/// `flutter_local_notifications` imports `dart:io` through its Windows
/// implementation, so it is reached only through the conditional-import seam
/// in `native_intent_executor.dart` (`native_intent_notification_io.dart` on
/// native). On the web the executor refuses before calling this; the symbol
/// exists so the package compiles, to WebAssembly included.
Future<SkillResult> scheduleNotification({
  required int id,
  required String title,
  required String message,
  required DateTime when,
  required NotificationIntentSettings settings,
  required String scheduled,
}) async => ErrorResult(noScheduledNotificationsOn('the web'));
