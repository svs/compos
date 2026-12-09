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

    path = Path.join(System.tmp_dir!(), "compos-sink-\#{System.unique_integer([:positive])}.js")
    File.write!(path, script)
    try do
      {output, status} = System.cmd("node", [path], stderr_to_stdout: true)
      assert status == 0, output
    after
      File.rm(path)
    end
  end
end
