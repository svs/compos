defmodule Compos.Ui.TabScrollTest do
  @moduledoc """
  Top-bar tab strips scroll the selected tab into view horizontally, without
  fighting manual scrolls on unrelated patches.
  """

  use ExUnit.Case, async: true
  require Phoenix.LiveViewTest
  import Phoenix.ConnTest
  @endpoint Compos.Ui.Endpoint

  @tab_scroll_js Path.expand("../../../priv/static/tab-scroll.js", __DIR__)
  @editor_css Path.expand("../../../priv/static/editor.css", __DIR__)

  defp run_js!(body) do
    script = """
    const fs = require("fs");
    const src = fs.readFileSync(#{Jason.encode!(@tab_scroll_js)}, "utf8");

    function makeEnv() {
      const tabsList = [];
      globalThis.window = { addEventListener: () => {} };
      globalThis.document = {
        querySelectorAll: (sel) => (sel === "c-tabs" ? tabsList : [])
      };
      eval(src);
      return {
        sync: () => globalThis.window.tabScroll.sync(),
        setTabs: (list) => {
          tabsList.length = 0;
          tabsList.push(...list);
        }
      };
    }

    function makeStrip({
      tabWidths,
      prefix = 0,
      suffix = 0,
      viewWidth = 200,
      zoom = 1,
      wrapper = false,
      activeIdx = 0,
      ghost = false,
      moreWidth = 0
    }) {
      let x = prefix;
      const realTabs = tabWidths.map((w, i) => {
        const left = x;
        x += w;
        return {
          idx: i,
          left,
          right: left + w,
          width: w,
          dataset: { pick: "tab-" + i },
          textContent: "Tab " + i,
          getAttribute: (a) => (a === "phx-value-id" ? "g-" + i : null)
        };
      });
      const total = x + moreWidth + suffix;

      const scroller = {
        clientWidth: viewWidth,
        offsetWidth: viewWidth,
        clientLeft: 0,
        scrollWidth: total,
        scrollLeft: 0,
        getBoundingClientRect() {
          return {
            left: 100,
            right: 100 + this.clientWidth * zoom,
            width: this.clientWidth * zoom
          };
        }
      };

      const state = { activeIdx };

      realTabs.forEach((t) => {
        t.getBoundingClientRect = () => ({
          left: 100 + (t.left - scroller.scrollLeft) * zoom,
          right: 100 + (t.right - scroller.scrollLeft) * zoom,
          width: t.width * zoom
        });
      });

      const tabs = {
        clientWidth: wrapper ? total : viewWidth,
        offsetWidth: wrapper ? total : viewWidth,
        clientLeft: 0,
        scrollWidth: total,
        scrollLeft: 0,
        getBoundingClientRect() {
          return wrapper
            ? { left: 100 - scroller.scrollLeft * zoom, width: total * zoom }
            : scroller.getBoundingClientRect();
        },
        closest(sel) {
          if (sel.includes("ghost")) return ghost ? {} : null;
          if (sel === ".dseg-tabs") return wrapper ? scroller : null;
          return null;
        },
        querySelector(sel) {
          if (sel.includes("c-tab-on") || sel.includes("ml-tab-on")) {
            return realTabs[state.activeIdx] || null;
          }
          return null;
        },
        querySelectorAll(sel) {
          if (sel.includes("c-tab")) return realTabs;
          return [];
        }
      };

      if (!wrapper) {
        Object.defineProperties(tabs, {
          clientWidth: { get: () => scroller.clientWidth, set: (v) => (scroller.clientWidth = v) },
          offsetWidth: { get: () => scroller.offsetWidth, set: (v) => (scroller.offsetWidth = v) },
          scrollWidth: { get: () => scroller.scrollWidth, set: (v) => (scroller.scrollWidth = v) },
          scrollLeft: { get: () => scroller.scrollLeft, set: (v) => (scroller.scrollLeft = v) }
        });
      }

      return { tabs, scroller, realTabs, state };
    }

    const env = makeEnv();
    #{body}
    """

    path = Path.join(System.tmp_dir!(), "compos-tab-scroll-\#{System.unique_integer([:positive])}.js")
    File.write!(path, script)

    try do
      {out, 0} = System.cmd("node", [path], stderr_to_stdout: true)
      Jason.decode!(out)
    after
      File.rm(path)
    end
  end

  test "frame top bar (.ml-tabs) scrolls selected tab into view in both directions" do
    res =
      run_js!("""
      // 8 tabs x 80px = 640px + 60px 'more' chip = 700px; viewport 200px
      const s = makeStrip({ tabWidths: Array(8).fill(80), moreWidth: 60, viewWidth: 200, activeIdx: 5 });
      env.setTabs([s.tabs]);

      env.sync();
      const at5 = s.scroller.scrollLeft;

      s.state.activeIdx = 2;
      env.sync();
      const at2 = s.scroller.scrollLeft;

      s.state.activeIdx = 7;
      env.sync();
      const atLast = s.scroller.scrollLeft;

      s.state.activeIdx = 0;
      env.sync();
      const atFirst = s.scroller.scrollLeft;

      process.stdout.write(JSON.stringify({ at5, at2, atLast, atFirst }));
      """)

    # Tab 5 is 400..480: right edge 480 -> 480 - 200 + 16 pad = 296
    assert res["at5"] == 296
    # Tab 2 is 160..240: left edge 160 -> 160 - 16 pad = 144
    assert res["at2"] == 144
    # Last real tab (560..640) + 60px 'more' chip fits in 200px -> scrolls to maxScroll 500
    assert res["atLast"] == 500
    # First tab scrolls back to 0
    assert res["atFirst"] == 0
  end

  test "window header (.dseg-tabs) scrolls the wrapper and reveals prefix/suffix arrows" do
    res =
      run_js!("""
      // 40px prefix (<- SPC) + 8 tabs x 60px + 20px suffix (->) = 540px; viewport 200px
      const s = makeStrip({
        tabWidths: Array(8).fill(60),
        prefix: 40,
        suffix: 20,
        viewWidth: 200,
        wrapper: true,
        activeIdx: 4
      });
      env.setTabs([s.tabs]);

      env.sync();
      const at4 = s.scroller.scrollLeft;
      const innerScroll = s.tabs.scrollLeft;

      s.state.activeIdx = 7;
      env.sync();
      const atLast = s.scroller.scrollLeft;

      s.state.activeIdx = 0;
      env.sync();
      const atFirst = s.scroller.scrollLeft;

      process.stdout.write(JSON.stringify({ at4, innerScroll, atLast, atFirst }));
      """)

    # Tab 4 is 280..340 -> 340 - 200 + 16 = 156 on .dseg-tabs, inner c-tabs untouched
    assert res["at4"] == 156
    assert res["innerScroll"] == 0
    # Last tab (460..520) + 20px right arrow -> maxScroll 340
    assert res["atLast"] == 340
    # First tab (40..100) reveals 40px left prefix -> 0
    assert res["atFirst"] == 0
  end

  test "manual horizontal scroll is preserved across unrelated patches and re-synced on resize" do
    res =
      run_js!("""
      const s = makeStrip({ tabWidths: Array(8).fill(80), viewWidth: 200, activeIdx: 5 });
      env.setTabs([s.tabs]);

      env.sync();
      const initial = s.scroller.scrollLeft;

      // User manually scrolls away; unrelated patch fires with same active tab and width
      s.scroller.scrollLeft = 0;
      env.sync();
      const afterUnrelated = s.scroller.scrollLeft;

      // Window narrows (e.g. split): active tab scrolls back into view
      s.scroller.clientWidth = 160;
      s.scroller.offsetWidth = 160;
      env.sync();
      const afterNarrow = s.scroller.scrollLeft;

      // Bar temporarily widens past total (no overflow, browser resets scrollLeft to 0),
      // then narrows back to the previous width: stale cache clears and active tab re-syncs
      s.scroller.clientWidth = 700;
      s.scroller.offsetWidth = 700;
      s.scroller.scrollLeft = 0;
      env.sync();
      s.scroller.clientWidth = 160;
      s.scroller.offsetWidth = 160;
      env.sync();
      const afterReNarrow = s.scroller.scrollLeft;

      process.stdout.write(JSON.stringify({ initial, afterUnrelated, afterNarrow, afterReNarrow }));
      """)

    assert res["initial"] == 296
    assert res["afterUnrelated"] == 0
    assert res["afterNarrow"] == 336
    assert res["afterReNarrow"] == 336
  end

  test "zoom scales bounding rects back into layout pixels" do
    res =
      run_js!("""
      const s = makeStrip({ tabWidths: Array(8).fill(80), viewWidth: 200, zoom: 1.25, activeIdx: 5 });
      env.setTabs([s.tabs]);
      env.sync();
      process.stdout.write(JSON.stringify({ scrollLeft: s.scroller.scrollLeft }));
      """)

    assert res["scrollLeft"] == 296
  end

  test "ghost clones from slide animations are ignored" do
    res =
      run_js!("""
      const s = makeStrip({ tabWidths: Array(8).fill(80), viewWidth: 200, activeIdx: 5, ghost: true });
      env.setTabs([s.tabs]);
      env.sync();
      process.stdout.write(JSON.stringify({ scrollLeft: s.scroller.scrollLeft }));
      """)

    assert res["scrollLeft"] == 0
  end

  test "layout loads tab-scroll.js and editor.css lets .ml-tabs scroll horizontally" do
    css = File.read!(@editor_css)
    assert css =~ ~r/\.ml-tabs\s*\{[^}]*overflow-x:\s*auto/
    assert css =~ ~r/\.ml-tab\s*\{[^}]*flex:\s*none/

    html =
      Phoenix.LiveViewTest.render_component(&Compos.Ui.Layouts.root/1,
        inner_content: "",
        boot_id: "test"
      )

    assert html =~ "/tab-scroll.js?v="

    conn = get(build_conn(), "/tab-scroll.js")
    assert conn.status == 200
    assert conn.resp_body =~ "window.tabScroll"
  end
end
