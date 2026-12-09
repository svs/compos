defmodule Compos.BufferReplaceTest do
  @moduledoc """
  Buffer.replace_range/5 — one contiguous span replacement, one undo step.

  Paredit builds every structural edit (slurp, barf, splice, wrap) on this
  primitive, so one command must equal one undo.
  """

  use Compos.Case

  alias Compos.Core.{Buffer}

  defp buffer(text) do
    name = "zz-replace-#{System.unique_integer([:positive])}"
    {:ok, _} = Compos.Core.create_buffer(name, text: text)
    on_exit(fn -> if Buffer.exists?(name), do: Compos.Core.kill_buffer(name) end)
    name
  end

  test "replace_range swaps the span" do
    buf = buffer("(foo bar) baz\n")

    assert :ok = Buffer.replace_range(buf, 5, 3, "quux", source: :editor)
    assert Buffer.text(buf) == "(foo quux) baz\n"
  end

  test "text that is not UTF-8 fails the edit and keeps the buffer" do
    buf = buffer("abc\n")

    assert {:error, :invalid_text} =
             Buffer.replace_range(buf, 0, 1, <<0xFF, 0xFE>>, source: :editor)

    assert Buffer.text(buf) == "abc\n"
  end

  test "one undo restores the text" do
    buf = buffer("(foo bar) baz\n")

    :ok = Buffer.replace_range(buf, 0, 13, "(foo bar baz)", source: :editor)
    assert Buffer.text(buf) == "(foo bar baz)\n"

    Buffer.undo(buf)
    assert Buffer.text(buf) == "(foo bar) baz\n"
  end

  test "pure insert and pure delete are still one undo step each" do
    buf = buffer("ab\n")

    :ok = Buffer.replace_range(buf, 1, 0, "XY", source: :editor)
    assert Buffer.text(buf) == "aXYb\n"

    :ok = Buffer.replace_range(buf, 1, 2, "", source: :editor)
    assert Buffer.text(buf) == "ab\n"

    Buffer.undo(buf)
    assert Buffer.text(buf) == "aXYb\n"
    Buffer.undo(buf)
    assert Buffer.text(buf) == "ab\n"
  end

  test "out of bounds fails without changing the buffer" do
    buf = buffer("abc\n")

    assert {:error, :out_of_bounds} = Buffer.replace_range(buf, 2, 10, "x", source: :editor)
    assert {:error, :out_of_bounds} = Buffer.replace_range(buf, -1, 1, "x", source: :editor)
    assert Buffer.text(buf) == "abc\n"
  end

  test "point after the span shifts by the length delta" do
    buf = buffer("(a) tail\n")
    :ok = Buffer.goto(buf, 5)

    :ok = Buffer.replace_range(buf, 1, 1, "abc", source: :editor)
    assert Buffer.text(buf) == "(abc) tail\n"
    assert Buffer.point(buf) == 7
  end

  test "read-only blocks :user, admits :editor" do
    buf = buffer("abc\n")
    :ok = Buffer.set_read_only(buf, true)

    assert {:error, :read_only} = Buffer.replace_range(buf, 0, 1, "x", source: :user)
    assert :ok = Buffer.replace_range(buf, 0, 1, "x", source: :editor)
    assert Buffer.text(buf) == "xbc\n"
  end

  test "buffer-replace-range! reaches the primitive from Scheme" do
    buf = buffer("hello world\n")

    eval!(~s{(buffer-replace-range! "#{buf}" 6 5 "scheme")})
    assert Buffer.text(buf) == "hello scheme\n"

    Buffer.undo(buf)
    assert Buffer.text(buf) == "hello world\n"
  end

  test "expected_version accepts the current version and refuses a stale one" do
    buf = buffer("alpha beta\n")
    v = Buffer.version(buf)

    assert :ok = Buffer.replace_range(buf, 0, 5, "ALPHA", source: :editor, expected_version: v)
    assert Buffer.text(buf) == "ALPHA beta\n"

    assert {:error, :conflict} =
             Buffer.replace_range(buf, 0, 5, "STALE", source: :editor, expected_version: v)

    assert Buffer.text(buf) == "ALPHA beta\n"
  end

  test "buffer-replace-range! with expected version returns #t on match and #f on conflict" do
    buf = buffer("hello world\n")
    v = Buffer.version(buf)

    assert eval!(~s{(buffer-replace-range! "#{buf}" 0 5 "hi" #{v})}) == "#t"
    assert Buffer.text(buf) == "hi world\n"

    assert eval!(~s{(buffer-replace-range! "#{buf}" 0 2 "stale" #{v})}) == "#f"
    assert Buffer.text(buf) == "hi world\n"
  end
end
