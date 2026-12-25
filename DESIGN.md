# Design

<!-- impeccable:design-schema 1 -->

Reference world: Blender 5.3's UI, extracted from its source (see
`../design-notes/blender-5.3-default-theme.json`, parsed from
`release/datafiles/userdef/userdef_default_theme.c`; light values from
`Blender_Light_5.3.xml`; metrics from `DNA_screen_types.h`,
`interface_widgets.cc`, `interface_panel.cc`). The owner asked for "that kind
of emulator like look and feel" in Blender's "new modern UI design system".

## What stays (the design system)

1. The face pipeline: every color rides `defface!` and `Compos.Ui.FaceCSS`
   into a `--NAME-ATTR` custom property. No color literal in a component.
2. The theme registry, `define-theme`, `define-theme-from`, pairs,
   `theme-variant`, `theme-follow-system`. Every existing theme keeps its
   values; `paper` stays reachable from `M-x load-theme`.
3. The chrome skeleton: menubar, group tab strip, one modeline per window,
   echo area. Same DOM, same commands, same keys, same display list.
4. The token vocabulary of `editor.css` (`--surface-*`, `--text-*`, `--r-*`,
   `--fs-*`, `--s*`): rules keep reading the same names.

## What changes

1. New default theme pair `graphite` (dark) and `graphite-light`. A fresh
   home boots graphite; a light system report switches to graphite-light.
2. Fonts ship with the app: Inter (UI) and DejaVu Sans Mono (text), from
   Blender's own `datafiles/fonts`, both free to bundle (SIL OFL, Bitstream
   Vera). The stacks stop naming fonts a new machine may not have.
3. Type and metrics move to Blender's values: 13px chrome, 14px buffer text
   at line height 1.45 (Blender's 20px widget unit), 26px header rows
   (Blender's HEADERY), 12px labels with normal tracking, 4px widget radii,
   2px window gap, shadows on popups only.
4. First-run order: one real job first (open a folder, open its chat, ask),
   the connector setup second, the key table after that.

## The world, in tokens

Dark (`graphite`), from `userdef_default_theme.c`:

| Token | Value | Blender source |
|---|---|---|
| canvas / editor border | `#161616` | `theme_space_action` editor outline |
| top bar, menus, tooltip ground | `#181818` | `theme_menu_back`, `tooltip_back`, `topbar` |
| window (editor background) | `#1d1d1d` | `space_view3d` back |
| cards, file browser body | `#282828` | `filebrowser`, menu body |
| modelines, headers, sidebars | `#303030` | `header`, `panel_settings` |
| raised panels | `#3d3d3d` | `panel_back` |
| buttons | `#545454` | `widget` |
| primary text | `#e6e6e6` | `text` |
| list item text | `#cccccc` | `text_action`, list widget |
| dim text | `#989898` | `tab_back` |
| selection (select, region) | `#4772b3` / `#5680c2` | `widget_selected`, light preset |
| cursor and highlight | `#71a8ff` | `widget_text_cursor`, `text_hint` |
| ok / warn / alert | `#95d600` / `#d9a441` / `#ff4d84` | console_info, warning blend, console_error |
| syntax | keyword `#e6d573`, string `#ff734d`, builtin `#e62e67`, number `#48d9e6`, type `#9c73e6`, comment `#939393` | text editor syntax |
| group colors | `#e87d0d` `#2890ff` `#8bdc00` `#ff3352` `#b47aff` `#e6d573` | axis and keyframe colors |

Light (`graphite-light`), from `Blender_Light_5.3.xml`: window `#f2f2f2`,
cards `#e6e6e6`, modeline `#dbdbdb`, selection `#668ccc`, text `#1a1a1a`,
dim `#5a5a5a`, accent/cursor `#2f7cd6`. The tooltip stays dark, as
Blender's does.

Metrics, from source: header 26px (`HEADERY`), list rows 20px
(`widget_unit`), widget radius 4px (`roundness 0.2 * 20`), scrollbar
radius 10px, panel radius 4px, light widget radius 8px, editor outline
white at 8 percent, active outline white at 16 percent, popup shadow
`0 10px 30px rgba(0,0,0,0.5)`.

## Known deviations from the reference

1. Blender's `hl-line` has no equivalent; compos's test
   `a-dark-theme-shows-the-row-under-point` requires the row under point to
   stand off the window by more than 75, so `hl-line` is `#373737` on
   `#1d1d1d`, brighter than Blender would draw it.
2. `select` and `region` differ slightly (`#4772b3` vs `#5680c2`) because
   the same test separates a search match from a selection.
3. Blender draws an orange active object outline; compos keeps the blue
   active window outline. The orange accent is open choice 3 in the plan.

## Verification

Screens at 1440x900 in `../design-notes/shots/`, contrast audit
(`../design-notes/theme_audit.py`) over every stock theme plus the pair,
Scheme suites: `theme-test`, `setup-test`, `keymap`, then `bin/test-fast`.
