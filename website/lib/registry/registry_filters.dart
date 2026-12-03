import 'package:jaspr/jaspr.dart';
import 'package:universal_web/js_interop.dart';
import 'package:universal_web/web.dart' as web;

/// Search and filters for the Model Registry page
/// (website/content/docs/registry.md, written by tool/model_registry).
///
/// The page is rendered on the server with every model, build and cell, and
/// its toolbar `hidden`, so with JavaScript off it reads in full. This island
/// shows the toolbar and the copy buttons, and from then on only hides: a
/// build whose cells match no selected platform, backend and status, or
/// whose capabilities or text miss the search; a model with no build left; a
/// section with no model left, and their entries in the page's table of
/// contents. The selection lives in the URL (`?q=`, `platform`, `backend`,
/// `can`, `status`), so a filtered view can be linked.
///
/// Renders nothing; the page places it once, after the toolbar.
@client
class RegistryFilters extends StatefulComponent {
  const RegistryFilters({super.key});

  @override
  State<RegistryFilters> createState() => RegistryFiltersState();
}

/// Chip group → its URL parameter.
const _params = {
  'host': 'platform',
  'backend': 'backend',
  'cap': 'can',
  'status': 'status',
};

class RegistryFiltersState extends State<RegistryFilters> {
  web.IntersectionObserver? _observer;

  @override
  void initState() {
    super.initState();
    // The server prerenders this component too, and has no DOM.
    if (kIsWeb) _attach();
  }

  late web.Element _root;
  late web.HTMLElement _bar;
  late web.HTMLInputElement _query;
  late web.HTMLElement _count;
  late web.HTMLElement _reset;
  late web.HTMLElement _empty;
  late web.HTMLElement _filtersToggle;
  late List<web.HTMLElement> _chips;
  late List<web.HTMLElement> _models;
  late List<web.HTMLElement> _sections;

  static List<web.HTMLElement> _all(web.Element parent, String selector) {
    final found = parent.querySelectorAll(selector);
    return [
      for (var i = 0; i < found.length; i++) found.item(i)! as web.HTMLElement,
    ];
  }

  void _attach() {
    final root = web.document.querySelector('.rg');
    final bar = web.document.getElementById('rg-toolbar');
    if (root == null || bar == null) return;
    _root = root;
    _bar = bar as web.HTMLElement;
    _query = web.document.getElementById('rg-q')! as web.HTMLInputElement;
    _count = web.document.getElementById('rg-count')! as web.HTMLElement;
    _reset = web.document.getElementById('rg-reset')! as web.HTMLElement;
    _empty = web.document.getElementById('rg-empty')! as web.HTMLElement;
    _filtersToggle = web.document.getElementById('rg-ftoggle')! as web.HTMLElement;
    _chips = _all(_root, '.rg-chip');
    _models = _all(_root, '.rg-model');
    _sections = _all(_root, '.rg-kind');

    _hide(_bar, false);
    for (final copy in _all(_root, '.rg-copy')) {
      _hide(copy, false);
      copy.addEventListener(
        'click',
        ((web.Event event) => _copy(event, copy)).toJS,
      );
    }

    // The selection a link carries.
    final params = web.URLSearchParams(web.window.location.search.toJS);
    _query.value = params.get('q') ?? '';
    for (final chip in _chips) {
      final values = (params.get(_params[chip.dataset['group']]!) ?? '').split(
        ',',
      );
      chip.setAttribute(
        'aria-pressed',
        '${values.contains(chip.dataset['value'])}',
      );
    }

    for (final chip in _chips) {
      chip.addEventListener(
        'click',
        ((web.Event _) {
          final pressed = chip.getAttribute('aria-pressed') == 'true';
          chip.setAttribute('aria-pressed', '${!pressed}');
          _apply();
        }).toJS,
      );
    }
    _query.addEventListener('input', ((web.Event _) => _apply()).toJS);
    _reset.addEventListener('click', ((web.Event _) => _clear()).toJS);
    for (final button in _all(_root, '[data-reset]')) {
      button.addEventListener('click', ((web.Event _) => _clear()).toJS);
    }
    _filtersToggle.addEventListener(
      'click',
      ((web.Event _) {
        final open = _bar.classList.toggle('rg-open');
        _filtersToggle.setAttribute('aria-expanded', '$open');
      }).toJS,
    );
    web.document.addEventListener(
      'keydown',
      ((web.KeyboardEvent event) {
        final active = web.document.activeElement;
        final typing = active != null && const {'INPUT', 'TEXTAREA', 'SELECT'}.contains(active.tagName);
        if (event.key == '/' && !typing) {
          event.preventDefault();
          _query.focus();
        }
      }).toJS,
    );

    // Once the toolbar sticks under the header, only the search row stays;
    // the chips fold behind "Filters".
    final sentinel = web.document.createElement('div')..className = 'rg-sentinel';
    _bar.before(sentinel);
    _observer = web.IntersectionObserver(
      (
            JSArray<web.IntersectionObserverEntry> entries,
            web.IntersectionObserver _,
          ) {
            final entry = entries.toDart.last;
            final stuck = !entry.isIntersecting && entry.boundingClientRect.top < 100;
            _bar.classList.toggle('rg-stuck', stuck);
            if (!stuck) {
              _bar.classList.remove('rg-open');
              _filtersToggle.setAttribute('aria-expanded', 'false');
            }
          }
          .toJS,
      web.IntersectionObserverInit(rootMargin: '-65px 0px 0px 0px'),
    );
    _observer!.observe(sentinel);

    _apply(writeUrl: false);
  }

