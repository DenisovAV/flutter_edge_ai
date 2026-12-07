// registry.dart's command line: each command takes only its own options, a
// valued option needs a value that is not another option, and the rest are
// the command's operands.
import 'package:model_registry/cli_args.dart';
import 'package:test/test.dart';

void main() {
  Matcher refused(String text) => throwsA(
    isA<FormatException>().having((e) => e.message, 'message', contains(text)),
  );

  test('operands, values and switches of evidence', () {
    final a = parseCliArgs([
      'evidence',
      '--device',
      'S25',
      'a.log',
      '--allow-dirty',
      'b.log',
      '--date',
      '2026-12-07',
    ]);
    expect(a.command, 'evidence');
    expect(a.operands, ['a.log', 'b.log']);
    expect(a.values, {'--device': 'S25', '--date': '2026-12-07'});
    expect(a.switches, {'--allow-dirty'});
  });

  test('a removed or misspelt option is refused, not ignored', () {
    expect(
      () => parseCliArgs([
        'release-check',
        'litertlm_dart',
        '--accept-evidence-from',
        '0.20.1',
      ]),
      refused('--accept-evidence-from'),
    );
  });

  test("an option of another command is refused", () {
    expect(
      () => parseCliArgs(['evidence', '--device', 'x', '--scratch', 'd', 'l']),
      refused('evidence takes no --scratch'),
    );
    expect(
      () => parseCliArgs(['check', '--allow-dirty']),
      refused('check takes no --allow-dirty'),
    );
  });

  test('a valued option without its value is refused, so it cannot swallow '
      'the next option', () {
    expect(
      () => parseCliArgs([
        'evidence',
        '--device',
        '--allow-local-prebuilt',
        'a.log',
      ]),
      refused('--device needs a value'),
    );
    expect(
      () => parseCliArgs(['evidence', 'a.log', '--device']),
      refused('--device needs a value'),
    );
  });

  test('an option given twice is refused', () {
    expect(
      () => parseCliArgs(['evidence', '--device', 'a', '--device', 'b', 'l']),
      refused('--device given twice'),
    );
  });

  test('each command takes the operands it reads, no more', () {
    expect(parseCliArgs(['check']).operands, isEmpty);
    expect(
      () => parseCliArgs(['check', 'x']),
      refused('check takes no operand'),
    );
    expect(
      () => parseCliArgs(['freeze', 'a', 'b']),
      refused('freeze takes one operand'),
    );
    expect(
      () => parseCliArgs(['release-check', 'a', 'b']),
      refused('release-check takes one operand'),
    );
    expect(() => parseCliArgs(['pin']), refused('pin takes one operand'));
    expect(
      () => parseCliArgs(['evidence', '--device', 'x']),
      refused('evidence takes at least one operand'),
    );
  });

  test('the options each command reads', () {
    expect(
      parseCliArgs([
        'release-check',
        'litertlm_dart',
        '--scratch',
        'd',
        '--registry',
        'r',
      ]).values,
      {'--scratch': 'd', '--registry': 'r'},
    );
    for (final command in ['check', 'generate', 'live', 'pub-check']) {
      expect(parseCliArgs([command, '--registry', 'r']).values, {
        '--registry': 'r',
      });
    }
    for (final command in ['freeze', 'pin']) {
      expect(parseCliArgs([command, 'p', '--registry', 'r']).values, {
        '--registry': 'r',
      });
    }
    final e = parseCliArgs([
      'evidence',
      '--device',
      'd',
      '--log-url',
      'https://x',
      '--date',
      '2026-12-07',
      '--registry',
      'r',
      '--allow-dirty',
      '--allow-local-prebuilt',
      'l',
    ]);
    expect(e.values.keys, {'--device', '--log-url', '--date', '--registry'});
    expect(e.switches, {'--allow-dirty', '--allow-local-prebuilt'});
  });

  test('an unknown command is refused', () {
    expect(() => parseCliArgs(['nope']), refused('unknown command'));
    expect(() => parseCliArgs([]), refused('no command'));
  });
}
