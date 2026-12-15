import 'dart:convert';

import 'package:flutter_edge_ai/flutter_edge_ai.dart' as edge;
import 'package:llamadart/llamadart.dart' as llama;

/// Keeps the complete JSON Schema instead of reducing it to scalar ToolParams.
class SchemaToolDefinition extends llama.ToolDefinition {
  /// Copies an Edge AI tool declaration into llamadart's template vocabulary.
  factory SchemaToolDefinition(edge.Tool tool) {
    final schema =
        jsonDecode(jsonEncode(tool.parameters)) as Map<String, dynamic>;
    if (schema.isEmpty) {
      schema.addAll({'type': 'object', 'properties': <String, dynamic>{}});
    }
    if (tool.name.trim().isEmpty || schema['type'] != 'object') {
      throw ArgumentError(
        'Tool names must be nonempty and parameters must be an object JSON Schema.',
      );
    }
    return SchemaToolDefinition._(tool, schema, _properties(schema));
  }

  SchemaToolDefinition._(
    edge.Tool tool,
    this.schema,
    List<llama.ToolParam>? parameters,
  ) : _typable = parameters != null,
      super(
        name: tool.name,
        description: tool.description,
        parameters: parameters ?? const [],
      );

  final bool _typable;

  /// If any tool has no typed parameter view, every tool of the set drops
  /// its view. Up to llamadart 0.29 the shared XML tool-call grammar derived
  /// one parameter-name union for the whole set, so a partial view forbade
  /// the untypable tools' names; from 0.30 it builds names per tool from
  /// [toJsonSchema], which returns the full schema either way. What remains
  /// is that every tool of such a set reports [requiresFullSchema].
  static List<SchemaToolDefinition> fromTools(List<edge.Tool> tools) {
    final definitions = tools.map(SchemaToolDefinition.new).toList();
    if (definitions.every((tool) => tool._typable)) return definitions;
    return [
      for (var i = 0; i < definitions.length; i++)
        SchemaToolDefinition._(tools[i], definitions[i].schema, null),
    ];
  }

  /// Specialized SDK grammars must not silently discard constraints missing
  /// from their typed-parameter view. Other handlers use the complete schema.
  bool get requiresFullSchema =>
      jsonEncode(_canonical(schema)) !=
      jsonEncode(_canonical(super.toJsonSchema()));

  /// A private copy of the supplied JSON Schema.
  final Map<String, dynamic> schema;

  @override
  Map<String, dynamic> toJsonSchema() =>
      jsonDecode(jsonEncode(schema)) as Map<String, dynamic>;
}

List<llama.ToolParam>? _properties(Map<String, dynamic> schema) {
  final raw = schema.containsKey('properties')
      ? schema['properties']
      : <String, dynamic>{};
  if (raw is! Map<String, dynamic>) {
    throw ArgumentError('Schema properties must be an object.');
  }
  final required = schema.containsKey('required')
      ? schema['required']
      : const <String>[];
  if (required is! List || required.any((name) => name is! String)) {
    throw ArgumentError('Schema required must be a list of strings.');
  }
  var typable = required.every(raw.containsKey);
  final parameters = <llama.ToolParam>[];
  for (final entry in raw.entries) {
    if (entry.value is bool) {
      typable = false;
      continue;
    }
    if (entry.value is! Map<String, dynamic>) {
      throw ArgumentError(
        'Schema properties must be object or boolean schemas.',
      );
    }
    final parameter = _parameter(
      entry.key,
      entry.value as Map<String, dynamic>,
      required.contains(entry.key),
    );
    if (parameter == null || entry.key.isEmpty) {
      typable = false;
    } else {
      parameters.add(parameter);
    }
  }
  return typable ? parameters : null;
}

