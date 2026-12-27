defmodule Compos.Ui.SelectionReportTest do
  use ExUnit.Case, async: true

  test "hidden inputSink forwards IME compositions and dictation intents without touching buffer DOM" do
    src = File.read!(Path.expand("../../../priv/static/app.js", __DIR__))
    [_, rest] = String.split(src, "this.attachInputSink = () => {", parts: 2)
    [body, _] = String.split(rest, "// Edit-menu copy and cut", parts: 2)

    script = """
    const assert = require('node:assert/strict');
    const listeners = {};
    const sink = {
      value: '',
      addEventListener: (type, fn) => { listeners[type] = fn; }
    };
    const sent = [];
    const Telem = { push: (_h, ev, payload) => sent.push([ev, payload]) };
    const activeWinId = () => 42;
    const signal = undefined;
    let deadAfterChord = false;
    const stripAccent = (s) => s.normalize('NFD').replace(/[\u0300-\u036f]/g, '') || s;
    globalThis.performance = { now: () => 1000 };
    const hook = { inputSink: sink, _chordAt: 0 };
    (function () { this.attachInputSink = () => {#{body} }).call(hook);
    hook.attachInputSink();

    // IME composition commits text via insertCompositionText and clears sink
    listeners.compositionstart({});
    sink.value = '日本';
    listeners.input({});
    assert.equal(sent.length, 0, 'input during composition waits for compositionend');
    listeners.compositionend({ data: '日本' });
    assert.equal(sink.value, '');
    assert.equal(sent.length, 1);
    assert.equal(sent[0][0], 'intent');
    assert.equal(sent[0][1].type, 'insertCompositionText');
    assert.equal(sent[0][1].text, '日本');
    assert.equal(sent[0][1].win, 42);

    // Direct input (emoji picker / dictation / dead key) sends insertText
    sink.value = '🚀';
    listeners.input({});
    assert.equal(sink.value, '');
    assert.equal(sent.length, 2);
    assert.equal(sent[1][1].type, 'insertText');
    assert.equal(sent[1][1].text, '🚀');

    // Option-chord dead key composition is suppressed
    hook._chordAt = 900;
    listeners.compositionstart({});
    listeners.compositionend({ data: '´' });
    assert.equal(sent.length, 2, 'chord-induced composition must not insert text');

    // Trailing accent after Option chord strips back to plain letter
    deadAfterChord = true;
    sink.value = 'é';
    listeners.input({});
    assert.equal(sent.length, 3);
    assert.equal(sent[2][1].text, 'e');
    """

    path = Path.join(System.tmp_dir!(), "compos-sink-#{System.unique_integer([:positive])}.js")
    File.write!(path, script)
    try do
      {output, status} = System.cmd("node", [path], stderr_to_stdout: true)
      assert status == 0, output
    after
      File.rm(path)
    end
  end

  test "syncKeyboardOwner preserves native selections in chat and terminalSelection reads terminal buffers" do
    src = File.read!(Path.expand("../../../priv/static/app.js", __DIR__))
    [_, rest] = String.split(src, "const hasNativeTextSelection = () => {", parts: 2)
    [body, _] = String.split(rest, "// a selection can live inside a same-origin preview iframe", parts: 2)

    script = """
    const assert = require('node:assert/strict');
    let focusedCount = 0;
    const sink = { focus: () => { focusedCount++; } };
    let activeEl = { tagName: 'BODY', closest: () => null };
    let editorOpen = null;
    let activeTerm = null;
    let allTerms = [];
    let currentSel = null;

    globalThis.CustomEvent = class { constructor(name, opts) { this.name = name; this.detail = opts && opts.detail; } };
    globalThis.window = {
      dispatchEvent: () => {},
      getSelection: () => currentSel
    };
    globalThis.document = {
      hasFocus: () => true,
      get activeElement() { return activeEl; },
      querySelector: (sel) => {
        if (sel.includes('mb-panel')) return editorOpen;
        if (sel === '.window.active .terminal-view') return activeTerm;
        return null;
      },
      querySelectorAll: (sel) => (sel === '.terminal-view' ? allTerms : [])
    };

    const hook = { inputSink: sink, _mouseDown: false };
    let termSelFn;
    (function () {
      const hasNativeTextSelection = () => {#{body}
      termSelFn = terminalSelection;
    }).call(hook);

    // Native selection inside chat transcript prevents inputSink.focus() from wiping it
    const chatNode = { nodeType: 3, parentElement: { closest: () => null } };
    currentSel = { isCollapsed: false, rangeCount: 1, focusNode: chatNode, anchorNode: chatNode };
    hook.syncKeyboardOwner();
    assert.equal(focusedCount, 0, 'must not focus inputSink while chat selection is active');

    // Collapsed selection allows inputSink to reclaim focus
    currentSel = { isCollapsed: true, rangeCount: 1, focusNode: chatNode, anchorNode: chatNode };
    hook.syncKeyboardOwner();
    assert.equal(focusedCount, 1, 'collapsed selection lets inputSink take focus');

    // Opening minibuffer still focuses inputSink even if a selection existed
    currentSel = { isCollapsed: false, rangeCount: 1, focusNode: chatNode, anchorNode: chatNode };
    editorOpen = {};
    hook.syncKeyboardOwner();
    assert.equal(focusedCount, 2, 'editor panel still reclaims focus');
    editorOpen = null;

    // Selection inside .buf is server-owned, so syncKeyboardOwner still focuses inputSink
    const bufNode = { nodeType: 3, parentElement: { closest: (s) => (s === '.buf' ? {} : null) } };
    currentSel = { isCollapsed: false, rangeCount: 1, focusNode: bufNode, anchorNode: bufNode };
    hook.syncKeyboardOwner();
    assert.equal(focusedCount, 3);

    // terminalSelection reads active terminal first, then falls back to any terminal with selection
    activeTerm = { __term: { hasSelection: () => true, getSelection: () => 'active-out' } };
    allTerms = [activeTerm];
    assert.equal(termSelFn(), 'active-out');
    activeTerm = null;
    allTerms = [{ __term: { hasSelection: () => true, getSelection: () => 'other-out' } }];
    assert.equal(termSelFn(), 'other-out');
    """

    path = Path.join(System.tmp_dir!(), "compos-sel-owner-#{System.unique_integer([:positive])}.js")
    File.write!(path, script)
    try do
      {output, status} = System.cmd("node", [path], stderr_to_stdout: true)
      assert status == 0, output
    after
      File.rm(path)
    end
  end

  test "Terminal.look resolves CSS var()/color-mix() colors and sets contrasting selectionForeground" do
    src = File.read!(Path.expand("../../../priv/static/app.js", __DIR__))
    [_, rest] = String.split(src, "this.resolveColor = (raw, fallback) => {", parts: 2)
    [body, _] = String.split(rest, "// The terminal is built for an engine:", parts: 2)

    script = """
    const assert = require('node:assert/strict');
    const TERMINAL_FALLBACK_FONTS = ', monospace';
    let probeColor = '';
    const probe = {
      style: {
        set color(v) { probeColor = v; },
        get color() { return probeColor; },
        cssText: ''
      },
      isConnected: true,
      remove: () => {}
    };
    const cssVars = {
      '--terminal-bg': 'var(--window-bg)',
      '--terminal-fg': 'var(--default-fg)',
      '--terminal-cursor-bg': '#f0f0f0',
      '--terminal-select-bg': 'var(--select-bg)',
      '--ansi-color-blue-fg': 'color-mix(in srgb, #8cb8f0 70%, #4f8fd6)'
    };
    const resolvedMap = {
      'var(--window-bg)': 'rgb(10, 10, 10)',
      'var(--default-fg)': 'rgb(240, 240, 240)',
      'var(--select-bg)': 'rgb(34, 59, 94)',
      'color-mix(in srgb, #8cb8f0 70%, #4f8fd6)': 'rgb(121, 172, 232)'
    };
    globalThis.document = {
      body: { appendChild: () => {} },
      createElement: () => probe
    };
    globalThis.getComputedStyle = (el) => {
      if (el === probe) return { color: resolvedMap[probeColor] || '' };
      return { getPropertyValue: (name) => cssVars[name] || '' };
    };
    const win = { appendChild: () => {} };
    const hook = {
      el: { style: {}, closest: () => win },
      zoom: () => 1
    };
    (function () { this.resolveColor = (raw, fallback) => {#{body} }).call(hook);

    const darkLook = hook.look();
    assert.equal(darkLook.theme.background, 'rgb(10, 10, 10)');
    assert.equal(darkLook.theme.selectionBackground, 'rgb(34, 59, 94)');
    assert.equal(darkLook.theme.selectionInactiveBackground, 'rgb(34, 59, 94)');
    assert.equal(darkLook.theme.selectionForeground, '#f5f5f5');
    assert.equal(darkLook.theme.blue, 'rgb(121, 172, 232)');

    // Light selection background gets dark contrasting selectionForeground
    resolvedMap['var(--select-bg)'] = 'rgb(231, 233, 241)';
    const lightLook = hook.look();
    assert.equal(lightLook.theme.selectionBackground, 'rgb(231, 233, 241)');
    assert.equal(lightLook.theme.selectionForeground, '#111111');
    """

    path = Path.join(System.tmp_dir!(), "compos-term-look-#{System.unique_integer([:positive])}.js")
    File.write!(path, script)
    try do
      {output, status} = System.cmd("node", [path], stderr_to_stdout: true)
      assert status == 0, output
    after
      File.rm(path)
    end
  end
end
