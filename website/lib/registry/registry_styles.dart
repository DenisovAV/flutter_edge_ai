import 'package:jaspr/dom.dart';

/// The Model Registry page's styles (website/content/docs/registry.md, written
/// by tool/model_registry). Every rule is under `.rg`, the page's one root
/// element, so nothing here reaches another page.
///
/// Colours come from the docs theme's variables (`--background`, `--primary`,
/// `--content-*`), so the page follows the site's palette. A status pill draws
/// its glyph here, beside its colour, so the page reads without colour too;
/// the glyphs match the Status filter's in tool/model_registry/lib/site.dart.
///
/// Top-level on purpose, as in theme/docs_fixes.dart: jaspr_builder puts a
/// library's top-level `@css` rules on every page.
@css
List<StyleRule> get registryStyles => [
  css('.rg').styles(
    raw: {
      '--rg-surface': 'rgba(255, 255, 255, 0.04)',
      '--rg-surface-2': 'rgba(255, 255, 255, 0.07)',
      '--rg-line': 'rgba(255, 255, 255, 0.10)',
      '--rg-line-2': 'rgba(255, 255, 255, 0.18)',
      '--rg-head': 'var(--content-headings, #fff)',
      '--rg-dim': 'rgba(255, 255, 255, 0.50)',
      '--rg-accent': 'var(--primary, #93c5fd)',
      '--rg-verified': '#34d399',
      '--rg-stale': '#fbbf24',
      '--rg-documented': '#60a5fa',
      '--rg-untested': '#94a3b8',
      '--rg-refused': '#64748b',
      '--rg-withheld': '#a78bfa',
      '--rg-broken': '#f87171',
      'font-size': '0.95rem',
    },
  ),
  css('.rg code').styles(
    raw: {
      'font-family': 'var(--content-code-font, monospace)',
      'font-size': '0.86em',
    },
  ),
  css('.rg a').styles(
    raw: {
      'color': 'var(--rg-accent)',
      'text-decoration': 'none',
    },
  ),
  css('.rg a:hover').styles(
    raw: {
      'text-decoration': 'underline',
    },
  ),
  css('.rg .rg-p i').styles(
    raw: {
      'position': 'absolute',
      'width': '1px',
      'height': '1px',
      'overflow': 'hidden',
      'clip': 'rect(0 0 0 0)',
      'white-space': 'nowrap',
    },
  ),
  css('.rg .rg-lead').styles(
    raw: {
      'margin': '0 0 1.25rem',
    },
  ),
  // Stats line
  css('.rg .rg-stats').styles(
    raw: {
      'display': 'flex',
      'flex-wrap': 'wrap',
      'gap': '0.3rem 1.1rem',
      'align-items': 'baseline',
      'margin': '0 0 0.9rem',
      'font-size': '0.85rem',
      'color': 'var(--rg-dim)',
    },
  ),
  css('.rg .rg-stats b').styles(
    raw: {
      'color': 'var(--rg-head)',
      'font-size': '1rem',
    },
  ),
  css('.rg .rg-stats .rg-pin').styles(
    raw: {
      'font-size': '0.78rem',
    },
  ),
  css('.rg .rg-stats code').styles(
    raw: {
      'color': 'rgba(255, 255, 255, 0.75)',
    },
  ),
  // Legend
  css('.rg .rg-legend').styles(
    raw: {
      'margin': '0 0 1.25rem',
    },
  ),
  css('.rg .rg-legend > summary').styles(
    raw: {
      'cursor': 'pointer',
      'list-style': 'none',
      'display': 'flex',
      'flex-wrap': 'wrap',
      'gap': '0.4rem 0.8rem',
      'align-items': 'center',
    },
  ),
  css('.rg .rg-legend > summary::-webkit-details-marker').styles(
    raw: {
      'display': 'none',
    },
  ),
  css('.rg .rg-lp').styles(
    raw: {
      'display': 'flex',
      'flex-wrap': 'wrap',
      'gap': '0.3rem',
    },
  ),
  css('.rg .rg-lq').styles(
    raw: {
      'font-size': '0.78rem',
      'color': 'var(--rg-accent)',
    },
  ),
  css('.rg .rg-lq::after').styles(
    raw: {
      'content': '" ▾"',
    },
  ),
  css('.rg .rg-legend[open] .rg-lq::after').styles(
    raw: {
      'content': '" ▴"',
    },
  ),
  css('.rg .rg-legend dl').styles(
    raw: {
      'display': 'grid',
      'grid-template-columns': 'repeat(auto-fill, minmax(19rem, 1fr))',
      'gap': '0.45rem 1.4rem',
      'margin': '0.8rem 0 0.4rem',
      'padding': '0.8rem 0.9rem',
      'border': '1px solid var(--rg-line)',
      'border-radius': '10px',
      'background': 'var(--rg-surface)',
    },
  ),
  css('.rg .rg-legend dl > div').styles(
    raw: {
      'display': 'flex',
      'gap': '0.6rem',
      'align-items': 'baseline',
    },
  ),
  css('.rg .rg-legend dt').styles(
    raw: {
      'flex': '0 0 6.8rem',
      'margin': '0',
    },
  ),
  css('.rg .rg-legend dd').styles(
    raw: {
      'margin': '0',
      'font-size': '0.82rem',
      'line-height': '1.35',
    },
  ),
  css('.rg .rg-legend p').styles(
    raw: {
      'margin': '0.3rem 0 0',
      'font-size': '0.78rem',
      'color': 'var(--rg-dim)',
    },
  ),
  // Pills
  css('.rg .rg-p').styles(
    raw: {
      '--c': 'var(--rg-untested)',
      'display': 'inline-flex',
      'align-items': 'center',
      'gap': '0.28rem',
      'white-space': 'nowrap',
      'font-size': '0.72rem',
      'font-weight': '600',
      'letter-spacing': '0.02em',
      'line-height': '1',
      'padding': '0.24rem 0.45rem',
      'border-radius': '999px',
      'color': 'var(--c)',
      'background': 'color-mix(in srgb, var(--c) 14%, transparent)',
      'border': '1px solid color-mix(in srgb, var(--c) 38%, transparent)',
    },
  ),
  css('.rg .rg-p').styles(
    raw: {
      'position': 'relative',
    },
  ),
  css('.rg .rg-p::before').styles(
    raw: {
      'font-size': '0.8rem',
    },
  ),
  css('.rg .rg-verified').styles(
    raw: {
      '--c': 'var(--rg-verified)',
    },
  ),
  css('.rg .rg-stale').styles(
    raw: {
      '--c': 'var(--rg-stale)',
    },
  ),
  css('.rg .rg-documented').styles(
    raw: {
      '--c': 'var(--rg-documented)',
    },
  ),
  css('.rg .rg-untested').styles(
    raw: {
      '--c': 'var(--rg-untested)',
      'background': 'transparent',
      'border-style': 'dashed',
    },
  ),
  css('.rg .rg-refused').styles(
    raw: {
      '--c': 'var(--rg-refused)',
      'background': 'transparent',
      'text-decoration': 'line-through',
      'text-decoration-color': 'color-mix(in srgb, var(--c) 60%, transparent)',
    },
  ),
  css('.rg .rg-withheld').styles(
    raw: {
      '--c': 'var(--rg-withheld)',
    },
  ),
  css('.rg .rg-broken').styles(
    raw: {
      '--c': 'var(--rg-broken)',
    },
  ),
  css('.rg .rg-none').styles(
    raw: {
      'color': 'rgba(255, 255, 255, 0.10)',
      'font-size': '0.8rem',
    },
  ),
  // Toolbar
  css('.rg .rg-toolbar').styles(
    raw: {
      'position': 'sticky',
      'top': '4rem',
      'z-index': '5',
      'margin': '0 -0.5rem 0.8rem',
      'padding': '0.75rem 0.5rem',
      'background': 'color-mix(in srgb, var(--background, #0b2351) 92%, transparent)',
      'backdrop-filter': 'blur(8px)',
      'border-bottom': '1px solid var(--rg-line)',
    },
  ),
  css('.rg .rg-search').styles(
    raw: {
      'position': 'relative',
      'display': 'flex',
      'align-items': 'center',
      'gap': '0.5rem',
    },
  ),
  css('.rg .rg-search > input').styles(
    raw: {
      'flex': '1',
      'min-width': '0',
      'background-image':
          'url("data:image/svg+xml,%3Csvg xmlns=\'http://www.w3.org/2000/svg\' viewBox=\'0 0 24 24\' fill=\'none\' stroke=\'%2394a3b8\' stroke-width=\'2\'%3E%3Ccircle cx=\'11\' cy=\'11\' r=\'7\'/%3E%3Cpath d=\'m20 20-3.5-3.5\'/%3E%3C/svg%3E")',
      'background-repeat': 'no-repeat',
      'background-position': '0.8rem center',
      'background-size': '1.05rem',
    },
  ),
  css('.rg .rg-search input').styles(
    raw: {
      'width': '100%',
      'font': 'inherit',
      'color': 'var(--rg-head)',
      'background-color': 'var(--rg-surface-2)',
      'border': '1px solid var(--rg-line-2)',
      'border-radius': '10px',
      'padding': '0.65rem 6rem 0.65rem 2.4rem',
      'outline': 'none',
    },
  ),
  css('.rg .rg-search input:focus').styles(
    raw: {
      'border-color': 'var(--rg-accent)',
      'box-shadow': '0 0 0 3px color-mix(in srgb, var(--rg-accent) 25%, transparent)',
    },
  ),
  css('.rg .rg-search input::placeholder').styles(
    raw: {
      'color': 'var(--rg-dim)',
    },
  ),
  css('.rg .rg-count').styles(
    raw: {
      'position': 'absolute',
      'right': '0.85rem',
      'pointer-events': 'none',
      'color': 'var(--rg-dim)',
      'font-size': '0.8rem',
    },
  ),
  css('.rg .rg-filters').styles(
    raw: {
      'display': 'flex',
      'flex-direction': 'column',
      'gap': '0.4rem',
      'margin-top': '0.65rem',
    },
  ),
  css('.rg .rg-fg').styles(
    raw: {
      'display': 'flex',
      'flex-wrap': 'wrap',
      'align-items': 'center',
      'gap': '0.3rem',
    },
  ),
  css('.rg .rg-fl').styles(
    raw: {
      'flex': '0 0 4.6rem',
      'color': 'var(--rg-dim)',
      'font-size': '0.72rem',
      'text-transform': 'uppercase',
      'letter-spacing': '0.06em',
    },
  ),
  css('.rg .rg-chip').styles(
    raw: {
      'font': 'inherit',
      'font-size': '0.78rem',
      'color': 'rgba(255, 255, 255, 0.78)',
      'cursor': 'pointer',
      'background': 'transparent',
      'border': '1px solid var(--rg-line-2)',
      'border-radius': '999px',
      'padding': '0.22rem 0.65rem',
    },
  ),
  css('.rg .rg-chip:hover').styles(
    raw: {
      'border-color': 'var(--rg-accent)',
      'color': 'var(--rg-head)',
    },
  ),
  css('.rg .rg-chip[aria-pressed="true"]').styles(
    raw: {
      'background': 'var(--rg-accent)',
      'border-color': 'var(--rg-accent)',
      'color': '#0b2351',
      'font-weight': '600',
    },
  ),
  css('.rg .rg-reset, .rg .rg-linkbtn').styles(
    raw: {
      'font': 'inherit',
      'font-size': '0.78rem',
      'color': 'var(--rg-accent)',
      'background': 'none',
      'border': '0',
      'cursor': 'pointer',
      'padding': '0',
      'margin-top': '0.5rem',
    },
  ),
  css('.rg .rg-empty').styles(
    raw: {
      'text-align': 'center',
      'color': 'var(--rg-dim)',
      'padding': '2rem 0',
    },
  ),
  // Sections and model cards
  css('.rg h2').styles(
    raw: {
      'margin': '2rem 0 0.9rem',
    },
  ),
  css('.rg .rg-kcount').styles(
    raw: {
      'margin': '-0.6rem 0 0.9rem',
      'font-size': '0.8rem',
      'color': 'var(--rg-dim)',
    },
  ),
  css('.rg .rg-model').styles(
    raw: {
      'border': '1px solid var(--rg-line)',
      'border-radius': '14px',
      'background': 'var(--rg-surface)',
      'padding': '1rem 1.1rem 0.6rem',
      'margin': '0 0 1rem',
    },
  ),
  css('.rg .rg-mh').styles(
    raw: {
      'display': 'flex',
      'flex-wrap': 'wrap',
      'justify-content': 'space-between',
      'gap': '0.5rem 1rem',
      'align-items': 'flex-start',
    },
  ),
  css('.rg .rg-mh h3').styles(
    raw: {
      'margin': '0',
      'font-size': '1.15rem',
      'color': 'var(--rg-head)',
    },
  ),
  css('.rg .rg-meta').styles(
    raw: {
      'display': 'flex',
      'flex-wrap': 'wrap',
      'gap': '0.15rem 0.8rem',
      'margin-top': '0.25rem',
      'font-size': '0.8rem',
      'color': 'var(--rg-dim)',
    },
  ),
  css('.rg .rg-meta code').styles(
    raw: {
      'color': 'rgba(255, 255, 255, 0.75)',
    },
  ),
  css('.rg .rg-caps').styles(
    raw: {
      'display': 'flex',
      'flex-wrap': 'wrap',
      'gap': '0.3rem',
    },
  ),
  css('.rg .rg-cap').styles(
    raw: {
      'font-size': '0.72rem',
      'color': 'rgba(255, 255, 255, 0.8)',
      'border-radius': '6px',
      'padding': '0.18rem 0.45rem',
      'background': 'var(--rg-surface-2)',
    },
  ),
  // Overview matrix: one column per platform on wide screens, one row per platform on phones.
  css('.rg .rg-matrix').styles(
    raw: {
      'display': 'grid',
      'grid-template-columns': 'repeat(var(--rg-hosts), minmax(0, 1fr))',
      'gap': '1px',
      'margin': '0.9rem 0 0.6rem',
      'background': 'var(--rg-line)',
      'border': '1px solid var(--rg-line)',
      'border-radius': '10px',
      'overflow': 'hidden',
    },
  ),
  css('.rg .rg-mc').styles(
    raw: {
      'background': 'var(--background, #0b2351)',
      'padding': '0.45rem 0.4rem 0.55rem',
      'display': 'flex',
      'flex-direction': 'column',
      'align-items': 'center',
      'gap': '0.35rem',
    },
  ),
  css('.rg .rg-mc.rg-dim-col .rg-mhost').styles(
    raw: {
      'opacity': '0.55',
    },
  ),
  css('.rg .rg-mc.rg-dim-col .rg-p, .rg .rg-sc.rg-dim-col .rg-p').styles(
    raw: {
      'opacity': '0.6',
      'filter': 'saturate(0.55)',
    },
  ),
  css('.rg .rg-mc.rg-sel-col').styles(
    raw: {
      'background': 'color-mix(in srgb, var(--rg-accent) 12%, var(--background, #0b2351))',
    },
  ),
  css('.rg .rg-mc.rg-sel-col .rg-mhost, .rg .rg-strip-h > span.rg-sel-col').styles(
    raw: {
      'color': 'var(--rg-accent)',
      'font-weight': '600',
    },
  ),
  css('.rg .rg-mhost').styles(
    raw: {
      'font-size': '0.72rem',
      'color': 'var(--rg-dim)',
      'white-space': 'nowrap',
    },
  ),
  css('.rg .rg-mp').styles(
    raw: {
      'display': 'flex',
      'flex-direction': 'column',
      'align-items': 'center',
      'gap': '0.25rem',
    },
  ),
  // Builds
  css('.rg .rg-bh').styles(
    raw: {
      'display': 'grid',
      'grid-template-columns': 'minmax(12rem, 15rem) 1fr',
      'gap': '0.8rem',
      'align-items': 'end',
      'font-size': '0.72rem',
      'text-transform': 'uppercase',
      'letter-spacing': '0.06em',
      'color': 'var(--rg-dim)',
      'padding': '0.3rem 0 0.2rem',
    },
  ),
  css('.rg .rg-v').styles(
    raw: {
      'border-top': '1px solid var(--rg-line)',
    },
  ),
  css('.rg .rg-strip-h > span').styles(
    raw: {
      'text-align': 'center',
      'text-transform': 'none',
      'letter-spacing': '0',
      'font-size': '0.68rem',
      'line-height': '1.15',
    },
  ),
  css('.rg .rg-strip-h > span.rg-dim-col').styles(
    raw: {
      'opacity': '0.55',
    },
  ),
  css('.rg .rg-bh').styles(
    raw: {
      'padding-left': '0.2rem',
      'padding-right': '0.2rem',
    },
  ),
  css('.rg .rg-v > summary').styles(
    raw: {
      'list-style': 'none',
      'cursor': 'pointer',
      'display': 'grid',
      'grid-template-columns': 'minmax(12rem, 15rem) 1fr',
      'gap': '0.4rem 0.8rem',
      'align-items': 'center',
      'padding': '0.5rem 0.2rem',
    },
  ),
  css('.rg .rg-v > summary::-webkit-details-marker').styles(
    raw: {
      'display': 'none',
    },
  ),
  css('.rg .rg-v > summary:hover').styles(
    raw: {
      'background': 'var(--rg-surface)',
    },
  ),
  css('.rg .rg-vs').styles(
    raw: {
      'display': 'flex',
      'flex-wrap': 'wrap',
      'align-items': 'center',
      'gap': '0.25rem 0.45rem',
    },
  ),
  css('.rg .rg-vs::before').styles(
    raw: {
      'content': '"▸"',
      'color': 'var(--rg-dim)',
      'font-size': '0.75rem',
      'transition': 'transform 0.15s',
    },
  ),
  css('.rg .rg-v[open] .rg-vs::before').styles(
    raw: {
      'transform': 'rotate(90deg)',
    },
  ),
  css('.rg .rg-slug').styles(
    raw: {
      'font-family': 'var(--content-code-font, monospace)',
      'font-size': '0.85rem',
      'color': 'var(--rg-head)',
    },
  ),
  css('.rg .rg-size').styles(
    raw: {
      'font-size': '0.75rem',
      'color': 'var(--rg-dim)',
    },
  ),
  css('.rg .rg-tag').styles(
    raw: {
      'font-size': '0.68rem',
      'color': 'rgba(255, 255, 255, 0.7)',
      'border': '1px solid var(--rg-line-2)',
      'border-radius': '5px',
      'padding': '0.08rem 0.35rem',
    },
  ),
  css('.rg .rg-tag-w').styles(
    raw: {
      'color': 'var(--rg-withheld)',
      'border-color': 'color-mix(in srgb, var(--rg-withheld) 45%, transparent)',
    },
  ),
  css('.rg .rg-v-w .rg-slug').styles(
    raw: {
      'color': 'var(--rg-dim)',
      'text-decoration': 'line-through',
    },
  ),
  css('.rg .rg-strip').styles(
    raw: {
      'display': 'grid',
      'grid-template-columns': 'repeat(var(--rg-hosts), minmax(0, 1fr))',
      'gap': '0.25rem',
    },
  ),
  css('.rg .rg-sc').styles(
    raw: {
      'display': 'flex',
      'flex-wrap': 'wrap',
      'justify-content': 'center',
      'gap': '0.2rem',
    },
  ),
  css('.rg .rg-sc .rg-p').styles(
    raw: {
      'font-size': '0.64rem',
      'padding': '0.18rem 0.32rem',
    },
  ),
  css('.rg .rg-sh').styles(
    raw: {
      'display': 'none',
    },
  ),
  css('.rg .rg-vb').styles(
    raw: {
      'padding': '0.2rem 0.2rem 0.9rem 1.1rem',
    },
  ),
  css('.rg .rg-snip').styles(
    raw: {
      'min-width': '0',
      'display': 'flex',
      'align-items': 'center',
      'gap': '0.5rem',
      'background': 'var(--content-pre-bg, #071a3d)',
      'border': '1px solid var(--rg-line)',
      'border-radius': '8px',
      'padding': '0.55rem 0.7rem',
      'margin': '0.2rem 0 0.7rem',
      'overflow-x': 'auto',
    },
  ),
  css('.rg .rg-snip code').styles(
    raw: {
      'flex': '1',
      'min-width': '0',
      'white-space': 'nowrap',
      'overflow-x': 'auto',
      'color': 'rgba(255, 255, 255, 0.85)',
      'font-weight': '400',
      'font-size': '0.78rem',
      'background': 'none',
      'padding': '0',
    },
  ),
  css(
    '.rg .rg-snip code::before, .rg .rg-snip code::after, .rg .rg-facts code::before, .rg .rg-facts code::after, .rg .rg-meta code::before, .rg .rg-meta code::after',
  ).styles(
    raw: {
      'content': 'none',
    },
  ),
  css('.rg .rg-facts code, .rg .rg-meta code, .rg .rg-stats code').styles(
    raw: {
      'font-weight': '400',
    },
  ),
  css('.rg .rg-copy').styles(
    raw: {
      'flex': 'none',
      'font': 'inherit',
      'font-size': '0.72rem',
      'color': 'var(--rg-head)',
      'background': 'var(--rg-surface-2)',
      'border': '1px solid var(--rg-line-2)',
      'border-radius': '6px',
      'padding': '0.25rem 0.6rem',
      'cursor': 'pointer',
    },
  ),
  css('.rg .rg-copy:hover').styles(
    raw: {
      'border-color': 'var(--rg-accent)',
    },
  ),
  css('.rg .rg-facts').styles(
    raw: {
      'display': 'grid',
      'grid-template-columns': 'auto 1fr',
      'gap': '0.25rem 0.9rem',
      'margin': '0',
      'font-size': '0.82rem',
    },
  ),
  css('.rg .rg-facts > div').styles(
    raw: {
      'display': 'contents',
    },
  ),
  css('.rg .rg-facts dt').styles(
    raw: {
      'color': 'var(--rg-dim)',
      'margin': '0',
    },
  ),
  css('.rg .rg-facts dd').styles(
    raw: {
      'margin': '0',
      'min-width': '0',
      'overflow-wrap': 'anywhere',
    },
  ),
  // A model's anchors land below the fixed header and the stuck search row.
  css('.rg h3[id], .rg .rg-alias').styles(
    raw: {
      'scroll-margin-top': '9rem',
    },
  ),
  css('.rg .rg-alias').styles(
    raw: {
      'display': 'block',
    },
  ),
  css('.rg .rg-prov').styles(
    raw: {
      'display': 'block',
      'font-size': '0.76rem',
      'color': 'var(--rg-dim)',
    },
  ),
  css('.rg .rg-hash').styles(
    raw: {
      'font-size': '0.76rem',
      'color': 'rgba(255, 255, 255, 0.7)',
    },
  ),
  css('.rg .rg-dim').styles(
    raw: {
      'color': 'var(--rg-dim)',
    },
  ),
  css('.rg .rg-notes').styles(
    raw: {
      'list-style': 'none',
      'padding': '0',
      'margin': '0.8rem 0 0',
      'display': 'flex',
      'flex-direction': 'column',
      'gap': '0.45rem',
      'font-size': '0.82rem',
    },
  ),
  css('.rg .rg-notes li').styles(
    raw: {
      'display': 'grid',
      'grid-template-columns': '7rem 1fr',
      'gap': '0.1rem 0.7rem',
      'align-items': 'baseline',
      'margin': '0',
    },
  ),
  css('.rg .rg-where').styles(
    raw: {
      'color': 'var(--rg-head)',
      'font-size': '0.78rem',
    },
  ),
  css('.rg .rg-nt').styles(
    raw: {
      'grid-column': '2',
      'color': 'rgba(255, 255, 255, 0.7)',
    },
  ),
  css('.rg .rg-ftoggle').styles(
    raw: {
      'display': 'none',
      'font': 'inherit',
      'font-size': '0.8rem',
      'color': 'var(--rg-head)',
      'background': 'var(--rg-surface-2)',
      'border': '1px solid var(--rg-line-2)',
      'border-radius': '10px',
      'padding': '0.62rem 0.9rem',
      'cursor': 'pointer',
      'white-space': 'nowrap',
    },
  ),
  css('.rg .rg-toolbar.rg-stuck:not(.rg-open) .rg-filters').styles(
    raw: {
      'display': 'none',
    },
  ),
  css('.rg .rg-toolbar.rg-stuck .rg-ftoggle').styles(
    raw: {
      'display': 'inline-block',
    },
  ),
  css('.rg .rg-toolbar.rg-stuck .rg-count').styles(
    raw: {
      'right': '7rem',
    },
  ),
  css('.rg .rg-sentinel').styles(
    raw: {
      'height': '1px',
    },
  ),
  css('.rg [hidden]').styles(
    raw: {
      'display': 'none !important',
    },
  ),
  css.media(MediaQuery.screen(maxWidth: 1100.px), [
    css('.rg .rg-v > summary, .rg .rg-bh').styles(
      raw: {
        'grid-template-columns': '1fr',
      },
    ),
    css('.rg .rg-strip-h').styles(
      raw: {
        'display': 'none',
      },
    ),
    css('.rg .rg-strip:not(.rg-strip-h)').styles(
      raw: {
        'grid-template-columns': 'repeat(auto-fill, minmax(10rem, 1fr))',
        'padding-left': '1rem',
      },
    ),
    css('.rg .rg-sc').styles(
      raw: {
        'justify-content': 'flex-start',
        'align-items': 'center',
      },
    ),
    css('.rg .rg-sc-empty').styles(
      raw: {
        'display': 'none',
      },
    ),
    css('.rg .rg-sh').styles(
      raw: {
        'display': 'inline',
        'font-size': '0.68rem',
        'color': 'var(--rg-dim)',
        'min-width': '4.8rem',
      },
    ),
  ]),
  css.media(MediaQuery.screen(maxWidth: 640.px), [
    css('.rg .rg-model').styles(
      raw: {
        'padding': '0.85rem 0.8rem 0.5rem',
        'border-radius': '12px',
      },
    ),
    css('.rg .rg-matrix').styles(
      raw: {
        'grid-template-columns': '1fr',
      },
    ),
    css('.rg .rg-mc').styles(
      raw: {
        'flex-direction': 'row',
        'justify-content': 'space-between',
        'padding': '0.4rem 0.6rem',
      },
    ),
    css('.rg .rg-mp').styles(
      raw: {
        'flex-direction': 'row',
        'flex-wrap': 'wrap',
        'justify-content': 'flex-end',
      },
    ),
    css('.rg .rg-strip:not(.rg-strip-h)').styles(
      raw: {
        'grid-template-columns': '1fr',
        'padding-left': '0.9rem',
      },
    ),
    css('.rg .rg-sc').styles(
      raw: {
        'justify-content': 'flex-start',
        'align-items': 'center',
      },
    ),
    css('.rg .rg-sc-empty').styles(
      raw: {
        'display': 'none',
      },
    ),
    css('.rg .rg-sh').styles(
      raw: {
        'display': 'inline',
        'font-size': '0.68rem',
        'color': 'var(--rg-dim)',
        'min-width': '4.8rem',
      },
    ),
    css('.rg .rg-fl').styles(
      raw: {
        'flex-basis': '100%',
        'margin-top': '0.2rem',
      },
    ),
    css('.rg .rg-ftoggle').styles(
      raw: {
        'display': 'inline-block',
      },
    ),
    css('.rg .rg-filters').styles(
      raw: {
        'display': 'none',
      },
    ),
    css('.rg .rg-toolbar.rg-open .rg-filters').styles(
      raw: {
        'display': 'flex',
        'max-height': '55vh',
        'overflow-y': 'auto',
      },
    ),
    css('.rg .rg-search input').styles(
      raw: {
        'padding-right': '0.8rem',
      },
    ),
    css('.rg .rg-count').styles(
      raw: {
        'display': 'none',
      },
    ),
    css('.rg .rg-search').styles(
      raw: {
        'flex-wrap': 'nowrap',
      },
    ),
    css('.rg .rg-notes li').styles(
      raw: {
        'grid-template-columns': '1fr',
      },
    ),
    css('.rg .rg-nt').styles(
      raw: {
        'grid-column': '1',
      },
    ),
    css('.rg .rg-legend dt').styles(
      raw: {
        'flex-basis': '6.4rem',
      },
    ),
  ]),
  css('.rg .rg-notes li > .rg-p, .rg .rg-legend dt > .rg-p').styles(
    raw: {
      'justify-self': 'start',
      'width': 'max-content',
    },
  ),
  css('.rg .rg-sc-all').styles(
    raw: {
      'grid-column': '1 / -1',
      'justify-content': 'flex-start',
      'align-items': 'center',
      'gap': '0.5rem',
      'font-size': '0.75rem',
    },
  ),
  css('.rg .rg-sc-all .rg-p').styles(
    raw: {
      'font-size': '0.68rem',
    },
  ),
  css('.rg .rg-verified::before').styles(
    raw: {
      'content': '"✓" / ""',
    },
  ),
  css('.rg .rg-stale::before').styles(
    raw: {
      'content': '"◷" / ""',
    },
  ),
  css('.rg .rg-documented::before').styles(
    raw: {
      'content': '"✎" / ""',
    },
  ),
  css('.rg .rg-untested::before').styles(
    raw: {
      'content': '"○" / ""',
    },
  ),
  css('.rg .rg-withheld::before').styles(
    raw: {
      'content': '"‖" / ""',
    },
  ),
  css('.rg .rg-broken::before').styles(
    raw: {
      'content': '"✕" / ""',
    },
  ),
  css('.rg .rg-refused::before').styles(
    raw: {
      'content': '"–" / ""',
    },
  ),
  css('.rg .rg-stats, .rg .rg-meta, .rg .rg-caps, .rg .rg-lead').styles(
    raw: {
      'margin-top': '0',
    },
  ),
  css('.rg .rg-meta, .rg .rg-caps').styles(
    raw: {
      'margin-bottom': '0',
    },
  ),
  css('.rg .rg-mh h3').styles(
    raw: {
      'margin': '0',
    },
  ),
  css('.rg a').styles(
    raw: {
      'text-decoration': 'none',
    },
  ),
  css('.rg code::before, .rg code::after').styles(
    raw: {
      'content': 'none',
    },
  ),
  css('.rg .rg-notes li::before, .rg .rg-notes li::marker').styles(
    raw: {
      'content': 'none',
    },
  ),
  css('.rg .rg-notes').styles(
    raw: {
      'padding-left': '0',
    },
  ),
  css('.rg .rg-notes li').styles(
    raw: {
      'padding-left': '0',
    },
  ),
  css('.rg dd').styles(
    raw: {
      'padding-left': '0',
    },
  ),
];
