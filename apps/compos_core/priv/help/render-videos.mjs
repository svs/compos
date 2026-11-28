#!/usr/bin/env node
// render-videos.mjs -- render shipped help-guide animations as crisp looping WebM videos.
// Uses cached Playwright headless Chromium (over raw CDP) + bundled ffmpeg-mac. Zero npm deps.
// Run: node apps/compos_core/priv/help/render-videos.mjs [slug ...]

import { spawn } from 'node:child_process';
import fs from 'node:fs';
import http from 'node:http';
import os from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const OUT_DIR = path.join(__dirname, 'videos');
const WIDTH = 640;
const HEIGHT = 380;
const FPS = 14;
const SLOW = 1.85;

function findBinary(cachePrefix, relCandidates) {
  const base = path.join(os.homedir(), 'Library', 'Caches', 'ms-playwright');
  if (!fs.existsSync(base)) return null;
  const dirs = fs.readdirSync(base).filter((d) => d.startsWith(cachePrefix)).sort().reverse();
  for (const d of dirs) {
    for (const rel of relCandidates) {
      const p = path.join(base, d, rel);
      if (fs.existsSync(p)) return p;
    }
  }
  return null;
}

const CHROME = process.env.COMPOS_CHROME || findBinary('chromium-', [
  'chrome-mac-arm64/Google Chrome for Testing.app/Contents/MacOS/Google Chrome for Testing',
  'chrome-mac-x64/Google Chrome for Testing.app/Contents/MacOS/Google Chrome for Testing',
]) || findBinary('chromium_headless_shell-', [
  'chrome-headless-shell-mac-arm64/chrome-headless-shell',
  'chrome-headless-shell-mac-x64/chrome-headless-shell',
  'chrome-linux/headless_shell',
]);

const FFMPEG = process.env.COMPOS_FFMPEG || findBinary('ffmpeg-', ['ffmpeg-mac', 'ffmpeg-linux']) || 'ffmpeg';

if (!CHROME) {
  console.error('Could not locate headless chromium binary. Set COMPOS_CHROME.');
  process.exit(1);
}

