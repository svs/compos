defmodule Compos.Core.Buffer.Markers do
  @moduledoc """
  How a position moves when the text around it changes: the arithmetic for
  point, mark and spans, and the buffer-locals that are markers.
  """

  #
  # A buffer-local named in "marker-locals" is a marker: a byte position the
  # buffer keeps current through every edit, exactly as it keeps point.
  # Holding a byte in a process of your own is holding a stale copy; hold the
  # local's name and read it. When a buffer carries a live history weave, the
  # same declaration can resolve through a CRDT cursor instead — the
  # arithmetic below is the lane for buffers that record nothing.

  def marker_pairs([{:sym, n}, {:sym, t} | rest]),
    do: [{n, if(t == "stay", do: :stay, else: :advance)} | marker_pairs(rest)]

  def marker_pairs(_), do: []

  def marker_type(state, local) do
    case Map.get(state.locals, "marker-locals") do
      nil -> nil
      decl -> decl |> marker_pairs() |> List.keyfind(local, 0) |> then(&(&1 && elem(&1, 1)))
    end
  end

  def put_local_state(state, local, value),
    do: %{state | locals: Map.put(state.locals, local, value)}

  def adjust_marker_locals(state, f) do
    case Map.get(state.locals, "marker-locals") do
      nil ->
        state

      decl ->
        locals =
          decl
          |> marker_pairs()
          |> Enum.reduce(state.locals, fn {name, type}, acc ->
            case Map.get(acc, name) do
              m when is_integer(m) -> Map.put(acc, name, f.(m, type))
              _ -> acc
            end
          end)

        %{state | locals: locals}
    end
  end

  def marker_insert(pos, len) do
    fn m, type ->
      cond do
        pos < m -> m + len
        pos == m and type == :advance -> m + len
        true -> m
      end
    end
  end

  def marker_delete(pos, len) do
    fn m, _type ->
      cond do
        m <= pos -> m
        m >= pos + len -> m - len
        true -> pos
      end
    end
  end

  def adjust_insert(p, pos, len) when p >= pos, do: p + len
  def adjust_insert(p, _pos, _len), do: p

  # window points don't advance over text inserted exactly at them
  # (Emacs window-point-insertion-type nil) — the buffer point does
  def adjust_insert_stay(p, pos, len) when p > pos, do: p + len
  def adjust_insert_stay(p, _pos, _len), do: p

  def adjust_delete(p, pos, len) do
    cond do
      p <= pos -> p
      p >= pos + len -> p - len
      true -> pos
    end
  end
end
