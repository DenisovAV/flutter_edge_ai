/// What a file is to the model it belongs to, recorded in its
/// installation by [name]. Shared by the roles whose specs name their files'
/// roles (decision, imageGen); one file today, [model].
final class ModelFileRole {
  /// A role named [name]: not empty, and not `auto` (how a file with no
  /// role, left to its provider to detect, is recorded). A spec refuses
  /// either with [ArgumentError] ([checkModelFileRole]).
  const ModelFileRole(this.name)
    : assert(name != '', 'a role has a name'),
      assert(name != 'auto', '"auto" is recorded for a file with no role');

  /// How the role is recorded.
  final String name;

  /// The model's own file.
  static const model = ModelFileRole('model');

  @override
  bool operator ==(Object other) =>
      other is ModelFileRole && other.name == name;

  @override
  int get hashCode => name.hashCode;

  @override
  String toString() => 'ModelFileRole($name)';
}

/// Throws [ArgumentError] for a [role] no spec records: an empty name, or
/// `auto`. Every spec that names its files' roles calls it.
void checkModelFileRole(ModelFileRole role, String argument) {
  if (role.name.trim().isEmpty || role.name == 'auto') {
    throw ArgumentError.value(
      role.name,
      argument,
      role.name.trim().isEmpty
          ? 'a role has a name'
          : '"auto" is how core records a file whose role its provider '
                'detects; it is no role of its own',
    );
  }
}