// --- Shared HTML stage template ---------------------------------------------
const STAGE_HTML = `<!doctype html>
<html>
<head>
<meta charset="utf-8">
<style>
  * { box-sizing: border-box; margin: 0; padding: 0; }
  :root {
    --bg: #13151a;
    --surface: #1a1d24;
    --surface-2: #21252f;
    --border: #2c313e;
    --border-active: #e6a95c;
    --fg: #ece8df;
    --dim: #8a91a0;
    --faint: #585f6e;
    --accent: #e6a95c;
    --blue: #7ab8ff;
    --green: #6ad395;
    --purple: #c19bf5;
    --coral: #f08074;
    --mono: ui-monospace, 'SF Mono', Menlo, monospace;
    --sans: -apple-system, BlinkMacSystemFont, 'SF Pro Text', system-ui, sans-serif;
    --serif: Georgia, 'New York', ui-serif, serif;
  }
  html, body {
    width: 640px; height: 380px; overflow: hidden;
    background: var(--bg); color: var(--fg);
    font-family: var(--sans);
    -webkit-font-smoothing: antialiased;
  }
  .frame {
    width: 640px; height: 380px;
    display: flex; flex-direction: column;
    background: radial-gradient(circle at 20% 0%, #1c2029 0%, #13151a 70%);
    position: relative;
  }
  .topbar {
    height: 30px; padding: 0 12px;
    display: flex; align-items: center; justify-content: space-between;
    background: #101217; border-bottom: 1px solid var(--border);
    font-family: var(--mono); font-size: 11px; color: var(--dim);
  }
  .topbar-left { display: flex; align-items: center; gap: 8px; }
  .dots { display: flex; gap: 5px; margin-right: 4px; }
  .dot { width: 8px; height: 8px; border-radius: 50%; background: #2c313e; }
  .dot.r { background: #e06c75; } .dot.y { background: #e5c07b; } .dot.g { background: #98c379; }
  .pill {
    padding: 2px 7px; border-radius: 99px; font-size: 10px; font-weight: 600;
    background: rgba(230,169,92,0.14); color: var(--accent); border: 1px solid rgba(230,169,92,0.35);
  }
  .pill.blue { background: rgba(122,184,255,0.14); color: var(--blue); border-color: rgba(122,184,255,0.35); }
  .pill.green { background: rgba(106,211,149,0.14); color: var(--green); border-color: rgba(106,211,149,0.35); }
  .workspace {
    flex: 1; display: flex; padding: 8px; gap: 8px;
    position: relative; overflow: hidden;
  }
  .pane {
    background: var(--surface); border: 1px solid var(--border);
    border-radius: 6px; display: flex; flex-direction: column;
    overflow: hidden; position: relative; min-width: 0; min-height: 0;
  }
  .pane.active {
    border-color: var(--border-active);
    box-shadow: 0 0 0 1px rgba(230,169,92,0.28), 0 8px 24px rgba(0,0,0,0.35);
  }
  .pane-head {
    height: 24px; padding: 0 9px; display: flex; align-items: center; justify-content: space-between;
    background: #161920; border-bottom: 1px solid var(--border);
    font-family: var(--mono); font-size: 10.5px; color: var(--dim); flex: none;
  }
  .pane.active .pane-head {
    background: rgba(230,169,92,0.11); color: var(--fg);
  }
  .pane-title { font-weight: 600; display: flex; align-items: center; gap: 6px; }
  .focus-dot { width: 6px; height: 6px; border-radius: 50%; background: var(--faint); }
  .pane.active .focus-dot { background: var(--accent); box-shadow: 0 0 8px var(--accent); }
  .pane-body {
    flex: 1; padding: 10px 12px; font-family: var(--mono); font-size: 11.5px; line-height: 1.55;
    color: #d6d2c9; overflow: hidden; position: relative;
  }
  .pane-body.prose { font-family: var(--sans); font-size: 12px; line-height: 1.55; }
  .ln { color: var(--faint); display: inline-block; width: 22px; user-select: none; }
  .kw { color: var(--purple); } .fn { color: var(--blue); } .str { color: var(--green); }
  .cm { color: var(--dim); font-style: italic; } .hl { background: rgba(230,169,92,0.28); color: #fff; border-radius: 2px; padding: 0 2px; }
  .hl-cur { background: var(--accent); color: #13151a; font-weight: 700; border-radius: 2px; padding: 0 2px; }
  .caret { display: inline-block; width: 7px; height: 14px; background: var(--accent); vertical-align: text-bottom; margin-left: 1px; }
  /* HUD */
  .hud {
    position: absolute; left: 50%; bottom: 14px; transform: translateX(-50%);
    display: flex; align-items: center; gap: 12px;
    padding: 10px 18px; border-radius: 12px;
    background: rgba(14,16,22,0.95);
    border: 1.5px solid rgba(230,169,92,0.6);
    box-shadow: 0 12px 34px rgba(0,0,0,0.68);
    z-index: 40; white-space: nowrap; max-width: 616px;
  }
  .keys { display: flex; align-items: center; gap: 6px; }
  .kbd {
    display: inline-flex; align-items: center; justify-content: center;
    padding: 5px 11px; border-radius: 6px;
    font-family: var(--mono); font-size: 17px; font-weight: 800; letter-spacing: 0.02em;
    color: #13151a; background: var(--accent);
    box-shadow: 0 3px 0 #a36f2c;
  }
  .kbd.pressed { transform: translateY(2px); box-shadow: 0 1px 0 #a36f2c; background: #f9cf8e; }
  .hud-label { font-size: 15px; font-weight: 600; color: #f7f4ec; letter-spacing: -0.01em; }
  .progress {
    height: 3px; background: #1c2029; width: 100%; position: relative; flex: none;
  }
  .progress-bar { height: 100%; background: linear-gradient(90deg, var(--accent), var(--blue)); }
  /* Modal / Palette / Minibuffer */
  .overlay {
    position: absolute; left: 50%; top: 24px; transform: translateX(-50%);
    width: 430px; background: #191d26; border: 1px solid var(--border-active);
    border-radius: 8px; box-shadow: 0 18px 44px rgba(0,0,0,0.65); overflow: hidden; z-index: 25;
  }
  .ov-input {
    padding: 8px 12px; border-bottom: 1px solid var(--border);
    font-family: var(--mono); font-size: 12px; color: var(--fg); display: flex; gap: 6px;
  }
  .ov-prompt { color: var(--accent); font-weight: 700; }
  .ov-row {
    padding: 5px 12px; display: flex; justify-content: space-between; align-items: center;
    font-family: var(--mono); font-size: 11px; color: var(--dim);
  }
  .ov-row.sel { background: rgba(230,169,92,0.18); color: var(--fg); }
  .ov-key { color: var(--accent); font-weight: 600; font-size: 10.5px; }
  .list-row {
    padding: 5px 10px; display: flex; justify-content: space-between; align-items: center;
    font-size: 11.5px; border-radius: 4px; color: #c7c4bc; margin-bottom: 2px;
  }
  .list-row.sel { background: rgba(230,169,92,0.18); color: var(--fg); font-weight: 600; }
  .badge {
    font-family: var(--mono); font-size: 9.5px; padding: 1px 6px; border-radius: 4px;
    background: rgba(122,184,255,0.16); color: var(--blue);
  }
  .badge.ok { background: rgba(106,211,149,0.16); color: var(--green); }
  .badge.warn { background: rgba(230,169,92,0.16); color: var(--accent); }
  .chat-msg { margin-bottom: 8px; padding: 7px 9px; border-radius: 6px; font-size: 11px; line-height: 1.45; }
  .chat-user { background: rgba(122,184,255,0.12); border-left: 2px solid var(--blue); }
  .chat-bot { background: #21252f; border-left: 2px solid var(--accent); }
  .card {
    margin-top: 6px; padding: 6px 8px; border-radius: 5px;
    border: 1px solid var(--border); background: #161920; font-family: var(--mono); font-size: 10px;
  }
</style>
</head>
<body>
<div class="frame" id="app"></div>
<script>
function ease(x) { x = Math.max(0, Math.min(1, x)); return x < 0.5 ? 2*x*x : 1 - Math.pow(-2*x+2, 2)/2; }
function lerp(a, b, t) { return a + (b - a) * ease(t); }
function sym(s) {
  return s
    .replace(/\bs-/g, '⌘')
    .replace(/\bC-/g, '⌃')
    .replace(/\bM-/g, '⌥')
    .replace(/\bRET\b/g, '↩')
    .replace(/\bTAB\b/g, '⇥');
}
function hud(keys, label, pressed) {
  const ks = keys.map(k => '<span class="kbd' + (pressed ? ' pressed' : '') + '">' + sym(k) + '</span>').join('');
  return '<div class="hud"><div class="keys">' + ks + '</div><div class="hud-label">' + sym(label) + '</div></div>';
}
function topbar(group, right, pillClass = '') {
  return '<div class="topbar"><div class="topbar-left"><div class="dots"><span class="dot r"></span><span class="dot y"></span><span class="dot g"></span></div><span>compos</span><span class="pill ' + pillClass + '">' + group + '</span></div><div>' + right + '</div></div>';
}
function prog(p) { return '<div class="progress"><div class="progress-bar" style="width:' + (p*100).toFixed(1) + '%"></div></div>'; }

const SCENES = {
  'navigation-panes': {
    duration: 5.6,
    render(t, d) {
      const split1 = ease((t - 0.5) / 0.65);
      const split2 = ease((t - 2.4) / 0.6);
      const close2 = ease((t - 4.3) / 0.55);
      const rightFlex = split1;
      const bottomFlex = split2 * (1 - close2);
      let active = 0;
      if (t >= 1.5 && t < 3.4) active = 1;
      if (t >= 3.4 && t < 4.3) active = 2;
      if (t >= 4.3) active = 1;

      let h = '';
      if (t < 1.35) h = hud(['C-x', '3'], 'Split side by side', t > 0.4 && t < 0.85);
      else if (t < 2.25) h = hud(['s-→'], 'Glide focus to right pane', t > 1.45 && t < 1.85);
      else if (t < 3.3) h = hud(['C-x', '2'], 'Split stacked', t > 2.35 && t < 2.8);
      else if (t < 4.2) h = hud(['C-x', 'o'], 'Cycle focus across panes', t > 3.35 && t < 3.75);
      else h = hud(['C-x', '0'], 'Close active pane (buffer stays open)', t > 4.25 && t < 4.7);

      const code1 = '<div><span class="ln">1</span><span class="kw">(define</span> (<span class="fn">greet</span> who)</div><div><span class="ln">2</span>  (string-append <span class="str">"Hello, "</span> who))</div><div><span class="ln">3</span></div><div><span class="ln">4</span><span class="cm">;; Windows are views onto buffers.</span></div><div><span class="ln">5</span><span class="cm">;; Split freely, close safely.</span></div>';
      const code2 = '<div><span class="ln">1</span># Design notes</div><div><span class="ln">2</span></div><div><span class="ln">3</span>- Focus has the warm border</div><div><span class="ln">4</span>- <span class="fn">s-←/→</span> moves spatially</div><div><span class="ln">5</span>- <span class="fn">C-x 1</span> keeps just this pane</div>';
      const code3 = '<div><span class="cm">*Messages*</span></div><div>Loaded help-guide</div><div>Split window cleanly</div>';

      return topbar('work', 'Windows & Panes · columns')
        + '<div class="workspace">'
        + '<div class="pane' + (active===0?' active':'') + '" style="flex:1">'
        + '<div class="pane-head"><span class="pane-title"><span class="focus-dot"></span>init.scm</span><span>scheme-mode</span></div>'
        + '<div class="pane-body">' + code1 + '</div></div>'
        + (rightFlex > 0.02 ? (
          '<div style="flex:' + rightFlex.toFixed(3) + ';display:flex;flex-direction:column;gap:8px;min-width:0;opacity:' + Math.min(1, rightFlex*1.5).toFixed(2) + '">'
          + '<div class="pane' + (active===1?' active':'') + '" style="flex:1">'
          + '<div class="pane-head"><span class="pane-title"><span class="focus-dot"></span>notes.md</span><span>morg-mode</span></div>'
          + '<div class="pane-body">' + code2 + '</div></div>'
          + (bottomFlex > 0.02 ? (
            '<div class="pane' + (active===2?' active':'') + '" style="flex:' + (bottomFlex*0.85).toFixed(3) + ';opacity:' + Math.min(1, bottomFlex*1.5).toFixed(2) + '">'
            + '<div class="pane-head"><span class="pane-title"><span class="focus-dot"></span>*Messages*</span><span>log</span></div>'
            + '<div class="pane-body">' + code3 + '</div></div>'
          ) : '')
          + '</div>'
        ) : '')
        + h + '</div>' + prog(t / d);
    }
  },

  'buffers-groups': {
    duration: 5.6,
    render(t, d) {
      const showBufSwitch = t >= 0.45 && t < 1.9;
      const swappedBuf = t >= 1.9 && t < 3.6;
      const showGrpSwitch = t >= 2.6 && t < 3.85;
      const inWriting = t >= 3.85;

      let h = '';
      if (t < 1.85) h = hud(['C-x', 'b'], 'Switch buffer inside this group', t > 0.4 && t < 0.85);
      else if (t < 2.55) h = hud(['RET'], 'Same pane, new buffer', t > 1.85 && t < 2.2);
      else if (t < 3.8) h = hud(['C-x', 'C-g', 'g'], 'Switch group (whole task workspace)', t > 2.6 && t < 3.05);
      else h = hud(['C-x', 'C-g', 'n'], 'Groups isolate buffers & window layouts', t > 4.2 && t < 4.7);

      const grp = inWriting ? 'writing' : 'engineering';
      const pillCls = inWriting ? 'green' : 'blue';

      let panes = '';
      if (!inWriting) {
        const title = swappedBuf ? 'router.ex' : 'editor.scm';
        const mode = swappedBuf ? 'elixir-mode' : 'scheme-mode';
        const body = swappedBuf
          ? '<div><span class="ln">1</span><span class="kw">defmodule</span> <span class="fn">Compos.Ui.Router</span> <span class="kw">do</span></div><div><span class="ln">2</span>  forward <span class="str">"/local-file"</span>, LocalFile</div><div><span class="ln">3</span>  live <span class="str">"/"</span>, EditorLive</div><div><span class="ln">4</span><span class="kw">end</span></div>'
          : '<div><span class="ln">1</span><span class="kw">(define</span> (<span class="fn">key-dispatch!</span> key)</div><div><span class="ln">2</span>  (route-to-surface key))</div><div><span class="ln">3</span><span class="cm">;; Buffers stay open even when hidden</span></div>';
        panes = '<div class="pane active" style="flex:1.1"><div class="pane-head"><span class="pane-title"><span class="focus-dot"></span>' + title + '</span><span>' + mode + '</span></div><div class="pane-body">' + body + '</div></div>'
          + '<div class="pane" style="flex:0.85"><div class="pane-head"><span class="pane-title"><span class="focus-dot"></span>*engineering chat*</span><span>chat</span></div><div class="pane-body prose"><div class="chat-bot">Keeping 4 buffers in <b>engineering</b>.</div></div></div>';
      } else {
        panes = '<div class="pane active" style="flex:1.25"><div class="pane-head"><span class="pane-title"><span class="focus-dot"></span>essay.md</span><span>morg-mode · preview</span></div><div class="pane-body prose"><div style="font-family:var(--serif);font-size:16px;font-weight:700;margin-bottom:6px;">Why Groups Matter</div><div style="color:#c8c5bd">Every task gets its own buffers, panes, and agent chat. Switch back anytime — your layout is preserved intact.</div></div></div>'
          + '<div class="pane" style="flex:0.75"><div class="pane-head"><span class="pane-title"><span class="focus-dot"></span>outline</span><span>morg</span></div><div class="pane-body"><div class="list-row sel">1. Why Groups</div><div class="list-row">2. Flow state</div><div class="list-row">3. Switching</div></div></div>';
      }

      let ov = '';
      if (showBufSwitch) {
        const pick = t > 1.25 ? 1 : 0;
        ov = '<div class="overlay"><div class="ov-input"><span class="ov-prompt">Switch buffer:</span><span>' + (t > 0.9 ? 'rout' : '') + '<span class="caret"></span></span></div>'
          + '<div class="ov-row' + (pick===0?' sel':'') + '"><span>editor.scm</span><span class="ov-key">scheme-mode</span></div>'
          + '<div class="ov-row' + (pick===1?' sel':'') + '"><span>router.ex</span><span class="ov-key">elixir-mode</span></div>'
          + '<div class="ov-row"><span>*engineering chat*</span><span class="ov-key">chat-mode</span></div></div>';
      } else if (showGrpSwitch) {
        ov = '<div class="overlay"><div class="ov-input"><span class="ov-prompt">Switch group:</span><span>writ<span class="caret"></span></span></div>'
          + '<div class="ov-row"><span>engineering · 4 buffers</span><span class="ov-key">current</span></div>'
          + '<div class="ov-row sel"><span>writing · 2 buffers</span><span class="ov-key">RET</span></div>'
          + '<div class="ov-row"><span>onboarding · 2 buffers</span><span class="ov-key"></span></div></div>';
      }

      return topbar(grp, 'Buffers & Groups', pillCls) + '<div class="workspace">' + panes + ov + h + '</div>' + prog(t / d);
    }
  },

  'commands-mx': {
    duration: 5.6,
    render(t, d) {
      const mxOpen = t >= 0.4 && t < 2.7;
      const palOpen = t >= 3.0 && t < 4.5;
      const descOpen = t >= 4.5;
      const typed = mxOpen ? 'split'.slice(0, Math.floor(Math.max(0, (t - 0.65) * 6.5))) : '';

      let h = '';
      if (t < 2.7) h = hud(['M-x'], 'Run any command by name (keys shown too)', t > 0.35 && t < 0.8);
      else if (t < 4.45) h = hud(['s-P'], 'Command Palette: search by intent', t > 2.95 && t < 3.4);
      else h = hud(['C-h', 'k'], 'Press any key to see what it runs', t > 4.45 && t < 4.9);

      const bgPane = '<div class="pane active" style="flex:1"><div class="pane-head"><span class="pane-title"><span class="focus-dot"></span>scratch.scm</span><span>scheme-mode</span></div><div class="pane-body"><div class="cm">;; Every action in compos is a named command.</div><div class="cm">;; Forget a key? Press M-x and type a word.</div><div style="margin-top:8px"><span class="fn">(apropos</span> <span class="str">"split window"</span>)</div></div></div>';

      let ov = '';
      if (mxOpen) {
        const sel = t > 1.7 ? 1 : 0;
        ov = '<div class="overlay"><div class="ov-input"><span class="ov-prompt">M-x</span><span>' + typed + '<span class="caret"></span></span></div>'
          + '<div class="ov-row' + (sel===0?' sel':'') + '"><span>split-window-below — Split vertically</span><span class="ov-key">C-x 2</span></div>'
          + '<div class="ov-row' + (sel===1?' sel':'') + '"><span>split-window-right — Split side by side</span><span class="ov-key">C-x 3</span></div>'
          + '<div class="ov-row"><span>delete-other-windows — Keep only this pane</span><span class="ov-key">C-x 1</span></div></div>';
      } else if (palOpen) {
        ov = '<div class="overlay"><div class="ov-input"><span class="ov-prompt">Palette:</span><span>dark theme<span class="caret"></span></span></div>'
          + '<div class="ov-row sel"><span>load-theme — Switch colour theme</span><span class="ov-key">M-x</span></div>'
          + '<div class="ov-row"><span>customize — Browse editor settings</span><span class="ov-key">M-x</span></div></div>';
      } else if (descOpen) {
        ov = '<div class="overlay"><div class="ov-input"><span class="ov-prompt">C-h k →</span><span>C-x 3</span></div>'
          + '<div class="ov-row sel"><span><b>split-window-right</b> · global</span><span class="ov-key">window.scm</span></div>'
          + '<div class="ov-row"><span>Split the active window side by side.</span><span class="ov-key">M-. source</span></div></div>';
      }

      return topbar('work', 'Commands & Discovery') + '<div class="workspace">' + bgPane + ov + h + '</div>' + prog(t / d);
    }
  },

  'everyday-editing': {
    duration: 5.5,
    render(t, d) {
      const searching = t >= 0.4 && t < 2.6;
      const match2 = t >= 1.55;
      const edited = t >= 2.8 && t < 4.15;
      const undone = t >= 4.15;
      const q = searching ? 'compos'.slice(0, Math.floor(Math.max(0, (t - 0.5) * 9))) : '';

      let h = '';
      if (t < 1.5) h = hud(['C-s'], 'Incremental search as you type', t > 0.35 && t < 0.8);
      else if (t < 2.65) h = hud(['C-s'], 'Press C-s again for next match', t > 1.5 && t < 1.9);
      else if (t < 4.1) h = hud(['Edit'], 'Type to edit · C-g returns to movement', t > 2.75 && t < 3.15);
      else h = hud(['C-/'], 'Undo cleanly step by step', t > 4.1 && t < 4.6);

      const m1 = searching && q.length >= 2 ? '<span class="' + (!match2 ? 'hl-cur' : 'hl') + '">' + 'compos'.slice(0, q.length) + '</span>' + 'compos'.slice(q.length) : 'compos';
      const w2 = edited ? '<span class="hl-cur">compos-live</span>' : (searching && q.length >= 2 ? '<span class="' + (match2 ? 'hl-cur' : 'hl') + '">' + 'compos'.slice(0, q.length) + '</span>' + 'compos'.slice(q.length) : 'compos');

      const body = '<div><span class="ln">1</span>Welcome to ' + m1 + ', an editor on the BEAM.</div>'
        + '<div><span class="ln">2</span>Every buffer is live, searchable, and scriptable.</div>'
        + '<div><span class="ln">3</span></div>'
        + '<div><span class="ln">4</span>In ' + w2 + ', <span class="fn">C-s</span> finds text immediately</div>'
        + '<div><span class="ln">5</span>and <span class="fn">C-/</span> rolls any change back cleanly.</div>'
        + (undone ? '<div style="margin-top:10px;color:var(--green)">✓ Undo restored "compos"</div>' : '');

      const mb = searching ? '<div class="overlay" style="top:auto;bottom:68px;width:360px"><div class="ov-input"><span class="ov-prompt">I-search:</span><span>' + q + '<span class="caret"></span></span><span style="margin-left:auto;color:var(--dim)">' + (match2 ? '2/2' : '1/2') + '</span></div></div>' : '';

      return topbar('notes', 'Everyday Editing')
        + '<div class="workspace"><div class="pane active" style="flex:1"><div class="pane-head"><span class="pane-title"><span class="focus-dot"></span>README.md</span><span>markdown-mode</span></div><div class="pane-body">' + body + '</div></div>' + mb + h + '</div>' + prog(t / d);
    }
  },

  'code-mode': {
    duration: 5.6,
    render(t, d) {
      const showFind = t >= 0.35 && t < 1.75;
      const jumped = t >= 2.25;
      const showImenu = t >= 3.8;

      let h = '';
      if (t < 1.8) h = hud(['C-x', 'p', 'f'], 'Find any file in your project', t > 0.35 && t < 0.8);
      else if (t < 3.75) h = hud(['M-.'], 'Jump straight to definition', t > 2.2 && t < 2.65);
      else h = hud(['M-g', 'i'], 'Outline / imenu jumps by symbol', t > 3.75 && t < 4.25);

      const leftCode = '<div><span class="ln">42</span>(<span class="kw">define</span> (<span class="fn">help-guide-open!</span> topic)</div>'
        + '<div><span class="ln">43</span>  (<span class="' + (t > 1.8 && t < 2.5 ? 'hl-cur' : 'fn') + '">display-buffer-detail!</span> buf list))</div>'
        + '<div><span class="ln">44</span></div>'
        + '<div><span class="ln">45</span><span class="cm">;; M-. follows symbol to detail.scm</span></div>';

      const rightCode = '<div><span class="ln">142</span>(<span class="kw">define</span> (<span class="hl-cur">display-buffer-detail!</span> name owner)</div>'
        + '<div><span class="ln">143</span>  <span class="str">"Show NAME beside OWNER in one window"</span></div>'
        + '<div><span class="ln">144</span>  (detail--claim-window! name owner))</div>';

      let ov = '';
      if (showFind) {
        ov = '<div class="overlay"><div class="ov-input"><span class="ov-prompt">Project file:</span><span>help-g<span class="caret"></span></span></div>'
          + '<div class="ov-row sel"><span>scheme/stdlib/help-guide/help-guide.scm</span><span class="ov-key">RET</span></div>'
          + '<div class="ov-row"><span>scheme/stdlib/help/help.scm</span><span class="ov-key"></span></div></div>';
      } else if (showImenu) {
        ov = '<div class="overlay"><div class="ov-input"><span class="ov-prompt">Imenu:</span><span><span class="caret"></span></span></div>'
          + '<div class="ov-row sel"><span>display-buffer-detail!</span><span class="ov-key">fn · L142</span></div>'
          + '<div class="ov-row"><span>detail-keep!</span><span class="ov-key">fn · L224</span></div>'
          + '<div class="ov-row"><span>detail-cycle!</span><span class="ov-key">fn · L255</span></div></div>';
      }

      return topbar('compos', 'Code Navigation', 'blue')
        + '<div class="workspace">'
        + '<div class="pane' + (!jumped?' active':'') + '" style="flex:1"><div class="pane-head"><span class="pane-title"><span class="focus-dot"></span>help-guide.scm</span><span>scheme-mode</span></div><div class="pane-body">' + leftCode + '</div></div>'
        + (jumped ? '<div class="pane active" style="flex:1"><div class="pane-head"><span class="pane-title"><span class="focus-dot"></span>detail.scm</span><span>L142 · jumped</span></div><div class="pane-body">' + rightCode + '</div></div>' : '')
        + ov + h + '</div>' + prog(t / d);
    }
  },

  'writing-morg': {
    duration: 5.6,
    render(t, d) {
      const folded = t >= 0.7 && t < 1.8;
      const preview = t >= 2.25;
      const rewrite = t >= 3.95;

      let h = '';
      if (t < 2.15) h = hud(['TAB'], 'Fold & unfold Morg headings', t > 0.65 && t < 1.05);
      else if (t < 3.9) h = hud(['C-c', 'C-v'], 'Toggle clean rendered preview', t > 2.2 && t < 2.65);
      else h = hud(['M-o'], 'Ask AI inline inside your document', t > 3.9 && t < 4.35);

      let body = '';
      if (!preview) {
        body = '<div><span class="kw">#</span> Q4 Product Plan</div>'
          + '<div style="margin-top:6px"><span class="fn">## ' + (folded ? '▸' : '▾') + '</span> Launch milestones' + (folded ? ' <span class="cm">... (4 lines)</span>' : '') + '</div>'
          + (folded ? '' : '<div style="padding-left:14px;color:var(--dim)">- Ship M-? guided help<br>- Bundle looping animations<br>- Polish onboarding tour</div>')
          + '<div style="margin-top:6px"><span class="fn">## ▾</span> Open questions</div>'
          + '<div style="padding-left:14px;color:var(--dim)">- Default video loop speed</div>';
      } else {
        body = '<div style="font-family:var(--serif);font-size:17px;font-weight:700;margin-bottom:6px">Q4 Product Plan</div>'
          + '<div style="font-size:12.5px;font-weight:600;color:var(--accent);margin:6px 0 4px">Launch milestones</div>'
          + '<div style="color:#d2cfc6;font-size:11.5px">• Ship <span class="hl">M-? guided help</span> everywhere<br>• Bundle looping concept animations<br>• Pair every sheet with the help agent</div>'
          + (rewrite ? '<div class="card" style="border-color:var(--green);margin-top:10px"><span style="color:var(--green)">✦ Inline rewrite (M-o):</span> Tightened milestones into crisp action items.</div>' : '');
      }

      return topbar('writing', 'Writing & Morg', 'green')
        + '<div class="workspace"><div class="pane active" style="flex:1"><div class="pane-head"><span class="pane-title"><span class="focus-dot"></span>plan.md</span><span>' + (preview ? 'morg-mode · preview' : 'morg-mode · source') + '</span></div><div class="pane-body' + (preview ? ' prose' : '') + '">' + body + '</div></div>' + h + '</div>' + prog(t / d);
    }
  },

  'agents-chat': {
    duration: 6.0,
    render(t, d) {
      const asked = t >= 0.8;
      const replied = t >= 2.0;
      const showCard = t >= 2.85;
      const showModel = t >= 4.4;

      let h = '';
      if (t < 1.9) h = hud(['C-c', 'RET'], 'Ask your group agent from any buffer', t > 0.7 && t < 1.15);
      else if (t < 4.3) h = hud(['C-c', 'h'], 'Agent sees your buffer & embeds live cards', t > 2.8 && t < 3.25);
      else h = hud(['C-c', 'b'], 'Switch model, connector, or preset anytime', t > 4.35 && t < 4.8);

      const leftPane = '<div class="pane' + (!asked?' active':'') + '" style="flex:0.9"><div class="pane-head"><span class="pane-title"><span class="focus-dot"></span>server.ex</span><span>elixir-mode</span></div><div class="pane-body"><div><span class="ln">12</span><span class="kw">def</span> <span class="fn">handle_call</span>(:sync, _from, s)</div><div><span class="ln">13</span>  {:reply, s.items, s}</div><div><span class="ln">14</span><span class="kw">end</span></div><div style="margin-top:10px" class="cm">;; C-c RET asks about this buffer</div></div></div>';

      let chatBody = '';
      if (asked) chatBody += '<div class="chat-msg chat-user"><b>You:</b> How do I split panes and keep my chat visible?</div>';
      if (replied) chatBody += '<div class="chat-msg chat-bot"><b>compos help:</b> Press <span class="hl">C-x 3</span> (<code>split-window-right</code>), then <span class="hl">s-→</span> to glide focus.'
        + (showCard ? '<div class="card"><span style="color:var(--accent)">▶ ui/video</span> · Splitting panes (looping demo)</div>' : '')
        + '</div>';

      const rightPane = '<div class="pane' + (asked?' active':'') + '" style="flex:1.1"><div class="pane-head"><span class="pane-title"><span class="focus-dot"></span>compos help</span><span>help-chat-mode</span></div><div class="pane-body prose">' + (chatBody || '<div class="cm">Ready in this group. Press C-c RET or a in Help Guide.</div>') + '</div></div>';

      const ov = showModel ? '<div class="overlay"><div class="ov-input"><span class="ov-prompt">C-c b · Model:</span><span></span></div>'
        + '<div class="ov-row sel"><span>Claude Sonnet · antigravity</span><span class="ov-key">active</span></div>'
        + '<div class="ov-row"><span>Gemini · antigravity</span><span class="ov-key"></span></div>'
        + '<div class="ov-row"><span>Driver · fast editor tasks</span><span class="ov-key">preset</span></div></div>' : '';

      return topbar('work', 'Agents & Help Chat') + '<div class="workspace">' + leftPane + rightPane + ov + h + '</div>' + prog(t / d);
    }
  },

  'apps-lists': {
    duration: 5.6,
    render(t, d) {
      const selIdx = t < 1.1 ? 0 : (t < 2.3 ? 1 : 2);
      const filtering = t >= 2.8 && t < 4.2;
      const kept = t >= 4.2;

      let h = '';
      if (t < 2.6) h = hud(['n', 'p'], 'Move rows — detail pane updates live', (t > 1.0 && t < 1.35) || (t > 2.2 && t < 2.55));
      else if (t < 4.15) h = hud(['/'], 'Filter rows instantly · > sorts · < groups', t > 2.75 && t < 3.2);
      else h = hud(['M-RET'], 'Keep a detail · C-\` walks · q quits app', t > 4.15 && t < 4.6);

      const items = [
        { name: 'Here right now', tag: 'live', detail: 'Active buffer, mode docs, and every local key in force.' },
        { name: 'Windows & panes', tag: 'video', detail: 'Split with C-x 3 / C-x 2, glide focus with s-arrows, close with C-x 0.' },
        { name: 'Agents & chat', tag: 'video', detail: 'Ask with C-c RET, pick models with C-c b, summon compos help with a.' }
      ];
      const shown = filtering ? [items[2]] : items;
      const activeItem = filtering ? items[2] : items[selIdx];

      const listHtml = (filtering ? '<div style="font-family:var(--mono);font-size:10.5px;color:var(--accent);margin-bottom:6px">/ agent<span class="caret"></span></div>' : '')
        + shown.map((it, i) => {
            const isSel = filtering ? i === 0 : i === selIdx;
            return '<div class="list-row' + (isSel ? ' sel' : '') + '"><span>' + it.name + '</span><span class="badge ' + (it.tag==='live'?'ok':'warn') + '">' + it.tag + '</span></div>';
          }).join('');

      const detailHtml = '<div style="font-family:var(--serif);font-size:15px;font-weight:700;margin-bottom:4px">' + activeItem.name + (kept ? ' <span class="badge ok">kept</span>' : '') + '</div>'
        + '<div style="color:#c8c5bd;font-size:11.5px;margin-bottom:8px">' + activeItem.detail + '</div>'
        + '<div style="display:flex;gap:6px;flex-wrap:wrap">'
        + '<span class="badge warn">a Ask guide</span><span class="badge">t Tutorial</span><span class="badge">k Key</span></div>';

      return topbar('work', 'Apps & Lists')
        + '<div class="workspace">'
        + '<div class="pane active" style="flex:0.88"><div class="pane-head"><span class="pane-title"><span class="focus-dot"></span>*help-guide*</span><span>list</span></div><div class="pane-body prose">' + listHtml + '</div></div>'
        + '<div class="pane" style="flex:1.12;border-color:rgba(230,169,92,0.45)"><div class="pane-head"><span class="pane-title"><span class="focus-dot"></span>*help-guide:' + activeItem.name.split(' ')[0].toLowerCase() + '*</span><span>detail</span></div><div class="pane-body prose">' + detailHtml + '</div></div>'
        + h + '</div>' + prog(t / d);
    }
  }
};

window.renderAt = function(slug, t) {
  const s = SCENES[slug];
  document.getElementById('app').innerHTML = sym(s.render(t, s.duration));
};
window.SCENE_META = Object.fromEntries(Object.entries(SCENES).map(([k, v]) => [k, v.duration]));
</script>
</body>
</html>`;

