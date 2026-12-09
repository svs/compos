defmodule Compos.Ui.KeySpecTest do
  @moduledoc """
  The client key encoder, run as the code it is. The test cuts `baseKey` and
  `keySpec` out of `app.js` and runs them under node with synthetic key events.
  Every motion, editing, and claimed Cmd key travels to KeyDispatch on the BEAM;
  unclaimed Cmd chords stay with the browser.
  """

  use ExUnit.Case, async: true

  @app_js Path.expand("../../../priv/static/app.js", __DIR__)
  @cmd_keys "<left> <right> <up> <down> a i p [ ] + = - 0 _ ) RET"

  defp encoder_script do
    src = File.read!(@app_js)
    [_, rest] = String.split(src, "const NAMED = {", parts: 2)
    [body, _] = String.split(rest, "const WHICH_KEY_MODIFIERS", parts: 2)
    "const NAMED = {" <> body
  end

  defp run(cases) do
    script = """
    #{encoder_script()}
    const cases = #{Jason.encode!(cases)};
    const out = cases.map((c) => {
      globalThis.document = {
        getElementById: (id) =>
          id === "editor" ? { dataset: { cmdKeys: c.cmdKeys ?? "#{@cmd_keys}" } } : null
      };
      const e = Object.assign(
        { key: "", code: "", ctrlKey: false, altKey: false, shiftKey: false, metaKey: false },
        c.event
      );
      return { spec: keySpec(e) };
    });
    process.stdout.write(JSON.stringify(out));
    """

    path =
      Path.join(
        System.tmp_dir!(),
        "compos-key-spec-\#{System.unique_integer([:positive])}.js"
      )

    File.write!(path, script)

    try do
      {out, 0} = System.cmd("node", [path], stderr_to_stdout: true)
      Jason.decode!(out)
    after
      File.rm(path)
    end
  end

  defp event(key, code, mods \\ []) do
    Map.merge(%{key: key, code: code}, Map.new(mods, &{&1, true}))
  end

  describe "motion, editing, and Cmd keys travel as keySpecs" do
    test "arrows, Shift-arrows, Page keys, Enter, Backspace, and printables encode for BEAM" do
      results =
        run([
          %{event: event("ArrowUp", "ArrowUp")},
          %{event: event("ArrowDown", "ArrowDown")},
          %{event: event("ArrowLeft", "ArrowLeft")},
          %{event: event("ArrowRight", "ArrowRight")},
          %{event: event("ArrowLeft", "ArrowLeft", [:shiftKey])},
          %{event: event("PageDown", "PageDown")},
          %{event: event("PageUp", "PageUp")},
          %{event: event("Enter", "Enter")},
          %{event: event("Backspace", "Backspace")},
          %{event: event("a", "KeyA")}
        ])

      assert Enum.map(results, & &1["spec"]) == [
               "<up>",
               "<down>",
               "<left>",
               "<right>",
               "S-<left>",
               "<next>",
               "<prior>",
               "RET",
               "DEL",
               "a"
             ]
    end

    test "Cmd-arrows and Cmd-Shift-arrows encode as s- and s-S- chords" do
      results =
        run([
          %{event: event("ArrowLeft", "ArrowLeft", [:metaKey])},
          %{event: event("ArrowRight", "ArrowRight", [:metaKey])},
          %{event: event("ArrowUp", "ArrowUp", [:metaKey])},
          %{event: event("ArrowDown", "ArrowDown", [:metaKey])},
          %{event: event("ArrowLeft", "ArrowLeft", [:metaKey, :shiftKey])},
          %{event: event("ArrowRight", "ArrowRight", [:metaKey, :shiftKey])}
        ])

      assert Enum.map(results, & &1["spec"]) == [
               "s-<left>",
               "s-<right>",
               "s-<up>",
               "s-<down>",
               "s-S-<left>",
               "s-S-<right>"
             ]
    end
  end

  describe "the Cmd claim" do
    test "Cmd-Enter travels as s-RET" do
      [ret] = run([%{event: event("Enter", "Enter", [:metaKey])}])
      assert ret["spec"] == "s-RET"
    end

    test "Cmd-Shift-= reads its character from the physical key" do
      [plus] = run([%{event: event("=", "Equal", [:metaKey, :shiftKey])}])
      assert plus["spec"] == "s-+"
    end

    test "a Cmd chord the editor does not claim stays with the browser" do
      [c, v] =
        run([
          %{event: event("c", "KeyC", [:metaKey])},
          %{event: event("v", "KeyV", [:metaKey])}
        ])

      assert c["spec"] == nil
      assert v["spec"] == nil
    end

    test "the published cmd-keys alone decide: a bound key travels, an unbound one stays" do
      [bound, unbound] =
        run([
          %{event: event("o", "KeyO", [:metaKey]), cmdKeys: "o"},
          %{event: event("ArrowUp", "ArrowUp", [:metaKey]), cmdKeys: "o"}
        ])

      assert bound["spec"] == "s-o"
      assert unbound["spec"] == nil
    end
  end

  describe "macOS Option chords and dead keys" do
    test "Option-Shift-. (M->), Option-Shift-, (M-<), and Option-Shift-/ (M-?) recover from e.code even on Dead/229" do
      results =
        run([
          %{event: Map.merge(event("Dead", "Period", [:altKey, :shiftKey]), %{keyCode: 229})},
          %{event: event("á", "KeyA")},
          %{event: event("¯", "Comma", [:altKey, :shiftKey])},
          %{event: event("¿", "Slash", [:altKey, :shiftKey])},
          %{event: event("˘", "Period", [:altKey, :shiftKey])}
        ])

      assert Enum.map(results, & &1["spec"]) == ["M->", "a", "M-<", "M-?", "M->"]
    end
  end
end