  /// Sets the `hidden` attribute; package:web types the property `JSAny?`
  /// (it also takes "until-found").
  static void _hide(web.Element element, bool hidden) => element.toggleAttribute('hidden', hidden);

  List<String> _selected(String group) => [
    for (final chip in _chips)
      if (chip.dataset['group'] == group && chip.getAttribute('aria-pressed') == 'true') chip.dataset['value'],
  ];

  void _apply({bool writeUrl = true}) {
    final text = _query.value.trim().toLowerCase();
    final hosts = _selected('host');
    final backends = _selected('backend');
    final caps = _selected('cap');
    final statuses = _selected('status');
    final byCell = hosts.isNotEmpty || backends.isNotEmpty || statuses.isNotEmpty;

    var shownModels = 0;
    var shownBuilds = 0;
    for (final model in _models) {
      final modelText = text.isEmpty || model.dataset['search'].contains(text);
      final builds = _all(model, '.rg-v');
      var visible = 0;
      for (final build in builds) {
        final buildCaps = build.dataset['caps'].split(' ');
        var match = caps.every(buildCaps.contains);
        if (match && !modelText) match = build.dataset['search'].contains(text);
        if (match && byCell) {
          match = build.dataset['cells'].split(' ').any((token) {
            final [host, backend, status] = token.split(':');
            return (hosts.isEmpty || hosts.contains(host)) &&
                (backends.isEmpty || backends.contains(backend)) &&
                (statuses.isEmpty || statuses.contains(status));
          });
        }
        _hide(build, !match);
        if (match) visible++;
      }
      final show = visible > 0;
      _hide(model, !show);
      model.querySelector('.rg-shown')!.textContent = show && visible < builds.length ? '· $visible shown' : '';
      for (final column in _all(model, '[data-host]')) {
        final host = column.dataset['host'];
        column.classList.toggle(
          'rg-dim-col',
          hosts.isNotEmpty && !hosts.contains(host),
        );
        column.classList.toggle('rg-sel-col', hosts.contains(host));
      }
      if (show) {
        shownModels++;
        shownBuilds += visible;
      }
    }
    for (final section in _sections) {
      final n = _all(section, '.rg-model:not([hidden])').length;
      _hide(section, n == 0);
      section.querySelector('.rg-kcount')!.textContent = '$n model${n == 1 ? '' : 's'}';
    }
    // The page's table of contents follows: a link to a hidden model or
    // section is hidden too.
    for (final link in _all(web.document.documentElement!, 'aside.toc a[href*="#"]')) {
      final href = link.getAttribute('href')!;
      final target = web.document.getElementById(
        Uri.decodeComponent(href.substring(href.indexOf('#') + 1)),
      );
      final item = link.closest('li') as web.HTMLElement?;
      if (target == null || item == null) continue;
      _hide(item, target.closest('.rg-kind[hidden], .rg-model[hidden]') != null);
    }

    final selected = hosts.length + backends.length + caps.length + statuses.length;
    final active = text.isNotEmpty || selected > 0;
    _count.textContent = active ? '$shownModels models · $shownBuilds builds' : '${_models.length} models';
    _hide(_reset, !active);
    _hide(_empty, shownModels > 0);
    _filtersToggle.textContent = selected > 0 ? 'Filters · $selected' : 'Filters';

    if (writeUrl) {
      final params = web.URLSearchParams();
      if (text.isNotEmpty) params.set('q', _query.value.trim());
      for (final MapEntry(key: group, value: name) in _params.entries) {
        final values = _selected(group);
        if (values.isNotEmpty) params.set(name, values.join(','));
      }
      final query = params.toString();
      final location = web.window.location;
      web.window.history.replaceState(
        null,
        '',
        '${location.pathname}${query.isEmpty ? '' : '?$query'}${location.hash}',
      );
    }
  }

  void _clear() {
    _query.value = '';
    for (final chip in _chips) {
      chip.setAttribute('aria-pressed', 'false');
    }
    _apply();
  }

  Future<void> _copy(web.Event event, web.HTMLElement button) async {
    event.preventDefault();
    try {
      await web.window.navigator.clipboard.writeText(button.dataset['copy']).toDart;
      button.textContent = 'Copied';
    } catch (_) {
      // No clipboard (an insecure origin, or the permission refused): the
      // snippet stays on screen to select by hand.
      button.textContent = 'Select and copy';
    }
    Future<void>.delayed(
      const Duration(milliseconds: 1500),
      () => button.textContent = 'Copy',
    );
  }

  @override
  void dispose() {
    _observer?.disconnect();
    super.dispose();
  }

  @override
  Component build(BuildContext context) => const Component.empty();
}