// --- Minimal CDP client using Node's built-in WebSocket ---------------------
async function launchChrome() {
  const userDataDir = fs.mkdtempSync(path.join(os.tmpdir(), 'compos-help-vid-'));
  const isShell = CHROME.endsWith('chrome-headless-shell') || CHROME.endsWith('headless_shell');
  const proc = spawn(CHROME, [
    ...(isShell ? [] : ['--headless=new']),
    '--remote-debugging-port=0',
    '--no-sandbox',
    '--hide-scrollbars',
    `--window-size=${WIDTH},${HEIGHT}`,
    `--user-data-dir=${userDataDir}`,
    'about:blank',
  ], { stdio: ['ignore', 'pipe', 'pipe'] });

  const wsUrl = await new Promise((resolve, reject) => {
    let stderr = '';
    const onData = (chunk) => {
      stderr += chunk.toString();
      const m = stderr.match(/DevTools listening on (ws:\/\/[^\s]+)/);
      if (m) resolve(m[1]);
    };
    proc.stderr.on('data', onData);
    proc.on('exit', (code) => reject(new Error(`chrome exited ${code}: ${stderr}`)));
    setTimeout(() => reject(new Error('timeout waiting for chrome CDP')), 15000);
  });

  // Get first page target wsUrl
  const port = new URL(wsUrl).port;
  console.error('CDP ready:', wsUrl);
  const targets = await new Promise((resolve, reject) => {
    http.get(`http://127.0.0.1:${port}/json/list`, (res) => {
      let body = '';
      res.on('data', (c) => body += c);
      res.on('end', () => resolve(JSON.parse(body)));
    }).on('error', reject);
  });
  const pageTarget = targets.find((t) => t.type === 'page') || targets[0];
  const ws = new WebSocket(pageTarget.webSocketDebuggerUrl);
  await new Promise((resolve, reject) => {
    ws.addEventListener('open', resolve);
    ws.addEventListener('error', reject);
  });

  let nextId = 1;
  const pending = new Map();
  ws.addEventListener('message', (ev) => {
    const msg = JSON.parse(ev.data);
    if (msg.id && pending.has(msg.id)) {
      const { resolve, reject } = pending.get(msg.id);
      pending.delete(msg.id);
      if (msg.error) reject(new Error(msg.error.message));
      else resolve(msg.result);
    }
  });

  const send = (method, params = {}) => new Promise((resolve, reject) => {
    const id = nextId++;
    pending.set(id, { resolve, reject });
    ws.send(JSON.stringify({ id, method, params }));
  });

  const close = () => {
    try { ws.close(); } catch {}
    try { proc.kill('SIGTERM'); } catch {}
    try { fs.rmSync(userDataDir, { recursive: true, force: true }); } catch {}
  };

  return { send, close };
}

