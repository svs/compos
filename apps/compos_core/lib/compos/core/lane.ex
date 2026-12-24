defmodule Compos.Core.Lane do
  @moduledoc """
  Execution lanes for Scheme.

  A lane is a serial worker process. Scheme executions in one lane run in
  order; executions in different lanes run concurrently - the BEAM
  preempts them. The `:ui` lane is the Emacs main thread: keystrokes and
  minibuffer callbacks. Agent, LLM, and RPC work runs in its own lane, so
  a long tool call or MCP wait never delays a keystroke.

  Lane keys: `:ui`, `{:buffer, name}`, `{:rpc, pid}`, `{:agent, slug}` -
  any term. `for_buffer/1` gives each buffer its own `{:buffer, name}`
  lane, so a slow job in one buffer does not delay other buffers in the
  same group.

  Workers start lazily and are `:temporary`: `kill/1` (C-g on a runaway
  eval) just discards the process — the Scheme world lives in the shared
  ETS store and the buffers, so nothing is lost — and the next run gets a
  fresh worker.
  """

  require Logger

  alias Compos.Core.{Principal, SchemeHeap}

  @registry Compos.Core.LaneRegistry
  @supervisor Compos.Core.LaneSupervisor
  @jobs_table :compos_lane_jobs

  @doc "The lane key of the running worker, or nil outside a lane."
  def current, do: Process.get(:compos_scheme_lane)

  # The job runs holding the principal its caller held (Principal.capture),
  # or OPTS' :principal: a lane key names a queue, not who acts. A caller
  # with neither runs the job as :nobody, counted as unowned.
  defp owned(fun, key, label, opts) do
    principal = Principal.capture(opts, key, label)
    fn from -> Principal.with(principal, fn -> fun.(from) end) end
  end

  @doc """
  Run FUN in the lane named by KEY and return its reply. FUN receives the
  GenServer `from` of the lane call (or nil when run inline) and returns
  `{:reply, value}`, or `:noreply` after claiming the reply slot
  (eval-defer!). A call from inside the lane's current job runs inline, so
  re-entry cannot deadlock.

  LABEL names the job in telemetry and the slow-job log. A caller that
  times out logs the worker's current stack under the label, so a stuck
  lane names the job that holds it.
  """
  def run(key, fun, timeout \\ 30_000, label \\ "", opts \\ []) do
    logical_key = key
    priority = normalize_priority(Keyword.get(opts, :priority, :normal))
    fun = owned(fun, key, label, opts)

    if current() == key do
      {:reply, value} = fun.(nil)
      value
    else
      call_worker(
        whereis(key),
        key,
        logical_key,
        priority,
        make_ref(),
        fun,
        label,
        System.monotonic_time(:millisecond),
        timeout,
        20
      )
    end
  end

  defp normalize_priority(:high), do: :high
  defp normalize_priority(_), do: :normal

  defp call_worker(pid, key, owner, priority, job_id, fun, label, enqueued_at, timeout, retries) do
    try do
      GenServer.call(pid, {:run, priority, job_id, fun, label, owner, enqueued_at}, timeout)
    catch
      # The worker idled out between lookup and call: take a fresh one. The
      # replacement call keeps the same job identity and cancellation path.
      # A worker that retires on its idle timeout as the call arrives exits
      # :normal before it took the job, so a fresh worker runs it once.
      :exit, {reason, _} when reason in [:noproc, :normal] and retries > 0 ->
        Process.sleep(1)

        call_worker(
          whereis(key),
          key,
          owner,
          priority,
          job_id,
          fun,
          label,
          enqueued_at,
          timeout,
          retries - 1
        )

      # The caller deadline owns the work. Tell the serial worker to kill this
      # exact active job; a queued or already-finished job cannot match it.
      :exit, {:timeout, _} = reason ->
        {stack, running} = worker_state(pid)
        send(pid, {:cancel_job, job_id, self()})

        Logger.warning(
          "lane #{inspect(key)} owner #{inspect(owner)}: #{label} " <>
            "timed out after #{timeout}ms " <>
            "while the worker runs #{running}; worker at #{stack}"
        )

        exit(reason)
    end
  end

  defp worker_state(pid) do
    case :ets.lookup(jobs_table(), pid) do
      [{^pid, job_pid, label, t0}] ->
        {process_stack(job_pid), "#{label} (#{System.monotonic_time(:millisecond) - t0}ms in)"}

      [] ->
        {process_stack(pid), "no job"}
    end
  end

  defp process_stack(pid) do
    case Process.info(pid, :current_stacktrace) do
      {:current_stacktrace, frames} ->
        frames |> Enum.take(4) |> Enum.map_join(" < ", &Exception.format_stacktrace_entry/1)

      _ ->
        "dead worker"
    end
  end

  @doc "The running job per worker pid: {worker, job, label, started_at_ms}."
  def jobs_table do
    Compos.Core.SchemeTables.ensure_table(@jobs_table)
    @jobs_table
  end

  @doc "Run FUN in the lane without waiting; the reply is discarded. OPTS: `:principal`."
  def cast(key, fun, label \\ "", opts \\ []) do
    logical_key = key
    fun = owned(fun, key, label, opts)
    enqueued_at = System.monotonic_time(:millisecond)

    GenServer.cast(
      whereis(key),
      {:run, fun, label, logical_key, enqueued_at}
    )
  end

  @doc "Kill the lane's worker; queued work is lost, the store survives."
  def kill(key) do

    case Registry.lookup(@registry, key) do
      [{pid, _}] -> Process.exit(pid, :kill)
      [] -> :ok
    end

    :ok
  end

  @doc """
  The lane a buffer's Scheme belongs to: one serial lane per buffer.
  """
  def for_buffer(name), do: {:buffer, name}

  defp whereis(key) do
    case Registry.lookup(@registry, key) do
      [{pid, _}] ->
        pid

      [] ->
        spec = %{
          id: __MODULE__.Worker,
          start: {__MODULE__.Worker, :start_link, [key]},
          restart: :temporary
        }

        case DynamicSupervisor.start_child(@supervisor, spec) do
          {:ok, pid} -> pid
          {:error, {:already_started, pid}} -> pid
        end
    end
  end

  defmodule Worker do
    @moduledoc false
    use GenServer

    require Logger

    alias Compos.Core.SchemeHeap

    # an idle worker retires: per-connection and per-buffer lanes would
    # otherwise pile up one process each for the life of the daemon
    @idle 300_000

    def start_link(key) do
      GenServer.start_link(__MODULE__, key,
        name: {:via, Registry, {Compos.Core.LaneRegistry, key}}
      )
    end

    @impl true
    def init(key) do
      Process.flag(:trap_exit, true)
      SchemeHeap.apply_to_self()
      Process.put(:compos_scheme_lane, key)
      {:ok, new_state(key), @idle}
    end

    defp new_state(key) do
      %{
        key: key,
        active: nil,
        high: :queue.new(),
        normal: :queue.new(),
        deferred: Process.get(:compos_lane_deferred, [])
      }
    end

    # Hot-reload guard: an older running worker holds bare `key` as its state.
    defp ensure_state(%{key: _} = s), do: s
    defp ensure_state(key), do: new_state(key)

    # one slow job is one frozen lane: report every job's duration as
    # telemetry, and put the slow ones in the log by name
    @slow_ms 250

    # A queued job whose caller is already gone is skipped. A running job lives
    # in its own process so this serial worker can accept priority work, observe
    # caller death or timeout cancellation, and dispatch :high jobs before
    # queued :normal work.
    @impl true
    def handle_call(
          {:run, priority, job_id, fun, label, owner, enqueued_at},
          from,
          raw_state
        ) do
      raw_state
      |> ensure_state()
      |> enqueue(priority, {:call, from, job_id, fun, label, owner, enqueued_at})
      |> drain_incoming()
      |> maybe_dispatch()
      |> reply_state()
    end

    def handle_call({:run, job_id, fun, label, owner, enqueued_at}, from, raw_state) do
      handle_call({:run, :normal, job_id, fun, label, owner, enqueued_at}, from, raw_state)
    end

    @impl true
    def handle_cast({:run, fun, label, owner, enqueued_at}, raw_state) do
      raw_state
      |> ensure_state()
      |> enqueue(:normal, {:cast, fun, label, owner, enqueued_at})
      |> drain_incoming()
      |> maybe_dispatch()
      |> reply_state()
    end

    @impl true
    def handle_info({:lane_job_result, job_id, result}, raw_state) do
      s = ensure_state(raw_state)

      case s.active do
        %{kind: :call, job_id: ^job_id} = active ->
          Process.demonitor(active.caller_monitor, [:flush])
          Process.demonitor(active.job_monitor, [:flush])
          flush_exit(active.job)

          s =
            case result do
              {:reply, value} ->
                GenServer.reply(active.from, value)
                s

              # The fun claimed the reply slot (eval-defer!): it answers later
              # through GenServer.reply — this worker moves on at once.
              :noreply ->
                deferred = [active.from | Enum.filter(s.deferred, &pending?/1)]
                Process.put(:compos_lane_deferred, deferred)
                Map.put(s, :deferred, deferred)
            end

          s
          |> Map.put(:active, nil)
          |> drain_incoming()
          |> dispatch_next()
          |> reply_state()

        _ ->
          reply_state(s)
      end
    end

    def handle_info({:cancel_job, job_id, caller}, raw_state) do
      s = ensure_state(raw_state)

      case s.active do
        %{kind: :call, job_id: ^job_id, caller: ^caller} = active ->
          cancel_active_call(s.key, active)

          s
          |> Map.put(:active, nil)
          |> drain_incoming()
          |> dispatch_next()
          |> reply_state()

        _ ->
          s
          |> cancel_queued_call(job_id, caller)
          |> reply_state()
      end
    end

    def handle_info({:DOWN, ref, :process, pid, reason}, raw_state) do
      s = ensure_state(raw_state)

      case s.active do
        %{kind: :call, caller_monitor: ^ref, caller: ^pid} = active ->
          cancel_active_call(s.key, active)

          s
          |> Map.put(:active, nil)
          |> drain_incoming()
          |> dispatch_next()
          |> reply_state()

        %{kind: :call, job_monitor: ^ref, job: ^pid} = active ->
          Process.demonitor(active.caller_monitor, [:flush])
          flush_exit(pid)
          :ets.delete(Compos.Core.Lane.jobs_table(), self())

          GenServer.reply(
            active.from,
            {:error, job_exit_message(s.key, active.owner, active.label, reason)}
          )

          s
          |> Map.put(:active, nil)
          |> drain_incoming()
          |> dispatch_next()
          |> reply_state()

        %{kind: :cast, job_monitor: ^ref, job: ^pid} = active ->
          flush_exit(pid)

          if reason != :normal do
            :ets.delete(Compos.Core.Lane.jobs_table(), self())
            job_exit_message(s.key, active.owner, active.label, reason)
          end

          s
          |> Map.put(:active, nil)
          |> drain_incoming()
          |> dispatch_next()
          |> reply_state()

        _ ->
          reply_state(s)
      end
    end

    # A deferred caller still waits in GenServer.call, which monitors this
    # worker: retiring now would fail it with :normal. Stay while any reply
    # this worker handed to eval-resolve! is pending and its caller lives.
    def handle_info(:timeout, raw_state) do
      s = ensure_state(raw_state)

      cond do
        s.active != nil ->
          {:noreply, s}

        not :queue.is_empty(s.high) or not :queue.is_empty(s.normal) ->
          s |> drain_incoming() |> dispatch_next() |> reply_state()

        true ->
          case Enum.filter(s.deferred, &pending?/1) do
            [] ->
              {:stop, :normal, s}

            waiting ->
              Process.put(:compos_lane_deferred, waiting)
              {:noreply, Map.put(s, :deferred, waiting), @idle}
          end
      end
    end

    def handle_info(_msg, raw_state), do: raw_state |> ensure_state() |> reply_state()

    defp reply_state(%{active: nil} = s), do: {:noreply, s, @idle}
    defp reply_state(s), do: {:noreply, s}

    defp enqueue(s, :high, entry), do: Map.put(s, :high, :queue.in(entry, s.high))
    defp enqueue(s, _priority, entry), do: Map.put(s, :normal, :queue.in(entry, s.normal))

    # Pull any already-queued lane runs into the priority queues before picking
    # the next job, preserving FIFO order within each priority.
    defp drain_incoming(s) do
      receive do
        {:"$gen_call", from, {:run, priority, job_id, fun, label, owner, enqueued_at}} ->
          s
          |> enqueue(priority, {:call, from, job_id, fun, label, owner, enqueued_at})
          |> drain_incoming()

        {:"$gen_call", from, {:run, job_id, fun, label, owner, enqueued_at}} ->
          s
          |> enqueue(:normal, {:call, from, job_id, fun, label, owner, enqueued_at})
          |> drain_incoming()

        {:"$gen_cast", {:run, fun, label, owner, enqueued_at}} ->
          s
          |> enqueue(:normal, {:cast, fun, label, owner, enqueued_at})
          |> drain_incoming()
      after
        0 -> s
      end
    end

    defp maybe_dispatch(%{active: nil} = s), do: dispatch_next(s)
    defp maybe_dispatch(s), do: s

    defp dispatch_next(s) do
      case pop_next(s) do
        :empty -> s
        {entry, s} -> start_entry(s, entry)
      end
    end

    defp pop_next(s) do
      case :queue.out(s.high) do
        {{:value, entry}, high} ->
          {entry, Map.put(s, :high, high)}

        {:empty, _} ->
          case :queue.out(s.normal) do
            {{:value, entry}, normal} -> {entry, Map.put(s, :normal, normal)}
            {:empty, _} -> :empty
          end
      end
    end

    defp start_entry(s, {:call, {caller, _} = from, job_id, fun, label, owner, enqueued_at}) do
      if Process.alive?(caller) do
        backlog = :queue.len(s.high) + :queue.len(s.normal)
        active = start_call_job(s.key, job_id, caller, from, fun, label, owner, enqueued_at, backlog)
        Map.put(s, :active, active)
      else
        :telemetry.execute(
          [:compos, :lane, :skipped],
          %{queue_time: max(System.monotonic_time(:millisecond) - enqueued_at, 0)},
          %{lane: s.key, owner: owner, label: label}
        )

        dispatch_next(s)
      end
    end

    defp start_entry(s, {:cast, fun, label, owner, enqueued_at}) do
      backlog = :queue.len(s.high) + :queue.len(s.normal)
      active = start_cast_job(s.key, fun, label, owner, enqueued_at, backlog)
      Map.put(s, :active, active)
    end

    # A cast job runs in its own heap-bounded process, as a call job does.
    # The bound then kills the job, not this worker; a worker death exits
    # every caller that waits on the lane at that moment.
    defp start_cast_job(key, fun, label, owner, enqueued_at, backlog) do
      worker = self()

      {job, job_monitor} =
        :erlang.spawn_opt(
          fn ->
            Process.put(:compos_scheme_lane, key)
            timed(worker, key, owner, label, enqueued_at, backlog, fn -> guarded(fun, nil) end)
          end,
          [:link, :monitor | SchemeHeap.spawn_opts()]
        )

      %{kind: :cast, job: job, job_monitor: job_monitor, owner: owner, label: label}
    end

    defp start_call_job(key, job_id, caller, from, fun, label, owner, enqueued_at, backlog) do
      worker = self()
      caller_monitor = Process.monitor(caller)

      {job, job_monitor} =
        :erlang.spawn_opt(
          fn ->
            Process.put(:compos_scheme_lane, key)

            result =
              timed(worker, key, owner, label, enqueued_at, backlog, fn ->
                guarded(fun, from)
              end)

            send(worker, {:lane_job_result, job_id, result})
          end,
          [:link, :monitor | SchemeHeap.spawn_opts()]
        )

      %{
        kind: :call,
        job_id: job_id,
        caller: caller,
        caller_monitor: caller_monitor,
        from: from,
        job: job,
        job_monitor: job_monitor,
        owner: owner,
        label: label
      }
    end

    # The heap bound kills the job process outright, so the reason is bare
    # `:killed`. Name the limit: a caller that reads "lane job exited" cannot
    # tell a runaway from a crash. This worker cancels its own job through
    # cancel_active_call/2, so a kill that arrives here came from the bound.
    defp job_exit_message(key, owner, label, :killed) do
      message = SchemeHeap.exceeded_message(label)
      Logger.warning("lane #{inspect(key)} owner #{inspect(owner)}: #{message}")
      message
    end

    defp job_exit_message(_key, _owner, _label, reason),
      do: "lane job exited: #{inspect(reason)}"

    defp cancel_active_call(key, active) do
      Process.exit(active.job, :kill)

      receive do
        {:DOWN, ref, :process, pid, _reason}
        when ref == active.job_monitor and pid == active.job ->
          :ok
      end

      flush_exit(active.job)
      Process.demonitor(active.caller_monitor, [:flush])
      :ets.delete(Compos.Core.Lane.jobs_table(), self())

      receive do
        {:lane_job_result, id, _result} when id == active.job_id -> :ok
      after
        0 -> :ok
      end

      :telemetry.execute(
        [:compos, :lane, :cancelled],
        %{},
        %{lane: key, owner: active.owner, label: active.label}
      )

      :ok
    end

    defp cancel_queued_call(s, job_id, caller) do
      {high, removed_high} = drop_queued_call(s.high, job_id, caller)
      {normal, removed_normal} = drop_queued_call(s.normal, job_id, caller)

      for {:call, _from, _job_id, _fun, label, owner, enqueued_at} <-
            removed_high ++ removed_normal do
        :telemetry.execute(
          [:compos, :lane, :skipped],
          %{queue_time: max(System.monotonic_time(:millisecond) - enqueued_at, 0)},
          %{lane: s.key, owner: owner, label: label}
        )
      end

      s
      |> Map.put(:high, high)
      |> Map.put(:normal, normal)
    end

    defp drop_queued_call(queue, job_id, caller) do
      {removed, kept} =
        queue
        |> :queue.to_list()
        |> Enum.split_with(fn
          {:call, {^caller, _}, ^job_id, _fun, _label, _owner, _enqueued_at} -> true
          _ -> false
        end)

      {:queue.from_list(kept), removed}
    end

    defp flush_exit(pid) do
      receive do
        {:EXIT, ^pid, _reason} -> :ok
      after
        0 -> :ok
      end
    end

    # A job that raises outside the Session's own safe() wrapper must fail its
    # caller, never this worker or later queued jobs.
    defp guarded(fun, from) do
      fun.(from)
    rescue
      e -> {:reply, {:error, Exception.message(e)}}
    catch
      :exit, reason -> {:reply, {:error, "exit: #{inspect(reason)}"}}
    end

    defp timed(worker, key, owner, label, enqueued_at, backlog, fun) do
      t0 = System.monotonic_time(:millisecond)
      queue_time = max(t0 - enqueued_at, 0)
      :ets.insert(Compos.Core.Lane.jobs_table(), {worker, self(), label, t0})

      try do
        fun.()
      after
        ms = System.monotonic_time(:millisecond) - t0
        :ets.delete(Compos.Core.Lane.jobs_table(), worker)

        :telemetry.execute(
          [:compos, :lane, :job],
          %{duration: ms, queue_time: queue_time, backlog: backlog},
          %{lane: key, owner: owner, label: label}
        )

        if ms > @slow_ms do
          require Logger

          Logger.debug(
            "lane #{inspect(key)} owner #{inspect(owner)}: slow job #{label} #{ms}ms"
          )
        end
      end
    end

    defp pending?({caller, _} = from) do
      table = Compos.Core.Roots.table()

      Process.alive?(caller) and :ets.whereis(table) != :undefined and
        :ets.match_object(table, {{:eval_pending, :_}, from}) != []
    end
  end
end
