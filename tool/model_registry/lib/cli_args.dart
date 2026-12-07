// registry.dart's command line. Each command takes only its own options, so
// an option it does not read (a removed one from an old runbook, one meant
// for another command) is refused rather than ignored; a valued option needs
// a value that is not itself an option, so a missing value cannot swallow the
// next switch; everything else is the command's operands.

/// Command → its options, each mapped to whether it takes a value.
const commandOptions = <String, Map<String, bool>>{
  'check': {'--registry': true},
  'generate': {'--registry': true},
  'live': {'--registry': true},
  'freeze': {'--registry': true},
  'release-check': {'--registry': true, '--scratch': true},
  'pin': {'--registry': true},
  'pub-check': {'--registry': true},
  'evidence': {
    '--registry': true,
    '--device': true,
    '--log-url': true,
    '--date': true,
    '--allow-dirty': false,
    '--allow-local-prebuilt': false,
  },
};

/// Command → how many operands it takes: 0, 1, or at least 1 (-1).
const commandOperands = <String, int>{
  'check': 0,
  'generate': 0,
  'live': 0,
  'pub-check': 0,
  'freeze': 1,
  'release-check': 1,
  'pin': 1,
  'evidence': -1,
};

/// A parsed command line.
final class CliArgs {
  CliArgs(this.command, this.operands, this.values, this.switches);

  final String command;

  /// The arguments that are not options or their values, in order.
  final List<String> operands;

  /// Valued option → its value.
  final Map<String, String> values;

  /// The switches (options without a value) given.
  final Set<String> switches;
}

/// [args] parsed against [commandOptions]; a [FormatException] names what is
/// wrong.
CliArgs parseCliArgs(List<String> args) {
  if (args.isEmpty) throw const FormatException('no command');
  final command = args.first;
  final options = commandOptions[command];
  if (options == null) throw FormatException('unknown command "$command"');
  final operands = <String>[];
  final values = <String, String>{};
  final switches = <String>{};
  for (var i = 1; i < args.length; i++) {
    final arg = args[i];
    if (!arg.startsWith('--')) {
      operands.add(arg);
      continue;
    }
    final valued = options[arg];
    if (valued == null) {
      throw FormatException('$command takes no $arg');
    }
    if (values.containsKey(arg) || switches.contains(arg)) {
      throw FormatException('$arg given twice');
    }
    if (!valued) {
      switches.add(arg);
      continue;
    }
    if (i + 1 >= args.length || args[i + 1].startsWith('--')) {
      throw FormatException('$arg needs a value');
    }
    values[arg] = args[++i];
  }
  final count = commandOperands[command]!;
  if (count == 0 && operands.isNotEmpty) {
    throw FormatException('$command takes no operand: ${operands.join(' ')}');
  }
  if (count == 1 && operands.length != 1) {
    throw FormatException(
      '$command takes one operand, a package; got ${operands.length}',
    );
  }
  if (count < 0 && operands.isEmpty) {
    throw FormatException('$command takes at least one operand');
  }
  return CliArgs(command, operands, values, switches);
}
