defmodule Compos.Ui.AppMenuTest do
  @moduledoc """
  Clicking the top-left compos wordmark opens a dropdown menu with Buffers,
  Chats, and Layouts submenus. Actions run in Scheme and close the menu;
  clicking the backdrop or pressing Escape dismisses it.
  """

  use ExUnit.Case

  import Phoenix.ConnTest
  import Phoenix.LiveViewTest

  alias Compos.Core.{Buffer, Editor, Session}

  @endpoint Compos.Ui.Endpoint

  setup do
    Editor.minibuffer_close()
    Editor.set_pending([])
    {:ok, _} = Session.eval("(test-one-window!)")
    # the logo holds the whole tree only with the menu bar off: on, the bar
    # holds those menus and the logo keeps setup and the tutorial
    {:ok, _} = Session.eval("(set! menu-bar-mode #f)")
    on_exit(fn -> Session.eval("(set! menu-bar-mode #t)") end)
    {:ok, conn: build_conn()}
  end

  test "clicking the wordmark toggles the menu with Buffers, Chats, and Layouts", %{conn: conn} do
    {:ok, view, _html} = mount_frame!(conn)

    refute has_element?(view, "#compos-app-menu")

    view |> element(".echo-bar .ml-wordmark") |> render_click()

    assert has_element?(view, "#compos-app-menu")
    assert has_element?(view, ".app-menu-branch[data-menu-id='buffers']")
    assert has_element?(view, ".app-menu-branch[data-menu-id='chats']")
    assert has_element?(view, ".app-menu-branch[data-menu-id='layouts']")
    refute has_element?(view, ".app-menu-branch[data-menu-id='groups']")

    # clicking backdrop closes it
    view |> element(".app-menu-backdrop") |> render_click()
    refute has_element?(view, "#compos-app-menu")
  end

  test "Escape closes the open menu without passing through", %{conn: conn} do
    {:ok, view, _html} = mount_frame!(conn)

    view |> element(".echo-bar .ml-wordmark") |> render_click()
    assert has_element?(view, "#compos-app-menu")

    render_hook(view, "key", %{"k" => "Escape"})
    refute has_element?(view, "#compos-app-menu")
  end

  test "clicking a buffer item switches to that buffer and closes the menu", %{conn: conn} do
    b1 = "*app-menu-a-#{System.unique_integer([:positive])}*"
    b2 = "*app-menu-b-#{System.unique_integer([:positive])}*"
    {:ok, _} = Compos.Core.create_buffer(b1)
    {:ok, _} = Compos.Core.create_buffer(b2)
    Buffer.append(b1, "alpha\n", source: :editor)
    Buffer.append(b2, "beta\n", source: :editor)

    {:ok, raw_g} = Session.eval(~s{(let ((g (group-record-create! "zz-ui-menu"))) (buffer-add-group! "#{b1}" g) (buffer-add-group! "#{b2}" g) (switch-to-group! g) (switch-to-buffer! "#{b1}") g)})
    g = Jason.decode!(raw_g)

    on_exit(fn ->
      Compos.Core.kill_buffer(b1)
      Compos.Core.kill_buffer(b2)
      Session.eval(~s{(ignore-errors (lambda () (group-record-delete! "#{g}")))})
    end)

    {:ok, view, _html} = mount_frame!(conn)
    view |> element(".echo-bar .ml-wordmark") |> render_click()

    selector = ~s(.app-menu-item[phx-value-id="buf:#{b2}"])
    assert has_element?(view, selector)

    view |> element(selector) |> render_click()

    refute has_element?(view, "#compos-app-menu")
    {:ok, active} = Session.eval("(window-buffer (active-window))")
    assert Jason.decode!(active) == b2
  end

  test "clicking a layout item switches layout and closes the menu", %{conn: conn} do
    b1 = "*app-menu-lay-#{System.unique_integer([:positive])}*"
    {:ok, _} = Compos.Core.create_buffer(b1)
    {:ok, raw_g} = Session.eval(~s{(let ((g (group-record-create! "zz-ui-layout"))) (buffer-add-group! "#{b1}" g) (switch-to-group! g) (switch-to-buffer! "#{b1}") (panes-choose-layout! 'single) g)})
    g = Jason.decode!(raw_g)

    on_exit(fn ->
      Compos.Core.kill_buffer(b1)
      Session.eval(~s{(ignore-errors (lambda () (group-record-delete! "#{g}")))})
    end)

    {:ok, view, _html} = mount_frame!(conn)
    view |> element(".echo-bar .ml-wordmark") |> render_click()

    view |> element(~s(.app-menu-item[phx-value-id="layout:halves"])) |> render_click()

    refute has_element?(view, "#compos-app-menu")
    {:ok, lay} = Session.eval("(symbol->string (panes-current-layout))")
    assert Jason.decode!(lay) == "halves"
  end

  defp mount_frame!(conn) do
    {:ok, raw} = Session.eval("(selected-frame)")
    conn |> put_connect_params(%{"frame" => Jason.decode!(raw)}) |> live("/")
  end
end
