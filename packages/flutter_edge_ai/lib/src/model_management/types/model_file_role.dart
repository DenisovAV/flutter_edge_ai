/// What a file is to the model it belongs to (design 12.1), recorded in its
/// installation by [name]. Shared by the roles whose specs name their files'
/// roles (decision, imageGen); one file today, [model].
final class ModelFileRole {
  const ModelFileRole(this.name);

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
