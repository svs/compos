---
name: app-creator
description: Build a compos app — a listing, one detail buffer per row, and actions on both. Use for requests to create an app-shaped mode (amazon, mail, sentry, whatsapp shaped), an app group, a list-plus-detail view, or app-wide keys. Read it before any define-list-mode! call: it owns the reserved list keys (/ is always the filter), the column-width budget, the responsive layout profiles, the home group, the detail window and its `` C-` `` walk.
---

# Build a compos app

An app is three things and nothing more:

- a LISTING — one selectable row per thing
- a DETAIL — one buffer per row, beside the listing
- ACTIONS — the same verbs on both, under the same keys

An app over a website is not written by hand. It is a SPEC for the site-app engine (`site-app.scm`): the site's URL patterns, and one extractive XSLT sheet per page kind. See [Apps from a website](#apps-from-a-website). Write Scheme for an app only when its source is not a website.

Name the app once and name everything after it. App `amazon` gives listing buffer `*amazon*`, modes `amazon-mode` and `amazon-detail-mode`, detail buffers `*amazon:KEY*`, commands `amazon-*`, settings `amazon-*`.

Read the `mode-create` skill first. It owns how a mode and its components are built. This skill owns what makes a mode an app.

## Discover before building

1. `(apropos "WORDS")` for every verb the app needs, `(apropos-components "WORDS")` for every part of the view.
2. Read `scheme/packages/detail.scm`. It is short and it is the whole detail contract.
3. Start from the model app: `scheme/stdlib/demo-app/demo-app.scm`, opened with `M-x demo-app`. Copy the file, rename `demo-app` to the app's name everywhere, and replace its data section with the app's own source. The model follows every rule in this skill in one short file. When the model and this skill disagree, fix the model. For a real data source, also read `sentry.scm` or `whatsapp.scm`.
4. Confirm every name you mean to call with `(boundp 'NAME)`. Do not write a call from memory.

## The four invariants

### 1. The app opens where you already are

An app does not take you anywhere. It opens in the group the frame is already in: no jump, no group of its own arriving in the switcher, nothing to find your way back from. Opening an app is not a reason to move the reader.

But every app buffer must JOIN that group. A pane holding a group member is a place, so the group saves the app's layout and restores it whole. An ungrouped pane reads as a cover: the group then refuses to save its layout on the way out, and coming back restores a tree from before the app was ever on screen.

So: no group of the app's own, and no ungrouped app buffers either.



Every render joins. No exceptions: a detail opened by a preview timer with no frame group is exactly the case that loses the layout.

### 2. The listing is a list mode

`(define-list-mode! "amazon-mode" OPTS)` with `'transient #f` — an app buffer is persistent, not a derived view.

A list already knows how to be a list. Do not rebuild filtering, marking, row motion, sorting or grouping: declare the table and the verbs, and take the rest. Read `(apropos "define a list mode")` for the full option list before you start.

`'rows` `'columns` `'cells` `'key` are the table. `'preview` is what makes it an app: moving the point opens that row's detail. `'keys` are the actions. `'doc` is the mode's help and must name every key.

Rows are data, not text. Keep the parsed record in the row and let `'cells` render it, so an action on a row has the whole record and not a printed line.

#### Keys you do not get

Four keys are bound on your map AFTER your own, so a mode that declares one silently does not get it and the footer that advertises it is a lie:

| key | is | always |
|---|---|---|
| `/` | `list-filter` | narrows the rows to what you type. `/` is the search key everywhere in this editor, so it is the search key here |
| `<` | `list-cycle-grouping` | your optional regroup callback |
| `>` | `list-cycle-sorting` | the next sort, ascending; `>>` (a second `>` at once) turns the order round. A column that says `'sort NAME` is a sort, and its heading carries the arrow. The rows read the choice with `(list-sort-by BUF)` and `(list-sort-desc? BUF)`. Without sort columns, your optional resort callback |
| `SPC` | your `'mark-command`, else `list-mark` | |

Nine more are inherited from `list-mode-map` and ARE yours to shadow: `f` also filters, `\\` pops the filter, `?` grows the keys card into the whole keymap, `n`/`p` walk, `m` marks, `u`/`U`/`*` unmark and mark-all, `x` executes the marks, `g` reverts. Most apps shadow `g` with their own refetch. That is fine.

`w` watches, on the listing and on every page (`app-watch`): a watched buffer follows its data without a `g`. An app that knows when its data changes calls `(app-watch-define! MODE)` for each of its modes and asks `(app-watching? BUF)` before it redraws; its buffers start watched. Any other app is read again by its own `g` every `app-watch-interval` seconds while it is watched and shown, and starts unwatched. Draw `w` in the keys card. A page mode that binds `w` itself keeps it.

Give your own verbs the letters none of these use. A server-side filter is not the same thing as `/` — `/` narrows the rows already drawn, so put "read a different query" on its own key (`t` for a tab, `s` for a scope) and say so in `'doc`.

After you define the mode, read the map back rather than trusting the declaration:

```scheme
(keymap-bindings (mode-keymap "amazon-mode"))
```

#### Columns have a budget

A column width of `#f` takes the rest of the line. Exactly one column should have it, and it should be the one holding the longest text. Everything else is a fixed number, and those numbers are a budget against the frame.

Declare responsive profiles instead of one wide table. They are ordered and the first match wins, so narrowest first:

```scheme
'layouts (list (list 'name 'narrow 'max-cols (lambda (buf) 84)
                     'columns amazon--narrow-columns 'cells amazon--narrow-cells)
               (list 'name 'mid 'max-cols (lambda (buf) 118)
                     'columns amazon--mid-columns 'cells amazon--mid-cells)
               (list 'name 'wide 'default #t))
```

Drop columns as the frame narrows; never let the `#f` column be squeezed to nothing. A column that is empty on almost every row has not earned its width — compute the columns from the rows and leave it out when no row fills it:

```scheme
(define (amazon--columns buf)
  (append (list (list "item" 28))
          (if (amazon--any-discount? buf) (list (list "was" 10)) '())
          (list (list "title" #f))))
```

Two things that will cost you an hour otherwise:

- The chosen profile is cached per width in the `list-layout-cache` buffer local. A profile you add after the buffer exists is not picked up until that local is cleared: `(buffer-set-local! buf 'list-layout-cache #f)`.
- A buffer with no window measures at a default width, so verify the layout in a real window, or check `(list-view-width buf)` before believing the draw.

#### Say what a column means

A column heading is a claim. If the value under it is a proposal, a draft or a request rather than the thing itself, the heading must say so, and two different kinds of fact never share one column. Test it by reading one row aloud as a sentence: if the sentence is false, the heading is wrong.

### 3. One detail buffer PER ROW, opened with display-buffer-detail!

This is the invariant that gets missed. A listing that rewrites one detail buffer works — but `` C-` `` then has a single buffer to walk and says so. Name the detail after the row's key:

```scheme
(define (amazon-detail-buffer row)
  (string-append "*amazon:" (plist-get row 'asin) "*"))

(define (amazon-show-detail! row)
  (when row
    (let ((buf (amazon-detail-buffer row)))
      (amazon-render-detail! buf row)
      (amazon-join-group! buf)
      (display-buffer-detail! buf *amazon-buffer*))))
```

`display-buffer-detail!` does four things you must not do by hand:

- picks a window through the display chain as category `detail`
- REMEMBERS that window per listing, so the next row retakes the same pane instead of growing one
- makes the detail the listing's child, so `q` on the listing takes it along
- enables `detail-mode` on it, which is where the walk comes from

Free, on every detail, once you have done the above:

| key | does |
|---|---|
| `` C-` `` | walk the details opened from this listing, most recent first |
| `` C-M-` `` | walk them the other way |
| `M-RET` | keep this detail: it takes a name of its own, and the next row opens a fresh one |

Give the kept name a rule, or it takes a number:

```scheme
(detail-name! "amazon-detail-mode"
  (lambda (buf) (string-append "*" (or (buffer-local-value 'amazon-title buf) buf) "*")))
```

Never move a detail with `switch-to-buffer!`, `pop-to-buffer` or a bare `display-buffer`. Each bypasses the remembered window, and the app grows a pane per row.

### 4. Open here, never re-tile

An app always opens in the window it was called from. Nothing else changes: no pane is re-tiled and no saved layout is restored.

`(app-open! LISTING)` shows the listing in the window you are in. `(app-open! LISTING DETAIL)` also shows the detail in the pane beside it, with `display-buffer-detail!`. The listing keeps the focus. Later rows open their detail with `display-buffer-detail!`, which reuses that window.

Do not call `panes-tile-default!`, `app-layout!`, `group-layout-save!` or `switch-to-buffer!` from the entry command. Each one moves windows that the user did not ask to move. The user arranges the app with `M-x app-layout` when they want it: the listing goes to the app's starting pane, the first unless `(app-start-pane! ID INDEX)` names another, and its pages to the next pane. No other pane moves. `M-x app-swap-windows` swaps the listing's window and the pages' window between their panes. `M-x app-hide-detail-buffers` takes the pages off the screen: each of their windows shows what it showed before, or closes, and the pages come back on the next RET. These commands need `(app-claim! BUF ID ROLE)` on each app buffer.

## Apps from a website

Status: `site-app.scm` is being built, and svsrecruiting.com is its first spec. Until `(boundp 'define-site-app)` answers `#t`, the contract below is the design, not the API.

A website app is one engine plus one site Scheme per site. The engine is written once. The site Scheme is code that knows the site: functions that read its records and functions that do its actions, each answering plists. A new site is a new site Scheme, not a pile of sheets.

**Code first, browser last.** Reach the site by the most direct door it has: its API, then its MCP server, then an HTTP fetch of its HTML parsed in Scheme. A browser tab and an XSLT sheet are the fallback for a page with no other door, such as a login only the user's Chrome holds or a script shell a fetch cannot read. Never make the browser the default path because it is generic.

**Repeated actions become code.** When the same steps happen twice (a click sequence, a fetch and parse, a form fill, a run of MCP calls), write them once as a named function in the site Scheme, stamped with `domain!` and `effects!`, and call it from the listing key, the detail key and the agent alike. An agent never works out a site action again by hand at run time.

**The app gets better and faster with use.** Each time an agent or the user does something by hand on the site, the next time should be a call. Slow paths (a browser tab, a sheet, a model guessing at a page) get replaced by direct code as soon as they repeat, and the agent does that itself rather than waiting to be asked. Someone using the app should notice it getting quicker and more capable week by week, never the same and never slower.

**When a page needs the live tab.** For a page with no other door, the app keeps one background tab of the user's own Chrome on the site, with their login, reads the page from that tab, and an action clicks the real button there. That is what works on LiveView, React and the rest, where the buttons are events and not links. Even then the reads and clicks are wrapped in site Scheme functions, never left loose in the spec.

**Every page kind reads into the same small vocabulary**, whether a site Scheme function builds it from an API answer or, as the fallback, an extractive sheet emits it:

```xml
<nav>    <link href="" key="" label=""/> …                                    </nav>
<list>   <row href="" key=""> <field name="">…</field> </row> …               </list>
<facets> <facet group="" label="" count="" href="" active=""/> …               </facets>
<page>   <title/> <section name=""> <field name=""/> <link href=""/> </section> …
         <action key="" label="" click="CSS selector" confirm=""/> …          </page>
```

The engine draws the vocabulary, the same way on every site:

| element | becomes |
|---|---|
| `<nav>` | the tab line over the listing |
| `<list>` | a list mode: one row per record, `/` narrows, `RET` opens the detail |
| `<facets>` | the margin filters, picked on `f`; a facet is a link, so picking one reads that URL |
| `<page>` | a detail buffer of our own drawing, one per row, with every link opening inside the app |
| `<action>` | a key on the listing and the detail: click the selector in the live tab, wait for the page to change, read it again, redraw |

**Detail pages preserve the site's information, not its container tree.** Apply the page-kind stylesheet to the live HTML and keep every substantive section and action. The sheet replaces generic `div` structure with semantic compos elements such as `<c-candidate>`, `<c-profile-details>`, `<c-assessment>`, `<c-application>`, `<c-job>` and `<c-actions>`. Use the narrowest honest name, preserve links and relationships as attributes or child elements, and do not discard a section merely because the first interface does not draw it yet. The reader, navigation commands and future views must be able to recover real records and relationships from the transformed page rather than scrape presentation text.

**The spec** names the site, its URL patterns and the reader for each (a site Scheme function, or a sheet as the fallback), and the keys: which `<nav>` link is the home, and which `<action>` label takes which letter.

**Site-specific stuff stays in the app, never in `site-app.scm`.** `site-app.scm` is only the generic plumbing that connects an app with the website backing it: the live tab, sheets, lists, details, keys, actions. Anything that knows about one site goes in that site's own app (`ats.scm` for svsrecruiting.com) as spec settings and hooks: its field names, its words and their tones, its header layout, its rating marks, its ornaments, its buttons. The same goes for the web framework the site happens to be built with: the app drives a real browser, so it clicks CSS selectors the sheet emits and waits for the ready mark the spec names. It never builds `phx-*` or other framework attributes itself. When the engine needs a site fact, add a spec key with a neutral default; do not hardcode a site's words in the engine.

**Every page kind is a major mode in one chain.** The spec's `'detail-mode` (`ats-detail-mode`) derives from `site-app-detail-mode`, and each page's `'detail-kind` (`ats-approval-mode`, `ats-application-mode`, ...) derives from that with `define-derived-mode`. Never make a page kind a minor mode: minor modes have no parents and no order, so nothing could say which one is most specific. The chain is what other things walk. A chat made for the page takes the chat part of each mode in it (`mode-chat-setup!`), and its opening prompt comes from the deepest mode that has one (`mode-chat-opening!`). The page's button keys go in its kind's keymap and inherit the rest. Minor modes are only for what cuts across kinds, such as `detail-mode`'s window placement. The app's pages still share one pane, because `'detail-family` names the app's detail mode and `display-buffer-detail!` treats pages of one family as kin.

**Every index is one major mode.** A spec's `'index-mode` (`ats-mode`) is the list mode of all its sections, so window placement, which reads only the major mode, keeps them in one pane. Each section (`ats-approvals-mode`, ...) is a minor mode on it that holds the section's own keys.

**Hot reload re-runs only the forms whose text changed.** When you edit a page's plist, the spec that lists it and the `(define-site-app ...)` call keep the old value. Evaluate both again, or edit them too.

**Writing a sheet**, only for a page with no other door. Read the page from the live tab, run `xslt-discover` with `xslt-discover-depth` raised, find the record anchor (see the four ways it goes wrong below), and write the sheet by hand. `xslt-learn` makes subtractive sheets for reading; it cannot make records. Prefer `data-testid`, ids and ARIA roles over classes. When the site is the user's own and hard to read, fix the site: add `data-testid` to rows and buttons, and make tabs and filters real links.

**Checking a spec.** Keep a saved copy of each page kind with the counts its sheet must find, and check the live site against them. A redesign then shows up as a failed check, not as an empty list.

**What does not work.** A button that opens the browser's own dialog, a file upload, or anything behind a captcha. Say so in the detail rather than drawing a key that fails.

## Where the rows come from

A listing is only as good as what fills it, and this is where an app is most often built wrong.

### Fetch the rendered page, not a reading

`(browser-snapshot URL K &optional WAIT)` loads URL in a background tab and answers the rendered html. It carries the reader's cookies, so the prices and the delivery promises are the account's own, and nothing of their browser moves.

Do NOT use `browse` for an app's data. `browse` answers a *reading* — the page through pandoc, as markdown. One app was built that way and grew twenty-four helpers to slice a price out of prose, every one of them a guess about how a sentence is punctuated. The html is the data; markdown is a rendering of it.

`WAIT` names a CSS selector the content is finished by. A load event is not an answer: Amazon's cart replies `complete` with an empty basket and fills it afterwards, so a snapshot without a selector reads a cart with nothing in it.

The callback is not a reason to write a polling loop. There is already a way to wait:

```scheme
(task-await
  (task-spawn (lambda ()
    (let ((done #f) (val #f))
      (browser-snapshot url (lambda (h) (set! val h) (set! done #t)))
      (wait-until (lambda () done) 20000 50)
      val))))
  25000)
```

Every hand-rolled `debounce!` retry chain in an app is this, written again and worse.

A website app that keeps its live tab reads from that tab instead: `(tab-eval TAB "document.documentElement.outerHTML" K)`. A snapshot opens and closes a tab each time, and the page it reads is not the one the actions click.

### The sheet that extracts, not the sheet that deletes

There are two kinds of stylesheet and only one of them makes rows.

`xslt-learn` writes a SUBTRACTIVE sheet: copy the document, delete the furniture. That is how a page becomes a calm reading, and it is genuinely good at it — on a product page it found six sponsored slots by itself. It cannot make records, because nothing in it names a field.

A listing needs an EXTRACTIVE sheet, and you write that by hand: `method="text"`, one record per repeating unit, emitted as JSON. `json-parse` turns it into plists with symbol keys, which is what `'rows` wants — records, not text.

Find the anchor with `xslt-discover`, and raise `xslt-discover-depth` first. It defaults to 6, the record container is usually deeper, and `xslt-children` answers nothing below the depth you asked for, which reads exactly like a page with no rows in it.

### Four ways the anchor is wrong

- **Anchor on the record, not the slot it sits in.** Amazon marks its ad carousels `s-result-item` the same as its products: on one page, 24 `s-result-item` nodes were 16 products, 2 ad carousels, 3 labels, the facet rail, related searches and a help line. `puis-card-container` is products only.
- **A page often holds two lists.** A cart carries `sc-active-*` and `sc-saved-*` — 4 against 15 on a real one. Anything that searches the page as a whole calls saved-for-later "in the cart".
- **An element can carry the identifying attribute and not be a record.** A removal notice keeps its asin and its `sc-active-` id and holds no product. Test for a field only a real record has: a thing in a cart has a quantity.
- **Markup has generations.** Stable ids like `#*_feature_div` and `.udm-primary-delivery-message` outlive webpack-hashed classes like `._npack-asin-card_style_card__33l20`, which change without warning and fail silently. Anchor on the former and the sheet survives a redesign.

### Clean it for the column it lands in

The page writes for a page. A column is narrower and repeats every row, so cut what every row shares: `FREE delivery Today 4 pm - 8 pm on ₹399 of items` is a date wearing thirty characters of boilerplate, and the threshold is a condition on the order, not a time.

A listing thumbnail is sized for a listing. A detail page asking for the same URL gets a crop meant for a table cell; serve the page its own size where the site allows it.

### Ask the source, do not infer from a count

An action that changes something elsewhere is confirmed by asking what is there now, not by watching a number move. "The cart page names this ASIN" is an answer. "The badge went from 3 to 4" is a guess that a stale badge, another tab, or a second click can fake — and it cannot tell you *which* thing was added.

## The detail may be a rendered page

A detail buffer is not limited to text. Set the renderer and it is HTML:

```scheme
(buffer-set-local! buf 'preview-renderer "html")
(enable-minor-mode! buf "preview-mode")
(preview-heal! buf)
```

Two things follow from the sandbox (`allow-same-origin` only, no scripts):

- No JS runs in the page. All behaviour is Scheme.
- A link is not a navigation. The editor intercepts it on mousedown and hands the href to Scheme. Claim a verb and the page gets buttons:

```scheme
(add-hook! (list 'preview-link "cart") (lambda (arg) (amazon-cart-add! arg)))
;; then in the page: <a class='btn' href='compos:cart/B0BLVCFK8D'>Add to cart</a>
```

Size the page in `rem` off a `vw`-based root font. The preview lays out far wider than the pane and paints scaled, so fixed pixels come out at about half the size you meant.

## Actions

Same verb, same key, both places. The listing reads its row with `(list-current BUF)`; the detail keeps its record in a buffer-local. One function takes the record and does the work, and both keys call it.

Every action answers: a `message` on the way in, a `message` with the result, and the raw failure into the app's own log buffer. An action that fails silently is a bug report you will never receive.

Actions that leave the editor — a cart, a send, a purchase — are the user's click, never the agent's. Wire them; do not fire them to test.

## The detail page: keys, anchors, cache

compos beats the website because it has keymaps. A review runs from the listing without leaving it: the listing's keys reach the page beside it, and the page is read by its parts. Build every detail this way.

### A page, not a dump

A detail page that is only `label  value` rows is a debug dump. Users call it naff, and they are right. Build the page from what the thing IS:

- A header: the name, its state as a coloured badge, and one line that says what it is.
- The action bar, directly under the header (see the next section). A verb the page offers and does not draw is a verb the user does not know about.
- The thing's own collection as rows the point can sit on: the models of a connector, the requests of a webhook, the messages of a thread. An action on a row acts on that row (`t` tests THIS model), so the page is worth moving through.
- The facts in named sections (Setup, Keys, Last test), each a few lines, not one long table. A fact that needs an action says the key that does it.
- Read `docs/COMPONENTS.md` and `(apropos-components "WORDS")` before you draw anything: badges, cards, action bars and key cards exist. Do not draw them again in text.

### Every button has a key

There is no button without a key, and the key is drawn on it. Draw the bar with `ui/actions`; an action is `(CLICK LABEL KEY [CLASS])`, CLASS its tone (`good`, `bad`). Take the site's own key when it has one, else the first free letter of the label. A button the app cannot press itself still gets its key: it opens the page on the site, and the label says so (`↗`). The same key works from the listing automatically: any key not caught by a read-only index/listing forwards to its open detail buffer (including detail minor/anchor maps and multi-key chords). Keep calling `app-detail-keys!` when you want those commands listed in the listing's `C-h b` / `M-x`.

### Header tabs on listings and multi-view pages

Every app with views, buckets, or sections puts them in the window header line — never in body prose or a plain title string:

- On a listing (`define-list-mode!`), pass `'header-tabs (lambda (buf) '((CMD LABEL CURRENT? [KEY]) ...))`. `tabulated-list` calls `header-tabs!` automatically, drawing clickable tabs with `←`/`→` stepping and `SPC <key>` shortcuts.
- On a detail page with tabs, call `(header-tabs! buf tabs)` or pass `'tabs TABS` to `(anchor-page! buf blocks 'tabs TABS 'keys KEYS)`.
- `demo-app.scm` shows the exact pattern (`demo-app--header-tabs`).

### Every page shows its keymap

Every buffer of the app draws its keys: the listing and each page. A key that works but is not drawn does not exist for the user.

- The listing draws its keys card from `'footer`.
- Each page draws the same card by passing `'keys KEYS` to `(anchor-page! buf blocks 'keys KEYS)` (or setting `footer-line-blocks` with `ui/keys-bar` on every draw). Include `TAB` (`anchors`), `` C-` ``, and `M-RET`. (`display-buffer-detail!` falls back to a default keys bar and enables `anchor-mode` if a page forgets, but declare yours explicitly from the verb table.)
- Make both cards, both keymaps and the action bar from one table of verbs. Then a verb cannot be bound in one place and missing in another. `demo-app-verbs` in the model app does this.

### Anchor the content, never the controls

Draw every detail page with `(anchor-page! BUF BLOCKS)`. It gives each part of the page a text line and an anchor, and each row inside a part (a table row, a stat, a list or key-value row) a line of its own, turns on `anchor-mode`, and keeps point across redraws. Without it a page's text is a short summary, and `C-v`, `C-n` and `TAB` do not move the page at all. Set `render-blocks` by hand only for a page that numbers its own lines.

The page declares its anchors with `anchor-set!` after every draw and turns on `anchor-mode`. An anchor is a stop for reading, so:

- Never anchor anything a key already reaches: the action bar, the tabs, a menu, a pager.
- The first anchor is the header. Then the content parts in reading order: for an approval, the assessment, then the email and its sections.
- A card is a stop only when nothing inside it is one.
- No breadcrumbs or position line on the page. The listing is the navigation.
- End the page with a mark under the last part (a rule and `end`), so the reader knows there is no more.

`TAB` / `S-TAB` and `M-n` / `M-p` walk the anchors on the page, `f` folds an anchor, and `M-g a` jumps by name. Never bind `M-<down>` or `M-<up>` on the listing or the detail page: global `scroll-other-window` automatically targets the detail window opened with `display-buffer-detail!`, steps its anchors (and pages past the end), and scrolls the other window from the detail page.

Agents read a page the same way: `(buffer-outline BUF)` first, then `(buffer-section BUF NAME)`. A page with no anchors is a wall to them too.

### Imenu is chosen, not collected

`s-i` (imenu) is how a reader gets to a thing in this buffer by its name. Without a decision it gets an index of whatever the blocks happen to carry. A page then lists every part with kind `""` and the part's whole body run together as its doc, title line included. A listing lists every row as `entry`, named by its first two cells stuck together (`Udit Rai  3`), with every other cell joined by `·` and no labels. Nobody can choose from that.

Decide the index for the listing and for each page kind, the same way you decide the columns:

1. **Entries are what a reader would type to get there.** On a person's page that is the parts (Numbers, Follow-ups, Fundraisers) and each fundraiser by its name. On a month's page it is the parts and each executive. On a listing it is the rows by the name the reader knows: the person or the month, never a cell of figures.
2. **Every entry has a KIND, the noun of the thing**: `part`, `executive`, `fundraiser`, `lead`. Kinds become imenu's tabs, so choose kinds a reader would want to filter by, and never leave KIND empty. Name the tab imenu opens on with `(buffer-set-local! BUF 'imenu-tab KIND)`.
3. **DOC is one line to choose by**: the figure or the state, labelled (`₹61,000 collected · 3 started`). Never the part's body, never bare numbers.
4. **Leave out**: the action bar, the tabs, the page title repeated as an entry, a part that says `reading…` or is empty, numbered rows (`Mode 1`), and anything listed twice.

How:

- The whole index, for a listing or a page: `(buffer-set-local! BUF 'imenu-index-function 'APP--imenu)`, where `(APP--imenu BUF)` answers rows `(LINE KIND NAME DOC)`. It wins over every default, and it is the only way to drop a part. Read the lines from the page's anchors (`anchor-find`, `anchor-start`, `line-number-at-pos`) or the listing's rows; never count them by hand.
- One component's entry: `'imenu-name NAME` on its props, `'anchor-data (list 'kind KIND 'doc DOC)` for its kind and doc, and `'imenu-key` for a letter that jumps to it.
- `anchor-page!` names a part after its title when you give it nothing better. That is a fallback, not a decision.

Check it as the reader will: `(imenu-rows BUF)` for the listing and for one page of each kind. Every row must have a kind, a name a person would type, and a one-line doc. Anything you would not jump to has to go.

### The cache is the product

- One detail buffer per row keeps what it last read. Opening it draws that at once; a read under a minute old stands, an older one rereads behind it.
- Read the rows a reader goes to next before they are asked for (three below, one above), filed off screen: store, do not draw.
- An answer lands in its own row's buffer whenever it comes. Check the buffer's own generation, not one global counter, or moving on throws the reads away.
- What outlives a buffer (geocodes, lookups, fetched pages) goes in the content cache: `(cache-get 'NS KEY)`, `(cache-put! 'NS KEY STRING)`, `(cache-del! 'NS KEY)`, memory then disk under `~/.cache/compos` (`compos-cache-dir`). A file a tool reads by path goes to `(cache-path 'NS NAME)`; each namespace is capped by `content-cache-max-mb`. Never write your own `.scm` data file under `~/.compos`: the hot-loader reloads it as code, and every saved row fails as `not a function: "KEY"`.

### Colours come from the theme

`var(--ok-fg)`, `var(--warn-fg)`, `var(--alert-fg)`, `var(--accent-fg)`, `var(--dim-fg)`, `var(--default-fg)`, `var(--hl-line-bg)`, `var(--border-bg)`; tints with `color-mix(in srgb, var(--ok-fg) 16%, transparent)`. Never a hex: it breaks every dark theme.
## Entry command

One command named after the app, and it is the only way in. When you report the app, tell the user that command (`M-x amazon`) first: an app they cannot open is not built.

```scheme
(define-command "amazon" "Open the Amazon app"
  (lambda ()
    (let ((buf (amazon-listing!)))   ;; creates, joins, sets the mode, renders
      (app-open! buf)
      (amazon-show-detail! (list-current buf)))))
```

## Verify

0. Look at it. Show the listing and one page in a real window and read them as the user will. A wall of `label  value` rows, or a page with no buttons, is not done.
1. `(boundp 'NAME)` for every new public name, then `(apropos ...)` for its metadata.
1a. Header tabs, keys, and `anchor-mode` on BOTH buffers:
    - Listing has `'header-tabs` (`(buffer-local-value 'header-line-blocks LIST)` non-empty when the app has views/buckets) and `'footer` (`footer-line-blocks` non-empty).
    - Detail page has `(minor-mode-on? DETAIL "anchor-mode")` true, `(anchor-list DETAIL)` non-empty, `footer-line-blocks` non-empty, and every verb bound on both `(mode-keymap LIST-MODE)` and `(mode-keymap DETAIL-MODE)` via `app-detail-keys!`.
2. Open the app. `(window-list-all)` shows three panes in ONE frame, and `(buffer-group BUF)` is the group you opened it in, for the listing AND every detail.
3. Move down two rows, then `(buffer-list)`: one detail buffer per visited row, and `(detail-window "*amazon*")` is the same window id throughout.
4. Drive `` C-` `` through `KeyDispatch.handle_key/1` and confirm it walks those buffers rather than reporting one.
5. `q` on the listing takes the details with it. A detail kept with `M-RET` stays.
6. Narrow the frame below `window-layout-wide-cols`, run the layout again, confirm it stacks instead of columning.
7. Leave the group and come back: the layout is the one you left.
