defmodule Compos.Core.EventListener do
  @moduledoc """
  One durable, supervised event listener backed by `Compos.Core.Events.Log`.

  Each listener runs in its own GenServer (`restart: :transient`) with its own
  cursor in SQLite, its own burst/quiet timer, its own wall-clock `at` timer,
  its own retry backoff, and optional `Process.monitor/1` on a background job.
  One slow or failing chat never blocks, stalls, or parks another listener.

  Delivery runs the Scheme handler on the listener's own lane
  (`{:listener, id}`), never on `:ui`. Audit events emitted with
  `event-listener-emit!` commit atomically with the cursor advance (or
  one-shot deletion) in `Events.Log.commit_listener/5`.
  """

  use GenServer, restart: :transient

  require Logger

  alias Compos.Core.{EventListeners, Lane, Session, Workflow}
  alias Compos.Core.Events.Log

  @registry Compos.Core.EventListenerRegistry
  @max_timer_ms 86_400_000
  @watch_normal_grace_ms 500

  @defaults %{
    handler: "agent-listen--deliver-batch",
    quiet_ms: 50,
    max_wait_ms: 500,
    batch: 200,
    max_attempts: 8,
    backoff_ms: 1_000,
    max_backoff_ms: 60_000,
    timeout_ms: 120_000,
    keep: false,
    ephemeral: false,
    at: nil,
    boot_id: nil,
    data: []
  }

  # --- api -------------------------------------------------------------------

  def start_link(id) when is_binary(id),
    do: GenServer.start_link(__MODULE__, id, name: via(id))

  def child_spec(id) when is_binary(id) do
    %{
      id: {__MODULE__, id},
      start: {__MODULE__, :start_link, [id]},
      restart: :transient
    }
  end

  def via(id), do: {:via, Registry, {@registry, id}}

  def whereis(id) do
    case Registry.lookup(@registry, id) do
      [{pid, _}] -> pid
      [] -> nil
    end
  end

  def status(id), do: call(id, :status)
  def reconfigure(id, spec), do: call(id, {:reconfigure, spec})
  def watch(id, pid) when is_pid(pid), do: call(id, {:watch, pid})
  def wake_now(id), do: call(id, :wake_now)

  def normalize(spec) when is_map(spec), do: Map.merge(@defaults, spec)

  defp call(id, msg) do
    case whereis(id) do
      nil -> {:error, :no_listener}
      pid -> GenServer.call(pid, msg)
    end
  catch
    :exit, {:noproc, _} -> {:error, :no_listener}
    :exit, {:normal, _} -> {:error, :no_listener}
  end

  # --- server ----------------------------------------------------------------

  @impl true
  def init(id) when is_binary(id) do
    case Log.get_listener(id) do
      nil ->
        :ignore

      row ->
        spec = normalize(row.spec)
        {:ok, _} = Registry.register(Compos.Core.EventRegistry, :event_log, nil)

        state = %{
          id: id,
          spec: spec,
          cursor: row.cursor,
          status: :idle,
          timer: nil,
          first_pending: nil,
          at_timer: nil,
          at_fired: false,
          run: nil,
          dirty: false,
          attempts: 0,
          last_error: nil,
          watch_ref: nil,
          watch_pid: nil,
          watch_grace: nil,
          stats: %{runs: 0, handled: 0, failed: 0}
        }

        state = check_ephemeral_restart(state)
        state = arm_at(state)
        send(self(), :wake)
        {:ok, state}
    end
  end

  @impl true
  def handle_info({:event_appended, _seq, topic}, state) do
    if Workflow.matches?([state.spec.topic], topic) do
      {:noreply, wake(cancel_watch_grace(state))}
    else
      {:noreply, state}
    end
  end

  def handle_info(:wake, state), do: {:noreply, wake(state)}

  def handle_info(:run, %{status: status} = state) when status in [:armed, :backoff],
    do: start_run(%{state | timer: nil})

  def handle_info(:run, state), do: {:noreply, state}

  def handle_info(:at_tick, %{spec: %{at: at}} = state) when is_number(at) do
    state = %{state | at_timer: nil}
    now = System.os_time(:second)

    cond do
      state.at_fired ->
        {:noreply, state}

      now < at ->
        {:noreply, arm_at(state)}

      true ->
        if Log.read_any(state.cursor, [state.spec.topic], 1) == [] do
          Log.append(
            state.spec.topic,
            {:sym, "due"},
            Compos.Core.Events.scheme(%{listener: state.id, at: at})
          )
        end

        {:noreply, wake(%{state | at_fired: true})}
    end
  end

  def handle_info(:at_tick, state), do: {:noreply, %{state | at_timer: nil}}

  def handle_info({:DOWN, ref, :process, _pid, reason}, %{watch_ref: ref} = state) do
    state = %{state | watch_ref: nil, watch_pid: nil}

    cond do
      reason == :normal ->
        state = cancel_watch_grace(state)
        {:noreply, %{state | watch_grace: Process.send_after(self(), :watch_normal_check, @watch_normal_grace_ms)}}

      reason == :noproc ->
        # Process already exited before Process.monitor ran. Only treat as a
        # missed publish if idle with no handled or pending event after grace.
        state = cancel_watch_grace(state)
        {:noreply, %{state | watch_grace: Process.send_after(self(), :watch_normal_check, @watch_normal_grace_ms)}}

      true ->
        if Log.read_any(state.cursor, [state.spec.topic], 1) == [] do
          Log.append(
            state.spec.topic,
            {:sym, "failed"},
            Compos.Core.Events.scheme(%{
              listener: state.id,
              error: "watched process exited: " <> inspect(reason)
            })
          )
        end

        {:noreply, wake(state)}
    end
  end

  def handle_info(:watch_normal_check, state) do
    state = %{state | watch_grace: nil}

    if state.status == :idle and state.stats.handled == 0 and
         Log.read_any(state.cursor, [state.spec.topic], 1) == [] do
      Log.append(
        state.spec.topic,
        {:sym, "failed"},
        Compos.Core.Events.scheme(%{
          listener: state.id,
          error: "watched process finished without publishing an event"
        })
      )

      {:noreply, wake(state)}
    else
      {:noreply, state}
    end
  end

  def handle_info({ref, {{tag, _} = result, txn}}, %{run: %{task: %Task{ref: ref}}} = state)
      when tag in [:ok, :error] do
    Process.demonitor(ref, [:flush])
    Process.cancel_timer(state.run.tref)

    case result do
      {:ok, {:sym, "done"}} ->
        commit_and_finish(state, state.run.upto, true, txn)

      {:ok, {:sym, "continue"}} ->
        commit_and_finish(state, state.run.upto, false, txn)

      {:ok, [{:sym, "partial"}, seq, msg]} when is_integer(seq) ->
        commit_partial_and_fail(state, seq, text(msg), txn)

      {:ok, false} ->
        finish_fail(state, "listener handler returned #f")

      {:ok, _other} ->
        commit_and_finish(state, state.run.upto, not state.spec.keep, txn)

      {:error, msg} ->
        finish_fail(state, text(msg))
    end
  end

  def handle_info({ref, other}, %{run: %{task: %Task{ref: ref}}} = state) do
    Process.demonitor(ref, [:flush])
    Process.cancel_timer(state.run.tref)
    finish_fail(state, "the lane answered " <> inspect(other))
  end

  def handle_info({:DOWN, ref, :process, _pid, reason}, %{run: %{task: %Task{ref: ref}}} = state) do
    Process.cancel_timer(state.run.tref)
    finish_fail(state, "the handler died: " <> inspect(reason))
  end

  def handle_info({:run_timeout, ref}, %{run: %{task: %Task{ref: ref} = task}} = state) do
    Task.shutdown(task, :brutal_kill)
    Lane.kill({:listener, state.id})
    finish_fail(state, "timed out after #{state.spec.timeout_ms}ms")
  end

  def handle_info(_msg, state), do: {:noreply, state}

  @impl true
  def handle_call(:status, _from, state) do
    head = Log.seq()
    behind = length(Log.read_any(state.cursor, [state.spec.topic], 1_000))

    reply =
      Map.merge(state.stats, %{
        id: state.id,
        topic: state.spec.topic,
        status: state.status,
        cursor: state.cursor,
        head: head,
        behind: behind,
        attempts: state.attempts,
        last_error: state.last_error,
        keep: state.spec.keep,
        ephemeral: state.spec.ephemeral,
        at: state.spec.at,
        watching: is_pid(state.watch_pid) and Process.alive?(state.watch_pid),
        running_ms: state.run && System.monotonic_time(:millisecond) - state.run.started
      })

    {:reply, reply, state}
  end

  def handle_call({:reconfigure, spec}, _from, state) do
    spec = normalize(spec)
    at_changed? = spec.at != state.spec.at
    state = %{state | spec: spec, at_fired: if(at_changed?, do: false, else: state.at_fired)}
    state = arm_at(state)
    send(self(), :wake)
    {:reply, :ok, state}
  end

  def handle_call({:watch, pid}, _from, state) when is_pid(pid) do
    if state.watch_ref, do: Process.demonitor(state.watch_ref, [:flush])
    state = cancel_watch_grace(state)
    ref = Process.monitor(pid)
    {:reply, :ok, %{state | watch_ref: ref, watch_pid: pid}}
  end

  def handle_call(:wake_now, _from, state) do
    {:reply, :ok, wake(state)}
  end

  # --- delivery --------------------------------------------------------------

  defp wake(%{status: :idle} = state) do
    now = System.monotonic_time(:millisecond)
    delay = max(0, state.spec.quiet_ms)
    %{state | status: :armed, first_pending: now, timer: Process.send_after(self(), :run, delay)}
  end

  defp wake(%{status: :armed} = state) do
    now = System.monotonic_time(:millisecond)
    left = state.spec.max_wait_ms - (now - (state.first_pending || now))
    state = cancel_timer(state)
    delay = max(0, min(state.spec.quiet_ms, left))
    %{state | status: :armed, timer: Process.send_after(self(), :run, delay)}
  end

  defp wake(%{status: :running} = state), do: %{state | dirty: true}
  defp wake(state), do: state

  defp start_run(state) do
    if not Session.ready?() do
      {:noreply, %{state | status: :armed, timer: Process.send_after(self(), :run, 500)}}
    else
      case Log.get_listener(state.id) do
        nil ->
          {:stop, :normal, state}

        row ->
          spec = normalize(row.spec)
          from = row.cursor
          state = %{state | cursor: from, spec: spec}

          case Log.read_any(from, [spec.topic], spec.batch) do
            [] ->
              {:noreply, %{state | status: :idle, first_pending: nil}}

            events ->
              timeout = spec.timeout_ms

              task =
                Task.Supervisor.async_nolink(Compos.Core.TaskSupervisor, fn ->
                  run_batch(state, events)
                end)

              run = %{
                task: task,
                from: from,
                first: hd(events).seq,
                upto: List.last(events).seq,
                n: length(events),
                started: System.monotonic_time(:millisecond),
                tref: Process.send_after(self(), {:run_timeout, task.ref}, timeout)
              }

              {:noreply, %{state | status: :running, run: run, dirty: false, first_pending: nil}}
          end
      end
    end
  end

  defp run_batch(state, events) do
    id = state.id
    handler = state.spec.handler
    listener_arg = listener_plist(state)
    events_arg = Enum.map(events, &event_plist/1)

    Lane.run(
      {:listener, id},
      fn _from ->
        Process.put(:compos_listener_txn, %{emits: []})

        try do
          {:reply, result} = Session.exec_call_named(handler, [listener_arg, events_arg], nil)
          {:reply, {result, Process.get(:compos_listener_txn)}}
        after
          Process.delete(:compos_listener_txn)
        end
      end,
      state.spec.timeout_ms + 5_000,
      "listener " <> id,
      principal: Map.get(state.spec, :principal)
    )
  end

  defp commit_and_finish(state, upto, drop?, txn) do
    run = state.run
    emits = Enum.reverse((txn && txn.emits) || [])

    case Log.commit_listener(state.id, run.from, upto, drop?, emits) do
      {:ok, _} ->
        stats = %{state.stats | runs: state.stats.runs + 1, handled: state.stats.handled + run.n}
        state = %{state | cursor: upto, stats: stats, attempts: 0, last_error: nil}

        if drop? do
          {:stop, :normal, %{state | run: nil}}
        else
          {:noreply, after_run(state, run.n == state.spec.batch)}
        end

      {:error, :moved} ->
        case Log.get_listener(state.id) do
          nil ->
            {:stop, :normal, %{state | run: nil}}

          row ->
            {:noreply, after_run(%{state | cursor: row.cursor, spec: normalize(row.spec)}, true)}
        end

      {:error, msg} ->
        finish_fail(state, text(msg))
    end
  end

  defp commit_partial_and_fail(state, seq, msg, txn) do
    run = state.run
    emits = Enum.reverse((txn && txn.emits) || [])

    state =
      if seq > run.from do
        case Log.commit_listener(state.id, run.from, seq, false, emits) do
          {:ok, _} -> %{state | cursor: seq, attempts: 0}
          _ -> state
        end
      else
        state
      end

    finish_fail(state, msg)
  end

  defp finish_fail(state, msg) do
    run = state.run
    attempts = state.attempts + 1
    stats = %{state.stats | failed: state.stats.failed + 1}

    if attempts >= state.spec.max_attempts do
      parked =
        {"agent-listen:" <> state.id, {:sym, "parked"},
         Compos.Core.Events.scheme(%{
           id: state.id,
           topic: state.spec.topic,
           from: run.first,
           upto: run.upto,
           error: msg,
           attempts: attempts
         })}

      drop? = not state.spec.keep
      Log.commit_listener(state.id, state.cursor, run.upto, drop?, [parked])
      Logger.warning("event listener #{state.id} parked #{run.first}..#{run.upto}: #{msg}")

      if drop? do
        {:stop, :normal, %{state | run: nil, stats: stats, attempts: 0, last_error: msg}}
      else
        state = %{state | cursor: run.upto, stats: stats, attempts: 0, last_error: msg}
        {:noreply, after_run(state, true)}
      end
    else
      delay = backoff(state.spec, attempts)

      {:noreply,
       %{
         state
         | run: nil,
           stats: stats,
           attempts: attempts,
           last_error: msg,
           status: :backoff,
           timer: Process.send_after(self(), :run, delay)
       }}
    end
  end

  defp after_run(state, more) do
    state = %{state | run: nil}

    if more or state.dirty do
      send(self(), :run)
      %{state | status: :armed, dirty: false}
    else
      %{state | status: :idle}
    end
  end

  # --- timers & lifecycle helpers --------------------------------------------

  defp check_ephemeral_restart(%{spec: %{ephemeral: true, boot_id: boot_id}} = state)
       when is_binary(boot_id) do
    if boot_id != EventListeners.vm_boot_id() and
         Log.read_any(state.cursor, [state.spec.topic], 1) == [] do
      Log.append(
        state.spec.topic,
        {:sym, "interrupted"},
        Compos.Core.Events.scheme(%{
          listener: state.id,
          reason: "daemon restarted while watched job was running"
        })
      )
    end

    state
  end

  defp check_ephemeral_restart(state), do: state

  defp arm_at(%{spec: %{at: at}, at_fired: false} = state) when is_number(at) do
    state = cancel_at(state)
    now = System.os_time(:second)
    left_ms = trunc(max(0, (at - now) * 1_000))
    delay = min(@max_timer_ms, left_ms)
    %{state | at_timer: Process.send_after(self(), :at_tick, delay)}
  end

  defp arm_at(state), do: cancel_at(state)

  defp cancel_timer(%{timer: nil} = state), do: state

  defp cancel_timer(state) do
    Process.cancel_timer(state.timer)
    %{state | timer: nil}
  end

  defp cancel_at(%{at_timer: nil} = state), do: state

  defp cancel_at(state) do
    Process.cancel_timer(state.at_timer)
    %{state | at_timer: nil}
  end

  defp cancel_watch_grace(%{watch_grace: nil} = state), do: state

  defp cancel_watch_grace(state) do
    Process.cancel_timer(state.watch_grace)
    %{state | watch_grace: nil}
  end

  defp backoff(spec, attempts) do
    base = min(spec.max_backoff_ms, spec.backoff_ms * Integer.pow(2, attempts - 1))
    base + :rand.uniform(max(1, div(base, 2)))
  end

  defp listener_plist(state) do
    base = if is_list(state.spec.data), do: state.spec.data, else: []

    base
    |> plist_put({:sym, "id"}, state.id)
    |> plist_put({:sym, "topic"}, state.spec.topic)
    |> plist_put({:sym, "since"}, state.cursor)
    |> plist_put({:sym, "keep"}, state.spec.keep)
    |> plist_put({:sym, "attempt"}, state.attempts)
  end

  defp plist_put(plist, key, value), do: do_plist_put(plist, key, value, [])

  defp do_plist_put([], key, value, acc), do: Enum.reverse(acc) ++ [key, value]

  defp do_plist_put([k, _v | rest], key, value, acc) when k == key,
    do: Enum.reverse(acc) ++ [key, value | rest]

  defp do_plist_put([k, v | rest], key, value, acc),
    do: do_plist_put(rest, key, value, [v, k | acc])

  defp do_plist_put([odd], key, value, acc),
    do: Enum.reverse([odd | acc]) ++ [key, value]

  defp event_plist(e) do
    [
      {:sym, "seq"},
      e.seq,
      {:sym, "topic"},
      e.topic,
      {:sym, "kind"},
      e.kind,
      {:sym, "data"},
      e.data,
      {:sym, "at"},
      e.at
    ]
  end

  defp text(msg) when is_binary(msg), do: msg
  defp text(msg), do: inspect(msg)
end
