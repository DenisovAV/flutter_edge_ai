// The Model Registry page (website/content/docs/registry.md) over the real
// registry: what holds whatever runs are recorded.
import 'dart:io';

import 'package:model_registry/check.dart';
import 'package:model_registry/site.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

/// Elements HTML never closes.
const _void = {'input', 'br', 'img', 'hr', 'meta', 'link', 'wbr'};

void main() {
  final registry = Directory(p.join('..', '..', 'model_registry'));
  final result = checkRegistry(registry);
  final inputs = SiteInputs.read(registry, result.problems);
  final entries = result.entries;
  final page = registryPage(inputs, entries);
  final all = cells(inputs, entries);
  final body = page.substring(page.indexOf('<div class="rg"'));

  test('the page is one HTML block: no blank line inside it', () {
    // Markdown ends an HTML block at a blank line and reads the rest as
    // markdown.
    final block = body.trimRight();
    expect(block.split('\n').where((l) => l.trim().isEmpty), isEmpty);
    expect(block, endsWith('</div>'));
    // The site's markdown is a mustache template too.
    expect(page, isNot(contains('{{')));
  });

  test('every tag is closed, in order', () {
    // jaspr_content's markdown parser drops an end tag that does not close
    // the innermost open element, which would nest the rest of the page
    // wrongly.
    final stack = <String>[];
    for (final m in RegExp(
      r'<(/?)([A-Za-z][A-Za-z0-9-]*)[^>]*>',
    ).allMatches(body)) {
      final (closing, tag) = (m.group(1) == '/', m.group(2)!);
      if (_void.contains(tag.toLowerCase())) continue;
      if (!closing) {
        stack.add(tag);
      } else {
        expect(stack, isNotEmpty, reason: 'stray </$tag> at ${m.start}');
        expect(stack.removeLast(), tag, reason: '</$tag> at ${m.start}');
      }
    }
    expect(stack, isEmpty);
  });

  test('every build is on the page once, with every cell cells() gives it', () {
    final rows = {
      for (final r in RegExp(
        r'<details class="rg-v[^"]*" data-variant="([^"]*)" data-cells="([^"]*)"',
      ).allMatches(body))
        r.group(1)!: r.group(2)!,
    };
    expect(
      RegExp('<details class="rg-v').allMatches(body),
      hasLength(all.length),
    );
    expect(rows, {
      for (final MapEntry(key: id, value: byHost) in all.entries)
        id: [
          for (final MapEntry(key: h, value: byBackend) in byHost.entries)
            for (final MapEntry(key: b, value: c) in byBackend.entries)
              '$h:$b:${c.status}',
        ].join(' '),
    });
  });

  test(
    'without JavaScript the page reads in full: only controls start hidden',
    () {
      expect(body, contains('<div class="rg-toolbar" id="rg-toolbar" hidden>'));
      final hidden = RegExp(r'<(\w+)[^>]*\shidden[\s>]').allMatches(body);
      for (final m in hidden) {
        expect(
          m.group(0),
          anyOf(
            contains('rg-toolbar'),
            contains('rg-copy'),
            contains('rg-reset'),
            contains('rg-empty'),
          ),
        );
      }
      // The island that shows them is on the page, once.
      expect(
        '<RegistryFilters></RegistryFilters>'.allMatches(body),
        hasLength(1),
      );
    },
  );

  test('each install snippet names a getter the generated catalog has', () {
    final catalogs = [
      'packages/flutter_edge_ai_litertlm/lib/src/catalog/generated/litert_catalog.g.dart',
      'packages/flutter_edge_ai_speech/lib/src/catalog/generated/speech_catalog.g.dart',
      'packages/flutter_edge_ai_mediapipe/lib/src/catalog/generated/mediapipe_catalog.g.dart',
    ].map((f) => File(p.join('..', '..', f)).readAsStringSync()).join('\n');
    var snippets = 0;
    for (final e in entries) {
      for (final v in (e.data['variants']! as List).cast<Map>()) {
        if (v['withhold'] != null) {
          // A withheld build offers no snippet: it runs nowhere.
          continue;
        }
        final snippet = installSnippet(
          e,
          v['slug'] as String,
          userDefine: offeredUserDefine(
            v.cast<String, Object?>(),
            all['${e.id}/${v['slug']}']!,
          ),
        );
        expect(body, contains(snippet.replaceAll('"', '&quot;')));
        snippets++;
        final ref = RegExp(r'\((\w+)\.(\w+)\.(\w+)\)').firstMatch(snippet)!;
        // `static const <model> = ...` in the namespace, `get <variant>` on
        // the model's class.
        expect(
          catalogs,
          matches(RegExp('static const ${ref.group(2)}\\s*=')),
          reason: snippet,
        );
        expect(catalogs, contains(' get ${ref.group(3)} =>'), reason: snippet);
      }
    }
    expect(snippets, greaterThan(0));
  });

  test('text from the registry is escaped', () {
    // A withhold reason or a claim may name a token like <pad>.
    for (final m in RegExp(r'<([a-z][a-z0-9]*)').allMatches(body)) {
      expect(
        const {
          'div',
          'p',
          'span',
          'a',
          'code',
          'b',
          'i',
          'input',
          'button',
          'details',
          'summary', //
          'dl',
          'dt',
          'dd',
          'ul',
          'li',
          'section',
          'h2',
          'h3',
          'article',
          'header',
        },
        contains(m.group(1)),
        reason: 'unexpected <${m.group(1)} at ${m.start}',
      );
    }
  });

  test(
    'every artifact of a build shows its own repository, commit and sha256',
    () {
      // A bundle's files and a tokenizer may come from other repositories.
      for (final e in entries) {
        for (final v in (e.data['variants']! as List).cast<Map>()) {
          final id = '${e.id}/${v['slug']}';
          final start = body.indexOf('data-variant="$id"');
          final details = body.substring(
            start,
            body.indexOf('</details>', start),
          );
          for (final f in [
            ...?(v['files'] as List?)?.cast<Map>(),
            ?(v['file'] as Map?),
            ?(v['tokenizer'] as Map?),
          ]) {
            expect(
              details,
              contains('${f['repo']}/tree/${f['revision']}'),
              reason: id,
            );
            expect(
              details,
              contains('<code class="rg-hash">${f['sha256']}</code>'),
              reason: id,
            );
          }
        }
      }
    },
  );

  test(
    'links to the old page still land: every id is unique, and each model keeps its heading anchor',
    () {
      final ids = [
        for (final m in RegExp(r'\sid="([^"]+)"').allMatches(body)) m.group(1)!,
      ];
      expect(ids.toSet(), hasLength(ids.length));
      for (final e in entries) {
        // The old page had both: an anchor by registry id and the markdown
        // heading's id (gemma-3-1b for "Gemma 3 1B").
        expect(ids, contains(e.id));
        expect(ids, contains(legacyAnchor('${e.data['display_name']}')));
      }
      expect(legacyAnchor('Gemma 3 1B'), 'gemma-3-1b');
      expect(legacyAnchor('Qwen 2.5 1.5B Instruct'), 'qwen-25-15b-instruct');
      for (final section in [
        'language-models',
        'embedding-models',
        'speech-to-text',
        'text-to-speech',
      ]) {
        expect(ids, contains(section));
      }
    },
  );

  test('the grids have one column per host of hosts.yaml', () {
    // The stylesheet reads the count; a host added to hosts.yaml adds a
    // column instead of wrapping.
    expect(
      body,
      startsWith('<div class="rg" style="--rg-hosts: ${inputs.hosts.length}">'),
    );
    final columns = RegExp(
      r'<div class="rg-mc" role="row"',
    ).allMatches(body).length;
    expect(columns, entries.length * inputs.hosts.length);
  });
}
