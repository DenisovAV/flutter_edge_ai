/// The refusal for a platform where `flutter_local_notifications` has no
/// scheduled notifications (`zonedSchedule` throws there).
String noScheduledNotificationsOn(String platform) =>
    'Scheduling notifications is not supported on $platform: '
    'flutter_local_notifications cannot schedule a notification there.';
