import 'package:flutter_edge_ai_agent/flutter_edge_ai_agent.dart';
import 'package:flutter_test/flutter_test.dart';

/// An intent skill stand-in named after the action (mirrors how [AgentLoop]
/// builds the synthetic intent skill from the model's `intent` tool arg).
Skill _intentSkill(String intent) => Skill(
  name: intent,
  description: '',
  instructions: '',
  type: SkillType.intent,
);

void main() {
  group('NativeIntentExecutor — probe-chain', () {
    final executor = NativeIntentExecutor();

    test('canExecuteSkill is true for intent skills only', () {
      expect(executor.canExecuteSkill(_intentSkill('send_email')), isTrue);
      expect(
        executor.canExecuteSkill(
          const Skill(
            name: 'x',
            description: '',
            instructions: '',
            type: SkillType.js,
          ),
        ),
        isFalse,
      );
      expect(
        executor.canExecuteSkill(
          const Skill(
            name: 'x',
            description: '',
            instructions: '',
            type: SkillType.mcp,
          ),
        ),
        isFalse,
      );
    });

    test('canExecute (core String contract) bridges to the type', () {
      expect(executor.canExecute('intent'), isTrue);
      expect(executor.canExecute('mcp'), isFalse);
    });

    test('whitelist is exactly the six Gallery-parity intents', () {
      expect(executor.whitelistedIntents.toSet(), {
        'send_email',
        'send_text',
        'create_calendar_event',
        'read_calendar_events',
        'schedule_notification',
        'get_current_date_and_time',
      });
    });
  });

  group('NativeIntentExecutor — whitelist enforcement', () {
    test('unknown intent returns ErrorResult, never executes', () async {
      var ran = false;
      final executor = NativeIntentExecutor(
        handlers: {
          // Provide a handler only for a known intent; the unknown one has none.
          'send_email': (_) async {
            ran = true;
            return const TextResult('sent');
          },
        },
      );

      final result = await executor.handleIntent(
        'delete_all_files', // not whitelisted
        '{"path": "/"}',
      );

      expect(result, isA<ErrorResult>());
      expect((result as ErrorResult).message, contains('Unknown intent'));
      expect(ran, isFalse);
    });

    test(
      'execute() on a non-whitelisted intent skill returns ErrorResult',
      () async {
        final executor = NativeIntentExecutor();
        final result = await executor.execute(
          _intentSkill('format_disk'),
          '{}',
        );
        expect(result, isA<ErrorResult>());
        expect((result as ErrorResult).message, contains('Unknown intent'));
      },
    );

    test('isWhitelisted reflects the map', () {
      final executor = NativeIntentExecutor();
      expect(executor.isWhitelisted('send_email'), isTrue);
      expect(executor.isWhitelisted('rm_rf'), isFalse);
    });

    test('injected handler can extend the whitelist (host app seam)', () async {
      final executor = NativeIntentExecutor(
        handlers: {
          'read_calendar_events': (params) async =>
              TextResult('read for ${params['date']}'),
        },
      );
      final result = await executor.handleIntent(
        'read_calendar_events',
        '{"date": "2026-06-26"}',
      );
      expect(result, isA<TextResult>());
      expect((result as TextResult).text, 'read for 2026-06-26');
    });

    test('a date that does not exist never reaches the handler', () async {
      var ran = false;
      final executor = NativeIntentExecutor(
        handlers: {
          'create_calendar_event': (_) async {
            ran = true;
            return const TextResult('created');
          },
        },
      );
      final result = await executor.handleIntent(
        'create_calendar_event',
        '{"title": "Rent", "begin_time": "2027-02-29T10:00:00"}',
      );
      expect(result, isA<ErrorResult>());
      expect(
        (result as ErrorResult).message,
        contains('month 2 of 2027 has 28 days'),
      );
      expect(ran, isFalse);
    });
  });

  group('NativeIntentExecutor — intents the app adds', () {
    test('an added intent without a validator runs unchecked', () async {
      Map<String, dynamic>? seen;
      final executor = NativeIntentExecutor(
        handlers: {
          'start_timer': (params) async {
            seen = params;
            return const TextResult('started');
          },
        },
      );

      final result = await executor.handleIntent(
        'start_timer',
        '{"seconds": 10}',
      );

      expect(result, isA<TextResult>());
      expect(seen, {'seconds': 10});
    });

    test(
      'an added intent runs through execute(), as the loop calls it',
      () async {
        final executor = NativeIntentExecutor(
          handlers: {
            'start_timer': (params) async =>
                TextResult('timer ${params['seconds']} s'),
          },
        );

        final result = await executor.execute(
          _intentSkill('start_timer'),
          '{"seconds": 5}',
        );

        expect((result as TextResult).text, 'timer 5 s');
      },
    );

    test('an added intent with a validator is checked first', () async {
      var ran = 0;
      final executor = NativeIntentExecutor(
        handlers: {
          'start_timer': (_) async {
            ran++;
            return const TextResult('started');
          },
        },
        validators: {
          'start_timer': (params) =>
              params['seconds'] is int ? null : 'missing integer "seconds".',
        },
      );

      final bad = await executor.handleIntent('start_timer', '{}');
      expect(bad, isA<ErrorResult>());
      expect(
        (bad as ErrorResult).message,
        'Invalid parameters for "start_timer": missing integer "seconds".',
      );
      expect(ran, 0, reason: 'validation gates the handler');

      final good = await executor.handleIntent('start_timer', '{"seconds": 3}');
      expect(good, isA<TextResult>());
      expect(ran, 1);
    });

    test('built-in intents keep their validation next to added ones', () async {
      var ran = false;
      final executor = NativeIntentExecutor(
        handlers: {
          'start_timer': (_) async => const TextResult('started'),
          'send_email': (_) async {
            ran = true;
            return const TextResult('sent');
          },
        },
        validators: {'start_timer': (_) => null},
      );

      final result = await executor.handleIntent(
        'send_email',
        '{"extra_email": "garbage"}',
      );

      expect((result as ErrorResult).message, contains('invalid email'));
      expect(ran, isFalse);
    });

    test(
      'a validator for a built-in intent runs after the built-in check',
      () async {
        var ran = false;
        var validated = 0;
        final executor = NativeIntentExecutor(
          handlers: {
            'send_email': (_) async {
              ran = true;
              return const TextResult('sent');
            },
          },
          validators: {
            'send_email': (_) {
              validated++;
              return null;
            },
          },
        );

        final result = await executor.handleIntent(
          'send_email',
          '{"extra_email": "garbage"}',
        );

        expect(
          (result as ErrorResult).message,
          'Invalid parameters for "send_email": '
          'invalid email address "garbage".',
        );
        expect(validated, 0, reason: 'the built-in check runs first');
        expect(ran, isFalse);
      },
    );

    test(
      'the built-in check also runs when the handler is not replaced',
      () async {
        // The default send_email handler reads "extra_email" as a String,
        // which only the built-in check guarantees.
        final executor = NativeIntentExecutor(
          validators: {'send_email': (_) => null},
        );

        final result = await executor.handleIntent('send_email', '{}');

        expect(
          (result as ErrorResult).message,
          'Invalid parameters for "send_email": '
          'missing required string "extra_email".',
        );
      },
    );

    test('a built-in intent runs only when both checks pass', () async {
      var ran = 0;
      final executor = NativeIntentExecutor(
        handlers: {
          'send_email': (_) async {
            ran++;
            return const TextResult('sent');
          },
        },
        validators: {
          'send_email': (params) =>
              params.containsKey('extra_subject') ? null : 'subject required.',
        },
      );

      final noSubject = await executor.handleIntent(
        'send_email',
        '{"extra_email": "a@b.com"}',
      );
      expect(
        (noSubject as ErrorResult).message,
        'Invalid parameters for "send_email": subject required.',
      );
      expect(ran, 0);

      final both = await executor.handleIntent(
        'send_email',
        '{"extra_email": "a@b.com", "extra_subject": "Hi"}',
      );
      expect(both, isA<TextResult>());
      expect(ran, 1);
    });

    test('a validator for a built-in intent needs no handler override', () {
      expect(
        () => NativeIntentExecutor(validators: {'send_email': (_) => null}),
        returnsNormally,
      );
    });

    test('a validator for an intent with no handler throws', () {
      expect(
        () => NativeIntentExecutor(validators: {'start_timer': (_) => null}),
        throwsA(
          isA<ArgumentError>().having(
            (e) => e.invalidValue,
            'invalidValue',
            'start_timer',
          ),
        ),
      );
    });
  });

  group('NativeIntentExecutor — dispatch & data resolution', () {
    test('execute resolves the intent from the synthetic skill name', () async {
      String? seenDate;
      final executor = NativeIntentExecutor(
        handlers: {
          'read_calendar_events': (params) async {
            seenDate = params['date'] as String;
            return const TextResult('ok');
          },
        },
      );

      final result = await executor.execute(
        _intentSkill('read_calendar_events'),
        '{"date": "2026-01-02"}',
      );

      expect(result, isA<TextResult>());
      expect(seenDate, '2026-01-02');
    });

    test(
      'execute falls back to an inline {intent, parameters} payload',
      () async {
        // The synthetic skill is NOT named after a whitelisted intent here; the
        // intent + parameters are carried inside the data payload instead.
        String? seenEmail;
        final executor = NativeIntentExecutor(
          handlers: {
            'send_email': (params) async {
              seenEmail = params['extra_email'] as String;
              return const TextResult('queued');
            },
          },
        );

        final result = await executor.execute(
          _intentSkill('runIntent'), // generic, not whitelisted
          '{"intent": "send_email", '
          '"parameters": {"extra_email": "a@b.com", '
          '"extra_subject": "hi", "extra_text": "yo"}}',
        );

        expect(result, isA<TextResult>());
        expect(seenEmail, 'a@b.com');
      },
    );

    test(
      'inline parameters string that is not valid JSON returns ErrorResult',
      () async {
        // Regression M5: a malformed inner "parameters" string must surface an
        // error, not silently validate the outer wrapper map.
        var handlerRan = false;
        final executor = NativeIntentExecutor(
          handlers: {
            'send_email': (_) async {
              handlerRan = true;
              return const TextResult('queued');
            },
          },
        );

        final result = await executor.execute(
          _intentSkill('runIntent'),
          '{"intent": "send_email", "parameters": "{not valid json"}',
        );

        expect(result, isA<ErrorResult>());
        expect((result as ErrorResult).message, contains('not valid JSON'));
        expect(handlerRan, isFalse);
      },
    );

    test('non-JSON-object data returns ErrorResult', () async {
      final executor = NativeIntentExecutor();
      final result = await executor.handleIntent('send_email', 'not json');
      expect(result, isA<ErrorResult>());
      expect((result as ErrorResult).message, contains('Invalid parameters'));
    });

    test('a throwing handler is caught and surfaced as ErrorResult', () async {
      final executor = NativeIntentExecutor(
        handlers: {'send_email': (_) async => throw StateError('boom')},
      );
      final result = await executor.handleIntent(
        'send_email',
        '{"extra_email": "a@b.com"}',
      );
      expect(result, isA<ErrorResult>());
      expect((result as ErrorResult).message, contains('failed'));
    });

    test(
      'a throwing validator is caught and surfaced as ErrorResult',
      () async {
        var ran = false;
        final executor = NativeIntentExecutor(
          handlers: {
            'start_timer': (_) async {
              ran = true;
              return const TextResult('started');
            },
          },
          validators: {'start_timer': (_) => throw StateError('boom')},
        );

        final result = await executor.handleIntent('start_timer', '{}');

        expect(result, isA<ErrorResult>());
        expect(
          (result as ErrorResult).message,
          'Intent "start_timer" failed: Bad state: boom',
        );
        expect(ran, isFalse);
      },
    );
  });

  group('validateIntentParams — send_email', () {
    test('valid email passes', () {
      expect(
        validateIntentParams('send_email', {
          'extra_email': 'jane@example.com',
          'extra_subject': 'Hi',
          'extra_text': 'Hello',
        }),
        isNull,
      );
    });

    test('missing email rejected', () {
      final err = validateIntentParams('send_email', {'extra_subject': 'Hi'});
      expect(err, isNotNull);
      expect(err, contains('extra_email'));
    });

    test('malformed email rejected', () {
      expect(
        validateIntentParams('send_email', {'extra_email': 'not-an-email'}),
        contains('invalid email'),
      );
      expect(
        validateIntentParams('send_email', {'extra_email': 'a@b'}),
        contains('invalid email'),
      );
    });

    test('non-string optional field rejected', () {
      final err = validateIntentParams('send_email', {
        'extra_email': 'a@b.com',
        'extra_subject': 42,
      });
      expect(err, contains('extra_subject'));
    });

    test(
      'handler validates before acting (bad email never reaches it)',
      () async {
        var ran = false;
        final executor = NativeIntentExecutor(
          handlers: {
            'send_email': (_) async {
              ran = true;
              return const TextResult('sent');
            },
          },
        );
        final result = await executor.handleIntent(
          'send_email',
          '{"extra_email": "garbage"}',
        );
        expect(result, isA<ErrorResult>());
        expect((result as ErrorResult).message, contains('Invalid parameters'));
        expect(ran, isFalse, reason: 'validation must gate the handler');
      },
    );
  });

  group('validateIntentParams — send_text', () {
    test('valid phone passes', () {
      expect(
        validateIntentParams('send_text', {
          'phone_number': '+1 (415) 555-2671',
          'sms_body': 'hi',
        }),
        isNull,
      );
    });

    test('missing phone rejected', () {
      expect(
        validateIntentParams('send_text', {'sms_body': 'hi'}),
        contains('phone_number'),
      );
    });

    test('too-short / non-numeric phone rejected', () {
      expect(
        validateIntentParams('send_text', {'phone_number': '12'}),
        contains('invalid phone'),
      );
      expect(
        validateIntentParams('send_text', {'phone_number': 'call-me'}),
        contains('invalid phone'),
      );
    });
  });

  group('validateIntentParams — create_calendar_event', () {
    test('valid event passes', () {
      expect(
        validateIntentParams('create_calendar_event', {
          'title': 'Standup',
          'description': 'Daily',
          'begin_time': '2026-06-26T09:00:00',
          'end_time': '2026-06-26T09:15:00',
        }),
        isNull,
      );
    });

    test('missing title rejected', () {
      final err = validateIntentParams('create_calendar_event', {
        'begin_time': '2026-06-26T09:00:00',
        'end_time': '2026-06-26T09:15:00',
      });
      expect(err, contains('title'));
    });

    test('non-ISO begin_time rejected', () {
      expect(
        validateIntentParams('create_calendar_event', {
          'title': 'X',
          'begin_time': 'tomorrow at noon',
          'end_time': '2026-06-26T09:15:00',
        }),
        contains('begin_time'),
      );
    });

    test('end before begin rejected', () {
      expect(
        validateIntentParams('create_calendar_event', {
          'title': 'X',
          'begin_time': '2026-06-26T10:00:00',
          'end_time': '2026-06-26T09:00:00',
        }),
        contains('after begin_time'),
      );
    });

    test('ISO begin_time without end_time passes (end defaults to +1h)', () {
      // Regression: small models often omit end_time; it must not be required.
      expect(
        validateIntentParams('create_calendar_event', {
          'title': 'Standup',
          'begin_time': '2026-06-26T09:00:00',
        }),
        isNull,
      );
    });

    test('relative form (day_offset/hour) passes without any ISO string', () {
      // The preferred shape for small models — integers only, no ISO to botch.
      expect(
        validateIntentParams('create_calendar_event', {
          'title': 'Lunch',
          'day_offset': 1,
          'hour': 12,
          'minute': 0,
          'duration_minutes': 90,
        }),
        isNull,
      );
    });

    test('relative form with only title + hour passes (rest defaults)', () {
      expect(
        validateIntentParams('create_calendar_event', {
          'title': 'Focus',
          'hour': 15,
        }),
        isNull,
      );
    });

    test('relative form rejects an out-of-range hour', () {
      expect(
        validateIntentParams('create_calendar_event', {
          'title': 'X',
          'hour': 25,
        }),
        contains('hour'),
      );
    });

    test('present-but-invalid begin_time errors (no silent 9am default)', () {
      // Regression: a begin_time that is present but not a valid ISO string must
      // NOT silently fall into the relative form (a default 9am-today event).
      expect(
        validateIntentParams('create_calendar_event', {
          'title': 'X',
          'begin_time': 12345, // a number, not a string
        }),
        contains('begin_time'),
      );
      expect(
        validateIntentParams('create_calendar_event', {
          'title': 'X',
          'begin_time': '', // empty string
        }),
        contains('begin_time'),
      );
    });
  });

  group('validateIntentParams — read_calendar_events', () {
    test('valid date passes', () {
      expect(
        validateIntentParams('read_calendar_events', {'date': '2026-06-26'}),
        isNull,
      );
    });

    test('missing / bad date rejected', () {
      expect(
        validateIntentParams('read_calendar_events', const {}),
        contains('date'),
      );
      expect(
        validateIntentParams('read_calendar_events', {'date': 'someday'}),
        contains('ISO-8601'),
      );
    });
  });

  group('validateIntentParams — dates and times that do not exist', () {
    // DateTime.parse rolls these over: February 29, 2027 becomes March 1.
    const impossible = {
      '2027-02-29T10:00:00': 'day 29 does not exist',
      '20270229T100000': 'day 29 does not exist',
      '2027-04-31T10:00:00+06:00': 'day 31 does not exist',
      '2027-02-00T10:00:00': 'day 0 does not exist',
      '2027-13-01T10:00:00': 'month 13 does not exist',
      '2027-00-10T10:00:00': 'month 0 does not exist',
      '2027-02-20T25:00:00': 'time 25:00:00 does not exist',
      '2027-02-20T24:30:00': 'time 24:30:00 does not exist',
      '2027-02-20T24:00:01': 'time 24:00:01 does not exist',
      '2027-02-20T24:00:00.1Z': 'time 24:00:00.1 does not exist',
      '2027-02-20T24:00:00,0000001Z': 'time 24:00:00,0000001 does not exist',
      '2027-02-20T10:75:00': 'time 10:75:00 does not exist',
      '2027-02-20T10:00:75': 'time 10:00:75 does not exist',
      '2027-01-01T10:00:00+12:99': 'UTC offset +12:99 does not exist',
      '2027-01-01T10:00:00+25:00': 'UTC offset +25:00 does not exist',
    };
    impossible.forEach((value, reason) {
      test('$value is rejected', () {
        expect(
          validateIntentParams('create_calendar_event', {
            'title': 'X',
            'begin_time': value,
          }),
          allOf(contains('begin_time "$value"'), contains(reason)),
        );
        expect(
          validateIntentParams('create_calendar_event', {
            'title': 'X',
            'begin_time': '2026-06-26T09:00:00',
            'end_time': value,
          }),
          allOf(contains('end_time "$value"'), contains(reason)),
        );
        expect(
          validateIntentParams('read_calendar_events', {'date': value}),
          allOf(contains('date "$value"'), contains(reason)),
        );
      });
    });

    for (final value in [
      '2028-02-29T10:00:00', // a leap year
      '2027-02-28T23:59:59',
      '2027-12-31T10:00:00Z',
      '2027-02-28T23:00:00-05:00', // March 1 in UTC
      '2027-02-20T10+23:59',
      '2027-02-20T10:00:00 -2359',
      '2027-02-20T24:00:00', // ISO-8601 for the end of the day
      '2027-02-20T24:00:00.000Z',
      '+275760-09-13T00:00:00Z', // Dart's latest representable instant
      '2027-02-20 10:00',
      '2027-02-20T10',
      '20270220T1000',
      '2027-02-20',
    ]) {
      test('$value passes', () {
        expect(
          validateIntentParams('create_calendar_event', {
            'title': 'X',
            'begin_time': value,
          }),
          isNull,
        );
        expect(
          validateIntentParams('read_calendar_events', {'date': value}),
          isNull,
        );
      });
    }
  });

  group('validateIntentParams — schedule_notification', () {
    test('valid notification passes', () {
      expect(
        validateIntentParams('schedule_notification', {
          'title': 'Pills',
          'message': 'Take your meds',
          'hour': 8,
          'minute': 30,
        }),
        isNull,
      );
    });

    test('hour / minute out of range rejected', () {
      expect(
        validateIntentParams('schedule_notification', {
          'title': 'x',
          'message': 'y',
          'hour': 25,
          'minute': 0,
        }),
        contains('hour'),
      );
      expect(
        validateIntentParams('schedule_notification', {
          'title': 'x',
          'message': 'y',
          'hour': 8,
          'minute': 99,
        }),
        contains('minute'),
      );
    });

    test('missing message rejected', () {
      expect(
        validateIntentParams('schedule_notification', {
          'title': 'x',
          'hour': 8,
          'minute': 0,
        }),
        contains('message'),
      );
    });

    test('optional explicit date validated when present', () {
      expect(
        validateIntentParams('schedule_notification', {
          'title': 'x',
          'message': 'y',
          'hour': 8,
          'minute': 0,
          'year': 2026,
          'month': 13, // invalid
          'day': 1,
        }),
        contains('month'),
      );
      expect(
        validateIntentParams('schedule_notification', {
          'title': 'x',
          'message': 'y',
          'hour': 8,
          'minute': 0,
          'year': 2026,
          'month': 6,
          'day': 26,
        }),
        isNull,
      );
    });
  });

  group('validateIntentParams — misc', () {
    test('get_current_date_and_time needs no params', () {
      expect(
        validateIntentParams('get_current_date_and_time', const {}),
        isNull,
      );
    });

    test('unknown intent is reported as unknown', () {
      expect(
        validateIntentParams('launch_missiles', const {}),
        contains('unknown intent'),
      );
    });
  });

  group('get_current_date_and_time — pure Dart', () {
    test('formats a fixed DateTime like Gallery (ISO + weekday)', () {
      // 2026-06-26 is a Friday.
      final stamp = currentDateAndTime(DateTime(2026, 6, 26, 14, 5, 9));
      expect(stamp, '2026-06-26T14:05:09 Friday');
    });

    test('zero-pads single-digit components', () {
      final stamp = currentDateAndTime(DateTime(2026, 1, 2, 3, 4, 5));
      // 2026-01-02 is a Friday.
      expect(stamp, '2026-01-02T03:04:05 Friday');
    });

    test('executor get_current_date_and_time returns a TextResult', () async {
      final executor = NativeIntentExecutor();
      final result = await executor.handleIntent(
        'get_current_date_and_time',
        '',
      );
      expect(result, isA<TextResult>());
      expect(
        (result as TextResult).text,
        matches(RegExp(r'^\d{4}-\d{2}-\d{2}T')),
      );
    });
  });
}
