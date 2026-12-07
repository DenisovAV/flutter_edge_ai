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

  test('an unknown command is refused', () {
    expect(() => parseCliArgs(['nope']), refused('unknown command'));
    expect(() => parseCliArgs([]), refused('no command'));
  });
}
