defmodule Compos.Core.Principal do
  @moduledoc """
  The host-held identity of the code a process runs: who it acts for.

  A principal lives in the BEAM process dictionary, which no Scheme
  primitive reads or writes, so Scheme cannot forge one. Elixir sets it
  where a call enters the editor and carries it to every process the call
  starts: lane jobs, Scheme tasks, debounce timers, event listeners,
  shell and task callbacks, and deferred replies.

  - `:user` — the human: a LiveView frame, a keystroke, a click.
  - `{:agent, slug}` — an agent chat: its MCP socket, its tool loop.
  - `{:system, source}` — hooks, cron, webhooks: no user grants.
    `{:system, {:policy, slug}}` is the editor's handler of one chat's
    backend events: it may answer that chat's cards by policy.
  - `:nobody` — unknown. Never defaults to `:user`.

  `with-edit-author` is an attribution label only: it sets
  `:compos_edit_author`, never the principal.

  Step 1 refuses nothing. A call that reaches a lane with no principal runs
  as `:nobody` and is counted and logged once per lane and label, so the
  gaps show before anything is enforced: `unowned/0` lists them.
  """

  require Logger

  @key :compos_principal
  @unowned :compos_principal_unowned

  @type t :: :user | {:agent, String.t()} | {:system, term()} | :nobody

  @doc "The principal of this process: `:nobody` when none is held."
  def current, do: Process.get(@key) || :nobody

  @doc "The principal this process holds, or nil when it holds none."
  def held, do: Process.get(@key)

  @doc "Whether P is a principal."
  def valid?(:user), do: true
  def valid?(:nobody), do: true
  def valid?({:agent, slug}) when is_binary(slug) and slug != "", do: true
  def valid?({:system, _source}), do: true
  def valid?(_), do: false

  @doc "Hold P in this process for the rest of its life (an entry point)."
  def put(p) do
    check!(p)
    Process.put(@key, p)
    :ok
  end

  @doc "Hold `{:agent, SLUG}` when SLUG names an agent; else hold nothing."
  def put_agent(slug) when is_binary(slug) and slug != "", do: put({:agent, slug})
  def put_agent(_slug), do: :ok

  @doc """
  Hold `{:system, {:policy, SLUG}}`: the editor's own handler of the chat
  SLUG's backend events, which answers that chat's cards by its policy
  (`Compos.Core.HumanHand`). Never an agent's own code.
  """
  def put_policy(slug) when is_binary(slug) and slug != "", do: put({:system, {:policy, slug}})
  def put_policy(_slug), do: :ok

  @doc "Run FUN holding P, and restore what this process held before."
  def with(p, fun) when is_function(fun, 0) do
    check!(p)
    prev = Process.get(@key)
    Process.put(@key, p)

    try do
      fun.()
    after
      if prev, do: Process.put(@key, prev), else: Process.delete(@key)
    end
  end

  @doc """
  The principal a spawn hands on: OPTS' `:principal` when given, else the
  one this process holds. A spawn with neither runs as `:nobody` and is
  counted by `unowned!/2` under WHERE and LABEL.
  """
  def capture(opts \\ [], where \\ nil, label \\ "") do
    case Keyword.get(opts, :principal) || held() do
      nil ->
        unowned!(where, label)
        :nobody

      p ->
        check!(p)
        p
    end
  end

  @doc "Wrap FUN/N so it runs holding P, in whatever process calls it."
  # `with` is a special form: a local call must be qualified
  def bind(p, fun) when is_function(fun, 0), do: fn -> __MODULE__.with(p, fun) end
  def bind(p, fun) when is_function(fun, 1), do: fn a -> __MODULE__.with(p, fn -> fun.(a) end) end

  @doc "The principal as Scheme shows it: user, agent:SLUG, system:SOURCE, nobody."
  def to_text(:user), do: "user"
  def to_text(:nobody), do: "nobody"
  def to_text({:agent, slug}), do: "agent:" <> slug
  def to_text({:system, {:policy, slug}}) when is_binary(slug), do: "system:policy:" <> slug
  def to_text({:system, source}) when is_binary(source), do: "system:" <> source
  def to_text({:system, source}) when is_atom(source), do: "system:" <> Atom.to_string(source)
  def to_text({:system, source}), do: "system:" <> inspect(source)

  @doc "Count a call that started with no principal; log the first of each kind."
  def unowned!(where, label) do
    key = {kind(where), label_head(label)}
    table = table()

    if :ets.update_counter(table, key, {2, 1}, {key, 0}) == 1 do
      Logger.info("unowned call: lane #{inspect(elem(key, 0))} #{elem(key, 1)} runs as :nobody")
    end

    :telemetry.execute([:compos, :principal, :unowned], %{count: 1}, %{lane: where, label: label})
    :ok
  rescue
    ArgumentError -> :ok
  end

  @doc "The unowned calls seen: [{lane_kind, label_head, count}], most first."
  def unowned do
    table()
    |> :ets.tab2list()
    |> Enum.map(fn {{kind, label}, n} -> {kind, label, n} end)
    |> Enum.sort_by(fn {_, _, n} -> -n end)
  rescue
    ArgumentError -> []
  end

  @doc "Forget the unowned calls counted so far."
  def reset_unowned do
    :ets.delete_all_objects(table())
    :ok
  rescue
    ArgumentError -> :ok
  end

  defp table do
    Compos.Core.SchemeTables.ensure_table(@unowned)
    @unowned
  end

  # the lane's kind, not its name: one row per buffer lane would be noise
  defp kind(nil), do: :none
  defp kind(key) when is_atom(key), do: key
  defp kind(key) when is_tuple(key) and tuple_size(key) > 0, do: elem(key, 0)
  defp kind(_), do: :other

  defp label_head(label) when is_binary(label),
    do: label |> String.split(" ", parts: 3) |> Enum.take(2) |> Enum.join(" ") |> String.slice(0, 60)

  defp label_head(_), do: ""

  defp check!(p) do
    if valid?(p), do: :ok, else: raise(ArgumentError, "not a principal: #{inspect(p)}")
  end
end
