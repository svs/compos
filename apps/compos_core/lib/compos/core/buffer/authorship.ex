defmodule Compos.Core.Buffer.Authorship do
  @moduledoc """
  Who wrote which bytes. An actor is resolved from the source of an edit, a
  span names the changeset that wrote its bytes, and an origin holds the
  actor of that changeset. The edit log is the journal of recent edits.
  """

  import Compos.Core.Buffer.Markers, only: [adjust_delete: 3, adjust_insert: 3]

  alias Compos.Core.Buffer.Policy

  def resolve_spans(spans, origins) do
    spans
    |> Enum.map(fn {s, e, id} ->
      case origins[id] do
        %{actor: actor} -> {s, e, actor_label(actor) || "unknown"}
        _ -> {s, e, "unknown"}
      end
    end)
    |> merge_spans()
  end

  def map_through(log, current, v, byte) do
    since = log |> Enum.take_while(fn {ver, _, _, _, _} -> ver > v end) |> Enum.reverse()

    cond do
      v > current or byte < 0 ->
        :error

      Enum.map(since, &elem(&1, 0)) != Enum.to_list((v + 1)..current//1) ->
        :error

      true ->
        {:ok,
         Enum.reduce(since, byte, fn {_, _, pos, ins, del}, p ->
           p |> adjust_delete(pos, del) |> adjust_insert(pos, ins)
         end)}
    end
  end

  # The durable actor is structured. actor_label/1 preserves the old author
  # spans and edit-log API until callers migrate.
  def resolve_actor(%{} = actor, src) do
    actor
    |> Map.put_new(:source, inspect(src))
    |> Map.put_new(:assurance, "explicit")
  end

  def resolve_actor(:none, src) do
    %{
      id: "system:materialization",
      kind: "system",
      display_name: "materialization",
      assurance: "system",
      source: inspect(src),
      stamp: false
    }
  end

  def resolve_actor(nil, :user), do: local_actor("user:local", "user", "user", :user)
  def resolve_actor(nil, :editor), do: local_actor("system:editor", "system", "editor", :editor)

  def resolve_actor(nil, :process),
    do: local_actor("process:local", "process", "process", :process)

  def resolve_actor(nil, {:agent, slug}) do
    local_actor("agent:" <> slug, "agent", "agent:" <> slug, {:agent, slug})
    |> Map.put(:run_id, slug)
  end

  def resolve_actor(nil, src) do
    local_actor("unknown:" <> inspect(src), "unknown", inspect(src), src)
    |> Map.put(:assurance, "unverified")
  end

  def resolve_actor(author, src) do
    label = to_string(author)

    kind =
      cond do
        String.starts_with?(label, "agent:") -> "agent"
        String.starts_with?(label, "mode:") -> "mode"
        String.starts_with?(label, "process:") -> "process"
        String.starts_with?(label, "user:") -> "user"
        true -> "legacy"
      end

    id = if kind == "legacy", do: "legacy:" <> label, else: label

    local_actor(id, kind, label, src)
    |> Map.put(:assurance, "legacy")
  end

  def local_actor(id, kind, display_name, source) do
    %{
      id: id,
      kind: kind,
      display_name: display_name,
      authority: "local",
      assurance: "local",
      session_id: nil,
      source: inspect(source)
    }
  end

  def actor_label(%{stamp: false}), do: nil
  def actor_label(%{display_name: display_name}), do: display_name

  # Byte spans become line rows: each span is cut at the newlines it crosses,
  # and the pieces are summed per line and per actor. A line the agent only
  # renamed one word in still names the human who wrote the rest, with the
  # byte counts that say who owns most of it.
  def line_rows(_text, [], _origins), do: []

  def line_rows(text, spans, origins) do
    starts = line_start_index(text)
    size = Kernel.byte_size(text)

    spans
    |> Enum.flat_map(fn {s, e, id} ->
      span_line_bytes(starts, size, s, e, label_for(origins, id))
    end)
    |> Enum.reduce(%{}, fn {line, author, bytes}, acc ->
      Map.update(acc, {line, author}, bytes, &(&1 + bytes))
    end)
    |> Enum.map(fn {{line, author}, bytes} -> {line, author, bytes} end)
    |> Enum.sort_by(fn {line, author, bytes} -> {line, -bytes, author} end)
  end

  defp label_for(origins, id) do
    case origins[id] do
      %{actor: actor} -> actor_label(actor) || "unknown"
      _ -> "unknown"
    end
  end

  defp line_start_index(text),
    do: List.to_tuple([0 | Enum.map(:binary.matches(text, "\n"), fn {at, _} -> at + 1 end)])

  defp span_line_bytes(starts, size, s, e, author) do
    first = line_at_pos(starts, s)
    last = line_at_pos(starts, max(e - 1, s))

    for line <- first..last do
      from = max(s, elem(starts, line - 1))
      to = min(e, line_end(starts, size, line))
      {line, author, max(to - from, 0)}
    end
    |> Enum.reject(fn {_, _, bytes} -> bytes == 0 end)
  end

  defp line_end(starts, size, line) do
    if line < tuple_size(starts), do: elem(starts, line) - 1, else: size
  end

  # 1-based line for a byte offset, by binary search over the line starts
  defp line_at_pos(starts, pos), do: line_at_pos(starts, pos, 0, tuple_size(starts) - 1)

  defp line_at_pos(_starts, _pos, low, high) when low >= high, do: low + 1

  defp line_at_pos(starts, pos, low, high) do
    mid = div(low + high + 1, 2)

    if elem(starts, mid) <= pos,
      do: line_at_pos(starts, pos, mid, high),
      else: line_at_pos(starts, pos, low, mid - 1)
  end

  # The fold keeps one span per changeset. Two runs by one actor stay apart
  # there, because they are different work; the label view merges them,
  # because they read the same.

  # An origin outlives its bytes only until the next checkpoint. Undo used to
  # restore an old span wholesale, so the snapshot stack held a claim on its
  # origin. It no longer does: an undo stamps what it restores with the actor
  # that asked for it, so only the live spans keep their origins.
  def prune_origins(state) do
    live =
      state.authors
      |> Enum.map(fn {_, _, id} -> id end)
      |> MapSet.new()

    %{state | origins: Map.take(state.origins, MapSet.to_list(live))}
  end

  # a span that contains the insertion point splits — the inserted text
  # must not inherit the surrounding span's author
  def stamp_insert(authors, pos, len, author) do
    spans =
      Enum.flat_map(authors, fn {s, e, a} ->
        cond do
          e <= pos -> [{s, e, a}]
          s >= pos -> [{s + len, e + len, a}]
          true -> [{s, pos, a}, {pos + len, e + len, a}]
        end
      end)

    spans = if author, do: [{pos, pos + len, author} | spans], else: spans
    spans |> Enum.sort() |> merge_spans()
  end

  def stamp_delete(authors, pos, len) do
    authors
    |> Enum.map(fn {s, e, a} -> {adjust_delete(s, pos, len), adjust_delete(e, pos, len), a} end)
    |> Enum.reject(fn {s, e, _} -> s >= e end)
    |> merge_spans()
  end

  defp merge_spans([{s1, e1, a}, {s2, e2, a} | rest]) when e1 == s2,
    do: merge_spans([{s1, e2, a} | rest])

  defp merge_spans([span | rest]), do: [span | merge_spans(rest)]
  defp merge_spans([]), do: []

  # trim lazily at 2x the cap: amortizes the O(limit) Enum.take so a burst of
  # keystrokes does not rebuild a 500-cons list on every edit
  def log_edit(state, author, pos, ins, del) do
    log = [{state.version, author, pos, ins, del} | state.edit_log]
    len = state.edit_log_len + 1
    limit = Policy.edit_log_limit()

    if len > limit * 2,
      do: %{state | edit_log: Enum.take(log, limit), edit_log_len: limit},
      else: %{state | edit_log: log, edit_log_len: len}
  end

  # What a span's id resolves to. The log holds the same actor, so this is a
  # cache that keeps `authors/1` off the log, and the only copy for a buffer
  # whose recording is off.
  def origin(actor), do: %{actor: actor, at: now_ms()}

  defp now_ms, do: System.system_time(:millisecond)

  # `author: :none` (desktop restore) adjusts the spans and stamps nothing.
  def stamp_id(actor, changeset), do: if(Map.get(actor, :stamp, true), do: changeset, else: nil)
end
