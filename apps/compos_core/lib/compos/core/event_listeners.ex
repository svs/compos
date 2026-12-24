defmodule Compos.Core.EventListeners do
  @moduledoc """
  The supervised durable event listeners: a unique registry and a
  `DynamicSupervisor` that runs one `Compos.Core.EventListener` process per
  live listener.

  Listener specs and cursors live in `Compos.Core.Events.Log` SQLite, so
  concurrent adds, updates, deliveries, and cancellations never race on a
  Scheme global or flat file. Each listener crashes and restarts on its own
  without affecting any other listener.
  """

  use Supervisor

  alias Compos.Core.{EventListener, SchemeTask}
  alias Compos.Core.Events.Log
  alias Compos.Core.SchemeOpts, as: Opts

  @registry Compos.Core.EventListenerRegistry
  @supervisor Compos.Core.EventListenerSupervisor

  @spec_fields %{
    "id" => :id,
    "topic" => :topic,
    "handler" => :handler,
    "quiet-ms" => :quiet_ms,
    "max-wait-ms" => :max_wait_ms,
    "batch" => :batch,
    "max-attempts" => :max_attempts,
    "backoff-ms" => :backoff_ms,
    "max-backoff-ms" => :max_backoff_ms,
    "timeout-ms" => :timeout_ms,
    "keep" => :keep,
    "ephemeral" => :ephemeral,
    "at" => :at,
    "since" => :since,
    "boot-id" => :boot_id,
    "data" => :data
  }

  def start_link(_opts \\ []), do: Supervisor.start_link(__MODULE__, [], name: __MODULE__)

  @impl true
  def init(_) do
    vm_boot_id()

    Supervisor.init(
      [
        {Registry, keys: :unique, name: @registry},
        {DynamicSupervisor, name: @supervisor, strategy: :one_for_one}
      ],
      strategy: :rest_for_one
    )
  end

  @doc """
  A unique identifier for this BEAM VM lifetime. Unlike `:compos_boot_id`
  (which hotload bumps for browser cache busting), this changes only on an
  actual daemon restart.
  """
  def vm_boot_id do
    case :persistent_term.get(:compos_listener_boot_id, nil) do
      nil ->
        id = "#{System.system_time(:millisecond)}-#{:erlang.unique_integer([:positive])}"
        :persistent_term.put(:compos_listener_boot_id, id)
        id

      id ->
        id
    end
  end

  @doc """
  Start the tree if the application did not: a daemon that booted before this
  module existed gets it under the lane supervisor, and the next boot starts
  it from the application.
  """
  def ensure_started do
    case Process.whereis(__MODULE__) do
      nil ->
        spec = %{id: __MODULE__, start: {__MODULE__, :start_link, [[]]}, type: :supervisor}

        case DynamicSupervisor.start_child(Compos.Core.LaneSupervisor, spec) do
          {:ok, _} -> :ok
          {:error, {:already_started, _}} -> :ok
          other -> other
        end

      _ ->
        :ok
    end
  end

  @doc "Start or update one durable supervised listener."
  def start(%{id: id, topic: topic} = spec) when is_binary(id) and is_binary(topic) do
    :ok = ensure_started()

    spec =
      if Map.get(spec, :ephemeral) == true and is_nil(Map.get(spec, :boot_id)) do
        Map.put(spec, :boot_id, vm_boot_id())
      else
        spec
      end

    # the handler runs for whoever started the listener: the caller's
    # host-held principal, stored with the spec so it survives a restart.
    # Never taken from SPEC: a spec is data a caller can write.
    spec = Map.put(spec, :principal, Compos.Core.Principal.held())

    case Log.get_listener(id) do
      nil ->
        cursor = Map.get(spec, :since) || Log.seq()
        :ok = Log.put_listener(id, spec, cursor)
        ensure_child(id, spec)

      _existing ->
        :ok = Log.update_listener_spec(id, spec)

        case EventListener.reconfigure(id, spec) do
          :ok -> :ok
          {:error, :no_listener} -> ensure_child(id, spec)
        end
    end
  end

  @doc "Delete listener ID from durable storage and stop its process."
  def stop(id) when is_binary(id) do
    Log.delete_listener(id)

    case EventListener.whereis(id) do
      nil ->
        :ok

      pid ->
        case DynamicSupervisor.terminate_child(@supervisor, pid) do
          :ok -> :ok
          {:error, :not_found} -> :ok
          other -> other
        end
    end
  end

  @doc "All durable live listener rows from SQLite."
  def list, do: Log.list_listeners()

  @doc "One durable listener row by id, or nil."
  def get(id) when is_binary(id), do: Log.get_listener(id)

  @doc "Runtime status map for listener ID, or nil when not running."
  def status(id) when is_binary(id) do
    case EventListener.status(id) do
      %{} = s -> s
      _ -> nil
    end
  end

  @doc "Attach a BEAM process monitor on TARGET (pid or SchemeTask.Ref) to listener ID."
  def watch(id, pid) when is_binary(id) and is_pid(pid) do
    case EventListener.watch(id, pid) do
      :ok -> :ok
      {:error, :no_listener} -> :ok
    end
  end

  def watch(id, %SchemeTask.Ref{id: task_id}) when is_binary(id) do
    case Registry.lookup(Compos.Core.SchemeTaskRegistry, task_id) do
      [{pid, _}] -> watch(id, pid)
      [] -> :ok
    end
  end

  def watch(_id, _other), do: :ok

  @doc "Ensure every durable listener in SQLite has a live supervised process."
  def boot_all do
    :ok = ensure_started()

    rows = Log.list_listeners()

    Enum.each(rows, fn row ->
      ensure_child(row.id, row.spec)
    end)

    length(rows)
  end

  @doc "Ids of all currently running listener processes."
  def names do
    if Process.whereis(@registry) do
      Registry.select(@registry, [{{:"$1", :_, :_}, [], [:"$1"]}]) |> Enum.sort()
    else
      []
    end
  end

  defp ensure_child(id, spec) do
    case DynamicSupervisor.start_child(@supervisor, EventListener.child_spec(id)) do
      {:ok, _pid} -> :ok
      :ignore -> :ok
      {:error, {:already_started, _pid}} -> EventListener.reconfigure(id, spec)
      {:error, reason} -> {:error, inspect(reason)}
    end
  end

  # --- Scheme primitives -----------------------------------------------------

  @doc "Scheme primitive surface for supervised durable event listeners."
  def primitives do
    %{
      {"event-listener-start!",
       "(event-listener-start! SPEC) — persist and start (or update) one supervised durable event listener. SPEC is a plist with id, topic, handler, quiet-ms, max-wait-ms, batch, max-attempts, backoff-ms, max-backoff-ms, timeout-ms, keep, ephemeral, at, since, data."} =>
        fn [spec] ->
          opts = parse_spec(spec)
          id = opts[:id]
          topic = opts[:topic]

          unless is_binary(id) and is_binary(topic) do
            raise "event-listener-start!: SPEC needs string id and topic"
          end

          case start(opts) do
            :ok -> id
            {:error, reason} -> raise "event-listener-start!: " <> to_string(reason)
          end
        end,
      {"event-listener-stop!",
       "(event-listener-stop! ID) — delete durable listener ID and stop its process."} =>
        fn [id] ->
          stop(id)
          id
        end,
      {"event-listener-list",
       "(event-listener-list) — list every live durable event listener as a plist."} =>
        fn [] ->
          Enum.map(list(), &row_to_plist/1)
        end,
      {"event-listener-get",
       "(event-listener-get ID) — return durable listener ID as a plist, or #f."} =>
        fn [id] ->
          case get(id) do
            nil -> false
            row -> row_to_plist(row)
          end
        end,
      {"event-listener-status",
       "(event-listener-status ID) — return runtime status plist of listener ID, or #f."} =>
        fn [id] ->
          case status(id) do
            %{} = s -> Compos.Core.Events.scheme(s)
            _ -> false
          end
        end,
      {"event-listener-emit!",
       "(event-listener-emit! TOPIC KIND DATA) — append an event atomically with the current listener commit, or immediately outside a listener delivery."} =>
        fn [topic, kind, data] ->
          case Process.get(:compos_listener_txn) do
            nil ->
              Log.append(topic, kind, data)

            txn ->
              Process.put(:compos_listener_txn, %{txn | emits: [{topic, kind, data} | txn.emits]})
              false
          end
        end,
      {"event-listener-watch!",
       "(event-listener-watch! ID TARGET) — monitor TARGET for listener ID. TARGET is a SchemeTask ref or a thunk whose spawned task/shell is monitored."} =>
        fn
          [id, %SchemeTask.Ref{} = ref], store ->
            {watch(id, ref) == :ok, store}

          [id, thunk], store ->
            prev = Process.get(:compos_watch_listener)
            Process.put(:compos_watch_listener, id)

            try do
              Compos.Scheme.Eval.apply_fn(thunk, [], store)
            after
              if prev == nil,
                do: Process.delete(:compos_watch_listener),
                else: Process.put(:compos_watch_listener, prev)
            end
        end,
      {"event-listener-boot!",
       "(event-listener-boot!) — ensure every persisted durable listener has a live supervised process; return the count."} =>
        fn [] ->
          boot_all()
        end
    }
  end

  defp parse_spec(spec) do
    for {key, value} <- Opts.map(spec, & &1),
        field = @spec_fields[key],
        value != false or field in [:keep, :ephemeral],
        into: %{} do
      val =
        cond do
          field in [:quiet_ms, :max_wait_ms, :batch, :max_attempts, :backoff_ms, :max_backoff_ms, :timeout_ms, :since] and
              is_number(value) ->
            trunc(value)

          field == :at and is_number(value) ->
            trunc(value)

          field in [:keep, :ephemeral] ->
            value != false and value != nil

          true ->
            value
        end

      {field, val}
    end
  end

  defp row_to_plist(row) do
    spec = EventListener.normalize(row.spec)
    base = if is_list(spec.data), do: spec.data, else: []

    base
    |> plist_put({:sym, "id"}, row.id)
    |> plist_put({:sym, "topic"}, spec.topic)
    |> plist_put({:sym, "since"}, row.cursor)
    |> plist_put({:sym, "keep"}, spec.keep)
  end

  defp plist_put(plist, key, value), do: do_plist_put(plist, key, value, [])
  defp do_plist_put([], key, value, acc), do: Enum.reverse(acc) ++ [key, value]
  defp do_plist_put([k, _v | rest], key, value, acc) when k == key, do: Enum.reverse(acc) ++ [key, value | rest]
  defp do_plist_put([k, v | rest], key, value, acc), do: do_plist_put(rest, key, value, [v, k | acc])
  defp do_plist_put([odd], key, value, acc), do: Enum.reverse([odd | acc]) ++ [key, value]
end
