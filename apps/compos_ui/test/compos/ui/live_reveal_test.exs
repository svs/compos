defmodule Compos.Ui.LiveRevealTest do
  @moduledoc """
  Construct-level and block-level live reveal in preview mode.

  Inactive Markdown syntax stays hidden and blocks render cleanly. When point
  or the active region touches a construct or multi-line block, Display reveals
  only that construct or block as editable source on the same render pass.
  """

  use ExUnit.Case

  import Phoenix.ConnTest
  import Phoenix.LiveViewTest

  @endpoint Compos.Ui.Endpoint

  alias Compos.Core.{Buffer, Editor, KeyDispatch, Session}

  setup do
    Editor.minibuffer_close()
    Editor.completion_dismiss()
    Editor.set_pending([])
    Editor.set_total_rows(40)
    {:ok, _} = Session.eval("(test-one-window!)")
    {:ok, conn: build_conn()}
  end

  defp md_buffer(text) do
    name = "zz-reveal-#{System.unique_integer([:positive])}.md"
    Editor.set_window_buffer(name)
    :ok = Buffer.append(name, text, source: :editor)
    Buffer.goto(name, 0)
    {:ok, _} = Session.eval(~s|(markdown-paint-on! "#{name}")|)
    name
  end

  defp goto(view, pos) do
    win = Editor.render_state().tree.id
    view |> element("#editor") |> render_hook("sel", %{"win" => win, "point" => pos, "mark" => nil})
  end

  defp doc(view), do: view |> render() |> LazyHTML.from_fragment()
  defp has?(view, sel), do: view |> doc() |> LazyHTML.query(sel) |> Enum.any?()
  defp texts(view, sel), do: view |> doc() |> LazyHTML.query(sel) |> Enum.map(&LazyHTML.text/1)

  test "inline construct reveals only its own markers when touched by point", %{conn: conn} do
    _buf = md_buffer("a **bold** and *ital*\n")
    {:ok, view, _} = live(conn, "/")

    # Point at byte 0 ('a'): both bold and italic markers stay hidden
    refute has?(view, ".f-md-marker-open")
    assert has?(view, ".f-md-marker")

    # Move point inside **bold** (byte 4, 'b')
    goto(view, 4)
    assert Enum.join(texts(view, ".f-md-marker-open")) == "****"
    # *ital* on the same line remains hidden
    assert Enum.join(texts(view, ".f-md-marker")) == "**"

    # Move point back out to 'and' (byte 12)
    goto(view, 12)
    refute has?(view, ".f-md-marker-open")
  end

  test "link reveals its brackets and URL and suppresses click navigation while editing", %{conn: conn} do
    _buf = md_buffer("see [home](https://x.y) now\n")
    {:ok, view, _} = live(conn, "/")

    # Point at byte 0: link is clickable and brackets/URL are hidden
    assert has?(view, "[data-href='https://x.y']")
    refute has?(view, ".f-md-marker-open")

    # Point inside link text (byte 6, 'm')
    goto(view, 6)
    refute has?(view, "[data-href='https://x.y']")
    assert Enum.join(texts(view, ".f-md-marker-open")) == "[](https://x.y)"
  end

  test "bullet item drops its CSS bullet and reveals its source marker when active", %{conn: conn} do
    _buf = md_buffer("intro\n- item\n")
    {:ok, view, _} = live(conn, "/")

    # Point on intro: bullet renders with row-li
    assert has?(view, ".line.row-li")
    refute has?(view, ".f-md-marker-open")

    # Move onto '- item' (byte 8, 'i')
    goto(view, 8)
    refute has?(view, ".line.row-li")
    assert Enum.join(texts(view, ".f-md-marker-open")) == "- "
  end

  test "image embed expands to editable markdown source when cursor enters it", %{conn: conn} do
    _buf = md_buffer("top\n![alt](https://example.com/a.png)\n")
    {:ok, view, _} = live(conn, "/")

    # Point on 'top': picture renders as <img> island
    assert has?(view, "img.img-embed")

    # Move onto the image line (byte 6)
    goto(view, 6)
    refute has?(view, "img.img-embed")
    assert has?(view, ".line.row-reveal-source")
    assert has?(view, ".cursor")
  end

  test "pipe table expands whole block to editable source on entry and collapses on exit", %{conn: conn} do
    text = "above\n| a | b |\n|---|---|\n| 1 | 2 |\nbelow\n"
    _buf = md_buffer(text)
    {:ok, view, _} = live(conn, "/")

    # Point on 'above': table renders with row-table and concealed rule row
    assert has?(view, ".line.row-table")
    assert has?(view, ".line.row-conceal")
    refute has?(view, ".line.row-reveal-source")

    # Enter first row of table (byte 8, 'a')
    goto(view, 8)
    refute has?(view, ".line.row-table")
    refute has?(view, ".line.row-conceal")
    assert length(view |> doc() |> LazyHTML.query(".line.row-reveal-source") |> Enum.to_list()) == 3

    # Step out to 'below'
    {below, _} = :binary.match(text, "below")
    goto(view, below)
    assert has?(view, ".line.row-table")
    assert has?(view, ".line.row-conceal")
    refute has?(view, ".line.row-reveal-source")
  end

  test "csv fenced block reveals concealed fences and rows together when entered", %{conn: conn} do
    text = "above\n```csv\nk,v\n1,2\n```\nbelow\n"
    _buf = md_buffer(text)
    {:ok, view, _} = live(conn, "/")

    assert has?(view, ".line.row-csv")
    assert has?(view, ".line.row-conceal")

    {body, _} = :binary.match(text, "1,2")
    goto(view, body)
    refute has?(view, ".line.row-csv")
    refute has?(view, ".line.row-conceal")
    assert length(view |> doc() |> LazyHTML.query(".line.row-reveal-source") |> Enum.to_list()) == 4
  end

  test "stepping across markdown constructs with arrow keys never hides the server cursor", %{conn: conn} do
    _buf = md_buffer("# Hi\n**bold**\n")
    {:ok, view, _} = live(conn, "/")

    for _ <- 1..12 do
      refute has?(view, ".f-md-marker.cursor")
      refute has?(view, ".line.row-conceal .cursor")
      assert has?(view, ".cursor")
      KeyDispatch.handle_key("<right>")
    end
  end
end
