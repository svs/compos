defmodule Compos.MinibufferHistoryTest do
  @moduledoc "Vertico-style: previously chosen candidates lead the list."

  use Compos.Case

  alias Compos.Core.{Editor}

  setup do
    Editor.minibuffer_close()
    Editor.set_pending([])
    Compos.TestHelpers.one_window!()
    {:ok, _} = Compos.Core.Session.eval("(set-frame-local! 'phone #f)")
    Editor.set_window_buffer("hist-#{System.unique_integer([:positive])}")

    on_exit(fn ->
      Editor.minibuffer_close()
      Compos.Core.Session.eval("(set-frame-local! 'phone #f)")
    end)

    :ok
  end

  test "M-x orders by last used" do
    # run an obscure command via M-x
    press(["M-x"])
    type("transpose-chars")
    press(["RET"])

    # reopen: it leads the unfiltered desktop command list with no tabs
    press(["M-x"])
    mb = Editor.render_state().minibuffer
    assert mb.tabs == []
    assert mb.tabs_html == nil
    assert [%{label: "transpose-chars"} | _] = mb.candidates
    press(["C-g"])

    # run another; recency order updates
    press(["M-x"])
    type("delete-other-windows")
    press(["RET"])

    press(["M-x"])
    mb = Editor.render_state().minibuffer
    assert [%{label: "delete-other-windows"}, %{label: "transpose-chars"} | _] = mb.candidates
    press(["C-g"])
  end

  test "desktop M-x shows commands directly without Apps/Commands tabs" do
    press(["M-x"])
    mb = Editor.render_state().minibuffer
    assert mb.tabs == []
    assert mb.tabs_html == nil
    assert mb.total > 50

    type("transpose-chars")
    assert hd(Editor.render_state().minibuffer.candidates).label == "transpose-chars"
    assert Editor.render_state().minibuffer.tabs == []
    press(["C-g"])
  end

  test "mobile M-x opens on the apps; text that names no app goes on in the commands" do
    {:ok, _} = Compos.Core.Session.eval("(set-frame-local! 'phone #t)")
    tab = fn -> Enum.find(Editor.render_state().minibuffer.tabs, & &1.current).label end
    labels = fn -> Enum.map(Editor.render_state().minibuffer.candidates, & &1.label) end

    press(["M-x"])
    assert tab.() == "Apps"
    assert Enum.map(Editor.render_state().minibuffer.tabs, & &1.label) == ["Apps", "Commands"]
    refute "transpose-chars" in labels.()

    type("todo")
    assert tab.() == "Apps"
    assert "todo" in labels.()
    press(List.duplicate("DEL", 4))

    type("transpose-chars")
    assert tab.() == "Commands"
    assert hd(labels.()) == "transpose-chars"

    # an empty prompt is the launcher again
    press(List.duplicate("DEL", String.length("transpose-chars")))
    assert tab.() == "Apps"

    press(["<right>"])
    assert tab.() == "Commands"
    press(["C-g"])
  end

  test "mobile M-x text that names an app finds the commands too, below the apps" do
    {:ok, _} = Compos.Core.Session.eval("(set-frame-local! 'phone #t)")
    labels = fn -> Enum.map(Editor.render_state().minibuffer.candidates, & &1.label) end

    press(["M-x"])
    launcher = labels.()
    refute "llm-configure" in launcher

    type("llm")
    found = labels.()
    assert Enum.find(Editor.render_state().minibuffer.tabs, & &1.current).label == "Apps"
    assert hd(found) == "llm-connectors"
    assert "llm-configure" in found

    # the empty prompt is the launcher again
    press(List.duplicate("DEL", 3))
    assert labels.() == launcher
    press(["C-g"])
  end

  # A mode command takes the mode's name verbatim, and a plain sort is
  # ASCII — so "Dired" sat above every lowercase command at the top of the
  # list, ahead of anything the reader had actually used.
  test "commands sort by name, not by case" do
    names = Compos.Core.Session.command_names()

    assert names == Enum.sort_by(names, &String.downcase/1)
    assert "Dired" in names

    # and the prompt shows that order: with no history, the first candidate
    # is a real "a" command, not the one mode whose name is capitalised
    press(["M-x"])
    mb = Editor.render_state().minibuffer
    assert mb.tabs == []
    refute hd(mb.candidates).label == "Dired"
    press(["C-g"])
  end
end
