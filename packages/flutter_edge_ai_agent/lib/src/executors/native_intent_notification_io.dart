import 'package:flutter/foundation.dart'
    show TargetPlatform, defaultTargetPlatform;
import 'package:flutter_local_notifications/flutter_local_notifications.dart'
    as fln;
import 'package:timezone/timezone.dart' as tz;

import '../skill_result.dart';
import 'notification_intent_settings.dart';
import 'notification_messages.dart';

/// Native build of `schedule_notification`: checks the permissions the app
/// owns and schedules the notification with `flutter_local_notifications`.
///
/// Reached only through the conditional-import seam in
/// `native_intent_executor.dart`: `flutter_local_notifications` imports
/// `dart:io` (through its Windows implementation), so the web build, which
/// refuses scheduling before it gets here, takes
/// `native_intent_notification_stub.dart` and compiles to WebAssembly.
Future<SkillResult> scheduleNotification({
  required int id,
  required String title,
  required String message,
  required DateTime when,
  required NotificationIntentSettings settings,
  required String scheduled,
}) async {
  final plugin = fln.FlutterLocalNotificationsPlugin();
  // The refusal, or null; and a note for the result.
  final (refusal, note) = switch (defaultTargetPlatform) {
    TargetPlatform.android => (await _androidRefusal(plugin, settings), ''),
    TargetPlatform.iOS => await _darwinCheck(
      plugin
          .resolvePlatformSpecificImplementation<
            fln.IOSFlutterLocalNotificationsPlugin
          >()
          ?.checkPermissions(),
      'iOS',
    ),
    TargetPlatform.macOS => await _darwinCheck(
      plugin
          .resolvePlatformSpecificImplementation<
            fln.MacOSFlutterLocalNotificationsPlugin
          >()
          ?.checkPermissions(),
      'macOS',
    ),
    // flutter_local_notifications has no permission query on Windows; the
    // app's initialize is what the plugin needs there.
    TargetPlatform.windows => (null, ''),
    TargetPlatform.linux => (noScheduledNotificationsOn('Linux'), ''),
    TargetPlatform.fuchsia => (noScheduledNotificationsOn('Fuchsia'), ''),
  };
  if (refusal != null) return ErrorResult(refusal);

  final details = fln.NotificationDetails(
    android: fln.AndroidNotificationDetails(
      settings.androidChannelId,
      settings.androidChannelName,
      icon: settings.androidSmallIcon,
      importance: fln.Importance.defaultImportance,
    ),
    iOS: const fln.DarwinNotificationDetails(),
    macOS: const fln.DarwinNotificationDetails(),
  );

  // The instant in UTC: tz.UTC is a fixed location that needs no time zone
  // database. Loading the database (initializeTimeZones) would reset the
  // app's tz.local to UTC, and tz.local is the app's, not the agent's.
  await plugin.zonedSchedule(
    id: id,
    title: title,
    body: message,
    scheduledDate: tz.TZDateTime.from(when, tz.UTC),
    notificationDetails: details,
    androidScheduleMode: settings.androidExactAlarm
        ? fln.AndroidScheduleMode.exactAllowWhileIdle
        : fln.AndroidScheduleMode.inexactAllowWhileIdle,
  );
  return TextResult('$scheduled$note');
}

/// Why Android cannot take the notification now, or null when it can.
/// Reads the state only; the prompts are the app's.
Future<String?> _androidRefusal(
  fln.FlutterLocalNotificationsPlugin plugin,
  NotificationIntentSettings settings,
) async {
  final android = plugin
      .resolvePlatformSpecificImplementation<
        fln.AndroidFlutterLocalNotificationsPlugin
      >();
  if (android == null) {
    return 'Scheduling notifications failed: flutter_local_notifications '
        'has no Android implementation registered in this app.';
  }
  if (await android.areNotificationsEnabled() != true) {
    return 'Notifications are turned off for this app, so the reminder '
        'would never show. The user can turn them on in the system '
        'settings; the app can ask with requestNotificationsPermission().';
  }
  // The app-wide switch above says nothing about one channel. A channel
  // that does not exist yet is created on first use.
  final channels = await android.getNotificationChannels() ?? const [];
  for (final channel in channels) {
    if (channel.id == settings.androidChannelId &&
        channel.importance == fln.Importance.none) {
      return 'The user turned off "${channel.name}" notifications for this '
          'app, so the reminder would never show. They can turn them back '
          'on in the system settings.';
    }
  }
  if (settings.androidExactAlarm &&
      await android.canScheduleExactNotifications() != true) {
    return 'This app may not schedule exact alarms, so Android would refuse '
        'the reminder. The app can grant SCHEDULE_EXACT_ALARM via '
        'requestExactAlarmsPermission(), declare USE_EXACT_ALARM, or pass '
        'NotificationIntentSettings(androidExactAlarm: false) for an inexact '
        'reminder.';
  }
  return null;
}

/// Why iOS or macOS cannot show the notification (null when it can), and a
/// note for the result. [check] is the platform implementation's
/// `checkPermissions()`, null when none is registered; the permissions must
/// allow notifications, fully or provisionally. A provisional one is
/// delivered quietly, which the note says. Reads the state only; the
/// prompts are the app's.
Future<(String?, String)> _darwinCheck(
  Future<fln.NotificationsEnabledOptions?>? check,
  String platform,
) async {
  if (check == null) {
    return (
      'Scheduling notifications failed: flutter_local_notifications '
          'has no $platform implementation registered in this app.',
      '',
    );
  }
  final permissions = await check;
  if (permissions == null) {
    return (
      'Scheduling notifications failed: flutter_local_notifications '
          'returned no permission state on $platform.',
      '',
    );
  }
  if (permissions.isEnabled) return (null, '');
  if (permissions.isProvisionalEnabled) {
    return (
      null,
      ' It will arrive quietly in Notification Center, with no banner or '
          'sound: the app has provisional permission only.',
    );
  }
  return (
    'Notifications are not allowed for this app, so the reminder would '
        'never show. The user can allow them in the system settings; the '
        'app can ask with requestPermissions().',
    '',
  );
}