async function renderScene(send, slug, duration) {
  const outPath = path.join(OUT_DIR, `${slug}.webm`);
  const frames = Math.round(duration * SLOW * FPS);
  const ff = spawn(FFMPEG, [
    '-y',
    '-f', 'image2pipe',
    '-c:v', 'mjpeg',
    '-r', String(FPS),
    '-i', 'pipe:0',
    '-c:v', 'libvpx',
    '-b:v', '420k',
    '-auto-alt-ref', '0',
    outPath,
  ], { stdio: ['pipe', 'ignore', 'pipe'] });

  let ffErr = '';
  let ffCode = null;
  const ffDone = new Promise((resolve) => ff.on('exit', (code) => { ffCode = code; resolve(code); }));
  ff.stderr.on('data', (c) => ffErr += c.toString());
  ff.stdin.on('error', () => {});

  console.error('Rendering', slug, frames, 'frames...');
  for (let i = 0; i < frames; i++) {
    if (ffCode !== null) break;
    const t = (i / FPS) / SLOW;
    await send('Runtime.evaluate', { expression: `window.renderAt(${JSON.stringify(slug)}, ${t.toFixed(4)})` });
    const { data } = await send('Page.captureScreenshot', { format: 'jpeg', quality: 90, optimizeForSpeed: true });
    if (i === 0) console.error('frame 0 captured:', data.length, 'b64');
    const buf = Buffer.from(data, 'base64');
    if (!ff.stdin.write(buf)) {
      await new Promise((r) => ff.stdin.once('drain', r));
    }
  }
  ff.stdin.end();
  const code = await ffDone;
  if (code !== 0) throw new Error(`ffmpeg exited ${code}: ${ffErr}`);
  const stat = fs.statSync(outPath);
  console.log(`${slug}.webm  ${frames} frames  ${(stat.size / 1024).toFixed(1)} KB`);
}

async function main() {
  fs.mkdirSync(OUT_DIR, { recursive: true });
  const { send, close } = await launchChrome();
  try {
    await send('Page.enable');
    await send('Emulation.setDeviceMetricsOverride', {
      width: WIDTH, height: HEIGHT, deviceScaleFactor: 1.5, mobile: false,
    });
    const htmlPath = path.join(os.tmpdir(), 'compos-help-stage.html');
    fs.writeFileSync(htmlPath, STAGE_HTML);
    await send('Page.navigate', { url: 'file://' + htmlPath });
    await new Promise((r) => setTimeout(r, 300));
    const metaRes = await send('Runtime.evaluate', { expression: 'JSON.stringify(window.SCENE_META)', returnByValue: true });
    const meta = JSON.parse(metaRes.result.value);
    const wanted = process.argv.slice(2);
    const slugs = wanted.length ? wanted : Object.keys(meta);
    for (const slug of slugs) {
      if (!meta[slug]) throw new Error(`Unknown scene: ${slug}`);
      await renderScene(send, slug, meta[slug]);
    }
    try { fs.unlinkSync(htmlPath); } catch {}
  } finally {
    close();
  }
}

main().catch((e) => { console.error(e); process.exit(1); });
