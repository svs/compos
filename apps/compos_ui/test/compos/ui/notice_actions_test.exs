defmodule Compos.Ui.NoticeActionsTest do
  @moduledoc """
  A question in the corner is answered from there: a button for each option
  and one for other words, each opening the answer prompt.
  """

  use ExUnit.Case

  import Phoenix.ConnTest
  import Phoenix.LiveViewTest

  alias Compos.Core.{Editor, Session}

  @endpoint Compos.Ui.Endpoint

  setup do
    Editor.minibuffer_close()
    Editor.set_pending([])
    {:ok, _} = Session.eval("(test-one-window!)")
    {:ok, _} = Session.eval(~s[(define zz-notice-group (group-record-create! "zz-notice"))])

    on_exit(fn ->
      Editor.minibuffer_close()
      Session.eval("(begin (run-command \"notifications-clear\") (group-record-delete! zz-notice-group))")
    end)

    {:ok, conn: build_conn()}
  end

  test "a button on the notice types the option, and RET answers the question", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/")

    {:ok, id} =
      Session.eval(~s[(questions-ask! "zz ship it?"
                        (list 'group zz-notice-group 'chat "chat:zz:1" 'by "agent:zz"
                              'options '(("Ship" "It goes out.") ("Wait" "Nothing goes."))))])

    assert eventually(fn -> has_element?(view, ".notice-action", "Wait") end)
    assert has_element?(view, ".notice-action", "Ship")
    assert has_element?(view, ".notice-action", "Answer")

    view |> element(".notice-action", "Wait") |> render_click()
    assert {:ok, ~s("Wait")} = Session.eval("(minibuffer-input)")
    assert has_element?(view, ".notice"), "the notice stays until the answer is sent"

    view |> element("#editor") |> render_hook("key", %{"k" => "RET"})
    assert eventually(fn -> Session.eval("(plist-get (questions-get #{id}) 'answer)") == {:ok, ~s("Wait")} end)
    assert eventually(fn -> not has_element?(view, ".notice-action") end)
  end

  test "a question folds to one line, unfolds, and hides while the bell keeps it", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/")

    {:ok, _} =
      Session.eval(~s[(questions-ask! "zz fold it?"
                        (list 'group zz-notice-group 'chat "chat:zz:2" 'by "agent:zz"
                              'options '(("Yes" "It folds."))))])

    assert eventually(fn -> has_element?(view, ".notice", "zz fold it?") end)
    refute has_element?(view, ".notice.folded")

    view |> element(".notice-fold") |> render_click()
    assert eventually(fn -> has_element?(view, ".notice.folded", "zz fold it?") end)

    view |> element(".notice.folded") |> render_click()
    assert eventually(fn -> not has_element?(view, ".notice.folded") end)
    assert has_element?(view, ".notice", "zz fold it?"), "a click on the folded line only unfolds it"

    {:ok, open} = Session.eval("(length *notifications-open*)")
    view |> element(".notice-hide") |> render_click()
    assert eventually(fn -> not has_element?(view, ".notice") end)
    assert {:ok, ^open} = Session.eval("(length *notifications-open*)")
  end

  defp eventually(fun, tries \\ 60) do
    cond do
      fun.() -> true
      tries == 0 -> false
      true -> Process.sleep(50) && eventually(fun, tries - 1)
    end
  end
end
