defmodule Compos.Core.Buffer.Geometry do
  @moduledoc """
  Where a motion lands, and what changed between two texts. Every position
  is a byte offset, and every step is a whole grapheme or character.
  These functions hold no state and call no process.
  """

  alias Compos.Core.{Itree, Text}

  # The one contiguous replacement between two texts: skip the common prefix,
  # skip the common suffix, and what is left is the change. Both ends step back
  # to a character boundary, because the rope floors a byte offset that lands
  # inside a character and would otherwise cut one in half.
  def text_delta(same, same), do: nil

  def text_delta(old, new) do
    prefix = char_floor(old, common_prefix(old, new, 0))

    suffix =
      common_suffix(
        old,
        new,
        min(Kernel.byte_size(old) - prefix, Kernel.byte_size(new) - prefix)
      )

    suffix = suffix_floor(old, suffix)
    removed = Kernel.byte_size(old) - prefix - suffix
    inserted = binary_part(new, prefix, Kernel.byte_size(new) - prefix - suffix)
    {prefix, removed, inserted}
  end

  defp common_prefix(old, new, i) do
    limit = min(Kernel.byte_size(old), Kernel.byte_size(new))

    if i < limit and :binary.at(old, i) == :binary.at(new, i),
      do: common_prefix(old, new, i + 1),
      else: i
  end

  defp common_suffix(old, new, limit, i \\ 0)
  defp common_suffix(_old, _new, limit, i) when i >= limit, do: limit

  defp common_suffix(old, new, limit, i) do
    a = :binary.at(old, Kernel.byte_size(old) - 1 - i)
    b = :binary.at(new, Kernel.byte_size(new) - 1 - i)
    if a == b, do: common_suffix(old, new, limit, i + 1), else: i
  end

  # A UTF-8 continuation byte is 0b10xxxxxx. The prefix ends earlier and the
  # suffix starts later, so both moves widen the changed span rather than
  # cutting a character in half.
  defp continuation?(bin, i),
    do: i < Kernel.byte_size(bin) and Bitwise.band(:binary.at(bin, i), 0xC0) == 0x80

  defp char_floor(_bin, 0), do: 0
  defp char_floor(bin, i), do: if(continuation?(bin, i), do: char_floor(bin, i - 1), else: i)

  defp char_ceil(bin, i), do: if(continuation?(bin, i), do: char_ceil(bin, i + 1), else: i)

  defp suffix_floor(bin, suffix) do
    start = char_ceil(bin, Kernel.byte_size(bin) - suffix)
    Kernel.byte_size(bin) - start
  end

  # byte length of the next n graphemes — iterates instead of materializing
  # the whole rest of the buffer as a grapheme list
  def chars_len(text, pos, n) do
    rest = binary_part(text, pos, Kernel.byte_size(text) - pos)
    take_graphemes(rest, n, 0)
  end

  defp take_graphemes(_bin, 0, acc), do: acc

  defp take_graphemes(bin, n, acc) do
    case String.next_grapheme(bin) do
      nil -> acc
      {g, rest} -> take_graphemes(rest, n - 1, acc + Kernel.byte_size(g))
    end
  end

  def back_up(text, pos, n), do: Text.back_graphemes(text, pos, n)

  def apply_motion(:forward, text, pos, _), do: pos + chars_len(text, pos, 1)
  def apply_motion(:backward, text, pos, _), do: back_up(text, pos, 1)
  def apply_motion(:bob, _text, _pos, _), do: 0
  def apply_motion(:eob, text, _pos, _), do: Kernel.byte_size(text)
  def apply_motion(:bol, text, pos, _), do: text |> Text.line_bounds(pos) |> elem(0)
  def apply_motion(:eol, text, pos, _), do: text |> Text.line_bounds(pos) |> elem(1)

  def apply_motion(:next_line, text, pos, goal) do
    {bol, eol} = Text.line_bounds(text, pos)
    col = goal || String.length(binary_part(text, bol, pos - bol))

    if eol >= Kernel.byte_size(text) do
      pos
    else
      {nbol, neol} = Text.line_bounds(text, eol + 1)
      column_pos(text, nbol, neol, col)
    end
  end

  def apply_motion(:prev_line, text, pos, goal) do
    {bol, _eol} = Text.line_bounds(text, pos)
    col = goal || String.length(binary_part(text, bol, pos - bol))

    if bol == 0 do
      pos
    else
      {pbol, peol} = Text.line_bounds(text, bol - 1)
      column_pos(text, pbol, peol, col)
    end
  end

  # words: [A-Za-z0-9_] runs, Emacs-style — skip separators, then the word
  def apply_motion(:forward_word, text, pos, _) do
    len = Kernel.byte_size(text)
    pos = skip_while(text, pos, len, &(!word_byte?(&1)))
    skip_while(text, pos, len, &word_byte?/1)
  end

  def apply_motion(:backward_word, text, pos, _) do
    pos = skip_back_while(text, pos, &(!word_byte?(&1)))
    skip_back_while(text, pos, &word_byte?/1)
  end

  # the byte where grapheme column COL of the line BOL..EOL begins, or the
  # end of the line when the line is shorter
  defp column_pos(text, bol, eol, col) do
    line = binary_part(text, bol, eol - bol)

    line
    |> String.graphemes()
    |> Enum.take(col)
    |> Enum.reduce(bol, fn g, acc -> acc + Kernel.byte_size(g) end)
  end

  def snap_atomic_overlay(point, motion, state) do
    range =
      state.overlays
      |> Enum.flat_map(fn {_tag, t} -> Itree.at(t, point) end)
      |> Enum.find(fn
        {s, e, face} when is_binary(face) ->
          String.contains?(face, "img-embed") and point > s and point < e

        _ ->
          false
      end)

    case {range, motion} do
      {{s, _e, _face}, motion} when motion in [:backward, :backward_word, :prev_line] -> s
      {{_s, e, _face}, motion} when motion in [:forward, :forward_word, :next_line] -> e
      _ -> point
    end
  end

  def in_hidden?(p, hidden), do: Enum.any?(hidden, fn {s, e} -> p > s and p <= e end)

  def skip_hidden(motion, text, point, goal, hidden, orig) do
    next = apply_motion(motion, text, point, goal)

    cond do
      next == point -> orig
      in_hidden?(next, hidden) -> skip_hidden(motion, text, next, goal, hidden, orig)
      true -> next
    end
  end

  defp word_byte?(b),
    do: b in ?a..?z or b in ?A..?Z or b in ?0..?9 or b == ?_ or b > 127

  defp skip_while(_text, pos, len, _f) when pos >= len, do: pos

  defp skip_while(text, pos, len, f) do
    if f.(:binary.at(text, pos)), do: skip_while(text, pos + 1, len, f), else: pos
  end

  defp skip_back_while(_text, 0, _f), do: 0

  defp skip_back_while(text, pos, f) do
    if f.(:binary.at(text, pos - 1)), do: skip_back_while(text, pos - 1, f), else: pos
  end
end
