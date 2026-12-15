/// The acknowledgement every connector entry that creates a Google task asks
/// for.
///
/// Google's task code may send usage logs (app id, version, task events) once
/// a Google task exists, and the connector has no switch to turn that off.
/// Passing [acknowledged] says the app knows. A class rather than an enum, so
/// a value added in a later release does not break an exhaustive `switch`.
///
/// This is a compile-time acknowledgement only: it is deliberately not stored,
/// persisted or sent anywhere, and nothing at runtime changes with it.
final class GoogleUsageLogging {
  const GoogleUsageLogging._(this.name);

  /// The app knows that Google's code may send usage logs.
  static const acknowledged = GoogleUsageLogging._('acknowledged');

  /// Stable name: `acknowledged`.
  final String name;

  @override
  String toString() => 'GoogleUsageLogging.$name';
}