llama.ToolParam? _parameter(
  String name,
  Map<String, dynamic> schema,
  bool required,
) {
  final description = schema['description'] as String?;
  final values = schema['enum'];
  if (values != null) {
    if (values is! List ||
        values.isEmpty ||
        values.any((value) => value is! String)) {
      return null;
    }
    return llama.ToolParam.enumType(
      name,
      values: values.cast<String>(),
      description: description,
      required: required,
    );
  }
  return switch (schema['type']) {
    'string' => llama.ToolParam.string(
      name,
      description: description,
      required: required,
    ),
    'integer' => llama.ToolParam.integer(
      name,
      description: description,
      required: required,
    ),
    'number' => llama.ToolParam.number(
      name,
      description: description,
      required: required,
    ),
    'boolean' => llama.ToolParam.boolean(
      name,
      description: description,
      required: required,
    ),
    'null' => llama.ToolParam.nullType(
      name,
      description: description,
      required: required,
    ),
    'object' => switch (_properties(schema)) {
      final List<llama.ToolParam> properties => llama.ToolParam.object(
        name,
        properties: properties,
        description: description,
        required: required,
      ),
      _ => null,
    },
    'array' => switch (schema['items']) {
      final Map<String, dynamic> items => switch (_parameter(
        'item',
        items,
        false,
      )) {
        final llama.ToolParam item => llama.ToolParam.array(
          name,
          itemType: item,
          description: description,
          required: required,
        ),
        _ => null,
      },
      _ => null,
    },
    _ => null,
  };
}

Object? _canonical(Object? value) {
  if (value is Map) {
    final keys =
        value.keys
            .cast<String>()
            .where(
              (key) =>
                  key != 'description' && key != 'title' && key != r'$schema',
            )
            .toList()
          ..sort();
    return {for (final key in keys) key: _canonical(value[key])};
  }
  if (value is List) return value.map(_canonical).toList();
  return value;
}

const _stringConstraints = ['enum', 'pattern', 'minLength', 'maxLength'];

// The keywords whose values are schemas, from the JSON Schema 2020-12 core,
// applicator, unevaluated and content vocabularies and from draft-07
// (json-schema.org/draft/2020-12/json-schema-core.html, ...-validation.html;
// draft-07's additionalItems, dependencies and definitions). Draft-07's
// `dependencies` values may also be arrays of property names; those hold no
// schema and are skipped by the walk.
const _schemaMaps = [
  'properties',
  'patternProperties',
  'dependentSchemas',
  'dependencies',
  r'$defs',
  'definitions',
];
const _schemaKeywords = [
  ..._schemaMaps,
  'additionalProperties',
  'additionalItems',
  'unevaluatedProperties',
  'unevaluatedItems',
  'contentSchema',
  'propertyNames',
  'items',
  'prefixItems',
  'contains',
  'anyOf',
  'oneOf',
  'allOf',
  'not',
  'if',
  'then',
  'else',
];

String? _walkEntries(
  Map<dynamic, dynamic> entries,
  String path,
  String? Function(Object?, String) walk,
) {
  for (final entry in entries.entries) {
    final found = walk(entry.value, '$path.${entry.key}');
    if (found != null) return found;
  }
  return null;
}

/// Where a string parameter of [schema] carries `enum`, `const`, `pattern`,
/// `minLength` or `maxLength`, named like the other schema refusals
/// (`tool "name" parameters.path`); null when none does. A node without a
/// `type` counts as a string for `pattern` and the length limits (they apply
/// to strings only), and a `propertyNames` schema is walked like any other.
String? stringConstraintPath(String toolName, Map<String, dynamic> schema) {
  String? walk(Object? node, String path) {
    if (node is List) {
      for (var i = 0; i < node.length; i++) {
        final found = walk(node[i], '$path[$i]');
        if (found != null) return found;
      }
      return null;
    }
    if (node is! Map) return null;
    final type = node['type'];
    final mayBeString =
        type == null ||
        type == 'string' ||
        type is List && type.contains('string');
    final enumValues = node['enum'];
    final stringEnum =
        enumValues is List && enumValues.any((value) => value is String);
    if (mayBeString &&
            _stringConstraints.any(
              (key) => key != 'enum' && node.containsKey(key),
            ) ||
        stringEnum ||
        node['const'] is String) {
      return path;
    }
    // Only schema-bearing keywords are walked: `examples`, `default`, `const`
    // and `enum` values, titles and descriptions are data, not schemas.
    for (final key in _schemaKeywords) {
      final child = node[key];
      if (child == null) continue;
      final String? found;
      if (_schemaMaps.contains(key)) {
        found = child is Map
            ? _walkEntries(
                child,
                key == 'properties' ? path : '$path.$key',
                walk,
              )
            : null;
      } else {
        found = walk(child, '$path.$key');
      }
      if (found != null) return found;
    }
    return null;
  }

  return walk(schema, 'tool "$toolName" parameters');
}
