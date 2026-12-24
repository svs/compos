defmodule Compos.Core.Door.Audit do
  @moduledoc """
  The audit log of every verdict (docs/PERMISSIONS.md §2, Level 0 item 6):
  one canonical event per lane decision and per armed primitive call that
  is not the user's, newest kept, oldest dropped past `cap/0`.

  An event: `id`, `at` (system ms), `principal`, `lane` (\"door\" for a
  primitive call; acp, llm, chat, mcp or call for a lane call), `chat`,
  `primitive` (the primitive, or the lane call's title), `effect`, `target`,
  `args_hash`, `marks`, `verdict`, `raw`, `reason`, `source`.

  The table belongs to `Compos.Core.SchemeTables`, so it outlives a
  Session restart. Scheme has no write to it: rows come only from
  `Compos.Core.Door` and carry the host-held principal.
  """

  @table :compos_permissions_audit
  @cap 5000

  @doc "The table's name."
  def table, do: @table

  @doc "How many events the log keeps."
  def cap, do: @cap

  @doc "Record EVENT; answers its id."
  def record!(event) do
    ensure()
    id = System.unique_integer([:positive, :monotonic])
    :ets.insert(@table, {id, Map.merge(event, %{id: id, at: System.system_time(:millisecond)})})
    if :ets.info(@table, :size) > @cap, do: :ets.delete(@table, :ets.first(@table))
    id
  end

  @doc "The event ID, or nil."
  def get(id) do
    ensure()

    case :ets.lookup(@table, id) do
      [{^id, e}] -> e
      _ -> nil
    end
  end

  @doc "The newest LIMIT events, newest first; of CHAT only when it is a string."
  def recent(chat, limit) do
    ensure()
    walk(:ets.last(@table), chat, limit, [])
  end

  defp walk(_key, _chat, 0, acc), do: Enum.reverse(acc)
  defp walk(:"$end_of_table", _chat, _n, acc), do: Enum.reverse(acc)

  defp walk(key, chat, n, acc) do
    prev = :ets.prev(@table, key)

    case :ets.lookup(@table, key) do
      [{_, e}] -> if of?(e, chat), do: walk(prev, chat, n - 1, [e | acc]), else: walk(prev, chat, n, acc)
      _ -> walk(prev, chat, n, acc)
    end
  end

  defp of?(_e, nil), do: true
  defp of?(%{chat: chat}, chat), do: true
  defp of?(%{principal: {:agent, slug}}, slug), do: true
  defp of?(_, _), do: false

  @doc "Forget every event (tests)."
  def reset do
    ensure()
    :ets.delete_all_objects(@table)
    :ok
  end

  @doc "A verdict word as a Scheme symbol."
  def verdict_sym(v) when is_binary(v), do: {:sym, v}
  def verdict_sym(v) when is_atom(v), do: {:sym, Atom.to_string(v)}

  @doc "EVENT as a Scheme plist."
  def to_plist(e) do
    [
      {:sym, "id"}, e.id,
      {:sym, "at"}, e.at,
      {:sym, "principal"}, Compos.Core.Principal.to_text(e.principal),
      {:sym, "lane"}, e.lane,
      {:sym, "chat"}, e.chat || false,
      {:sym, "primitive"}, e.primitive || false,
      {:sym, "effect"}, (e.effect && Compos.Core.Door.effect_text(e.effect)) || false,
      {:sym, "target"}, e.target || false,
      {:sym, "args-hash"}, e.args_hash,
      {:sym, "marks"}, e.marks || [],
      {:sym, "verdict"}, verdict_sym(e.verdict),
      {:sym, "raw"}, verdict_sym(e.raw),
      {:sym, "reason"}, e.reason,
      {:sym, "source"}, e.source
    ]
  end

  defp ensure, do: Compos.Core.SchemeTables.ensure_table(@table)
end
