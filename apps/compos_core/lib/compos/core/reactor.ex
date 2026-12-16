defmodule Compos.Core.Reactor do
  @moduledoc """
  The reactive rule engine: `on_change(buffer, matcher, handler, opts)`.

  This is the orchestrator's trigger primitive — "when X appears in buffer Y,
  run Z" — with debouncing and provenance filtering (loop prevention: rules
  ignore agent-sourced edits unless they opt in via `sources: :all`).

  Matchers today: `{:contains, string}` | fun(change -> bool) | `:any`.

  Handlers run in supervised Tasks: a crashing handler never takes down the
  reactor or the buffer.

  ## Visibility

  Background work follows the screen, widened by the current group —
  groups are the editor's organising principle. A rule fires while its
  buffer is visible in some window, or while it shares a 'group with the
  CURRENT buffer (each frame's active window): the working set the reader
  is in stays coherent as a whole. On any other buffer the changes
  accumulate as a parked redo; the rule fires once when the buffer comes
  back into scope. A daemon restart drops the parked redo, and the mode
  setup fn re-derives the same state from the restored text — a restart
  IS the redo. A rule that must run off-screen (its output leaves the
  buffer) opts out with `eager: true`.
  """

  use GenServer

  require Logger

  alias Compos.Core.{Buffer, Editor, Events, MetaDb}

  defstruct rules: %{}, by_buffer: %{}, next_id: 1, scope: :idle

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc """
  Register a rule. Returns rule id.

  Options: `debounce: ms` (default 0), `sources: [:user] | :all` (default
  [:user]), `eager: true` (default false — fire only while the buffer is
  visible).
  Handler receives the list of accumulated changes (oldest first).
  """
  def on_change(buffer, matcher, handler, opts \\ []) do
    GenServer.call(__MODULE__, {:on_change, buffer, matcher, handler, opts})
  end

  def remove(rule_id), do: GenServer.call(__MODULE__, {:remove, rule_id})

  @doc """
  Drop every rule on BUFFER, a name or a ref, and answer how many went.
  A kill calls it before the buffer goes: a rule whose buffer never changes
  again would otherwise live, and root its callback, for the daemon's life.
  """
  def remove_buffer(buffer) do
    case if(is_binary(buffer), do: Buffer.ref(buffer), else: buffer) do
      nil -> 0
      ref -> GenServer.call(__MODULE__, {:remove_buffer, ref})
    end
  end
  def rules, do: GenServer.call(__MODULE__, :rules)

  # --- server ----------------------------------------------------------------

  @impl true
  def init(_opts) do
    Events.subscribe_editor()
    {:ok, %__MODULE__{}}
  end

  @impl true
  def handle_call({:on_change, buffer, matcher, handler, opts}, _from, state) do
    buffer_ref = Buffer.ref(buffer)
    id = state.next_id

    unless Map.has_key?(state.by_buffer, buffer_ref) do
      Events.subscribe(buffer_ref)
    end

    rule = %{
      id: id,
      buffer_ref: buffer_ref,
      matcher: matcher,
      handler: handler,
      debounce: Keyword.get(opts, :debounce, 0),
      sources: Keyword.get(opts, :sources, [:user]),
      eager: Keyword.get(opts, :eager, false),
      pending: [],
      timer: nil,
      in_flight: false,
      failures: 0
    }

    state = %{
      state
      | rules: Map.put(state.rules, id, rule),
        by_buffer: Map.update(state.by_buffer, buffer_ref, MapSet.new([id]), &MapSet.put(&1, id)),
        next_id: id + 1
    }

    {:reply, {:ok, id}, state}
  end

  def handle_call({:remove, id}, _from, state) do
    rule = state.rules[id]
    {:reply, :ok, if(rule, do: drop_rule(state, id, rule), else: state)}
  end

  def handle_call({:remove_buffer, ref}, _from, state) do
    ids = state.by_buffer |> Map.get(ref, MapSet.new()) |> MapSet.to_list()

    state =
      Enum.reduce(ids, state, fn id, acc ->
        case acc.rules[id] do
          nil -> acc
          rule -> drop_rule(acc, id, rule)
        end
      end)

    {:reply, length(ids), state}
  end

  def handle_call(:rules, _from, state), do: {:reply, Map.values(state.rules), state}

  # A failed batch goes back on the queue, because the usual failure is
  # transient: a hot reload purges the module a handler came from, the retry
  # runs the new one. The retry itself is what needed a bound. A handler that
  # cannot finish this text will not finish it on the tenth attempt either,
  # and it retries with the batch still growing. Once a rule over a
  # 3.8 MB chat buffer passed the 1024 MB Scheme heap limit every twelve
  # seconds. It held the :ui lane, so every desktop save timed out, and no
  # Scheme registry still held its id, so nothing in the editor could remove
  # it.
  #
  # Three failures in a row and the rule goes. The log names the buffer,
  # because that is the only thread left to pull.
  @max_failures 3

  # Map.get, not rule.failures: a hot reload swaps this module while the
  # running Reactor still holds rules that were built before the key existed,
  # and a KeyError here would take every rule in the editor down with it.
  defp note_failure(state, id, rule, changes, error) do
    case buffer_name(rule.buffer_ref) do
      # the buffer died while the handler ran (a kill mid-paint): any call
      # into it exits :noproc. That is the rule's end, not a failure.
      nil -> drop_rule(state, id, rule)
      name -> note_failure(state, id, rule, changes, error, name)
    end
  end

  defp note_failure(state, id, rule, changes, error, name) do
    failures = Map.get(rule, :failures, 0) + 1

    rule =
      Map.merge(rule, %{
        pending: rule.pending ++ Enum.reverse(changes),
        timer: nil,
        failures: failures
      })

    if failures >= @max_failures do
      Logger.error(
        "reactor rule #{id} on #{name} removed after #{failures} failures: #{error}. " <>
          "Its mode must register a new rule to run again."
      )

      drop_rule(state, id, rule)
    else
      Logger.error(
        "reactor rule #{id} on #{name} failed (#{failures}/#{@max_failures}): #{error}"
      )

      put_in(state.rules[id], rule)
    end
  end

  # the Session rooted the rule's Scheme callback under {:reactor, id}; a rule
  # that goes without remove-on-change! (its buffer died, it failed three
  # times, its buffer was killed) must release it too, or the callback and
  # every frame it captured stay for the daemon's life
  defp drop_rule(state, id, rule) do
    Compos.Core.Roots.drop({:reactor, id})
    if rule.timer, do: Process.cancel_timer(rule.timer)
    if rule.in_flight, do: Process.demonitor(rule.in_flight.monitor, [:flush])

    ids = state.by_buffer |> Map.get(rule.buffer_ref, MapSet.new()) |> MapSet.delete(id)

    by_buffer =
      if MapSet.size(ids) == 0 do
        Events.unsubscribe(rule.buffer_ref)
        Map.delete(state.by_buffer, rule.buffer_ref)
      else
        Map.put(state.by_buffer, rule.buffer_ref, ids)
      end

    %{state | rules: Map.delete(state.rules, id), by_buffer: by_buffer}
  end

  @impl true
  def handle_info({:buffer_change, buffer, change}, state) do
    rules =
      state.by_buffer
      |> Map.get(buffer, MapSet.new())
      |> Enum.reduce(state.rules, fn id, rules ->
        Map.update!(rules, id, &maybe_accumulate(&1, change))
      end)

    {:noreply, %{state | rules: rules}}
  end

  def handle_info({:fire, id}, state) do
    case state.rules[id] do
      nil -> {:noreply, state}
      %{pending: [_ | _], in_flight: false} = rule -> fire_rule(state, id, rule)
      rule -> {:noreply, put_in(state.rules[id], %{rule | timer: nil})}
    end
  end

  def handle_info({:handler_done, id, changes, result}, state) do
    case state.rules[id] do
      nil ->
        {:noreply, state}

      rule ->
        Process.demonitor(rule.in_flight.monitor, [:flush])
        rule = %{rule | in_flight: false}

        cond do
          # the buffer died with a change pending (a kill inside the debounce)
          result == :gone ->
            {:noreply, drop_rule(state, id, rule)}

          # off screen: keep the redo, unarmed; an editor change re-arms it
          result == :parked ->
            parked = %{rule | pending: rule.pending ++ Enum.reverse(changes)}
            {:noreply, put_in(state.rules[id], parked)}

          handler_ok?(result) ->
            {:noreply, put_in(state.rules[id], arm_pending(Map.put(rule, :failures, 0)))}

          true ->
            {:noreply, note_failure(state, id, rule, changes, handler_error(result))}
        end
    end
  end

  def handle_info({:DOWN, monitor, :process, _pid, reason}, state) do
    case Enum.find(state.rules, fn {_id, rule} ->
           rule.in_flight != false and rule.in_flight.monitor == monitor
         end) do
      nil ->
        {:noreply, state}

      {id, rule} ->
        attempted = rule.in_flight.changes
        rule = %{rule | in_flight: false}
        {:noreply, note_failure(state, id, rule, attempted, "task exited: #{inspect(reason)}")}
    end
  end

  # the Editor firehose: any editor mutation may have put a parked buffer
  # on screen. One Task asks which, never the Reactor: a busy Editor answers
  # in seconds, and every on_change queued behind it. Changes that land while
  # the Task asks make it ask once more.
  # Locals never change which buffers a window shows; skip the scope task.
  def handle_info({:editor_change, :locals}, state), do: {:noreply, state}

  def handle_info({:editor_change, _what}, state) do
    if Map.get(state, :scope, :idle) == :idle,
      do: {:noreply, check_scope(state)},
      else: {:noreply, Map.put(state, :scope, :again)}
  end

  def handle_info({:in_scope, ids}, state) do
    Enum.each(ids, &send(self(), {:fire, &1}))

    if Map.get(state, :scope) == :again,
      do: {:noreply, check_scope(state)},
      else: {:noreply, Map.put(state, :scope, :idle)}
  end

  defp check_scope(state) do
    reactor = self()

    parked =
      for {id, r} <- state.rules,
          r.pending != [] and r.timer == nil and r.in_flight == false,
          do: {id, r.buffer_ref}

    task = fn ->
      screen = screen()
      groups = groups_for_screen(parked, screen)
      send(reactor, {:in_scope, for({id, ref} <- parked, in_scope?(ref, screen, groups), do: id)})
    end

    case parked != [] and Task.Supervisor.start_child(Compos.Core.TaskSupervisor, task) do
      {:ok, _} -> Map.put(state, :scope, :running)
      _ -> Map.put(state, :scope, :idle)
    end
  end

  defp fire_rule(state, id, rule) do
    changes = Enum.reverse(rule.pending)
    reactor = self()

    case Task.Supervisor.start_child(Compos.Core.TaskSupervisor, fn ->
           send(reactor, {:handler_done, id, changes, gated_run(rule, changes)})
         end) do
      {:ok, pid} ->
        in_flight = %{monitor: Process.monitor(pid), changes: changes}
        rule = %{rule | pending: [], timer: nil, in_flight: in_flight}
        {:noreply, put_in(state.rules[id], rule)}

      {:error, reason} ->
        Logger.error("reactor rule #{id} could not start: #{inspect(reason)}")
        {:noreply, put_in(state.rules[id], %{rule | timer: nil})}
    end
  end

  # The scope gate runs in the handler's Task: its Editor read waits as long
  # as the Editor is busy, and the Reactor must not. A buffer killed inside
  # the debounce ends its rule; reading its name would exit.
  defp gated_run(rule, changes) do
    cond do
      buffer_name(rule.buffer_ref) == nil -> :gone
      rule.eager or in_scope?(rule.buffer_ref, screen()) -> run_handler(rule.handler, changes)
      true -> :parked
    end
  end

  defp maybe_accumulate(rule, change) do
    cond do
      not (source_ok?(rule, change) and matches?(rule.matcher, change)) -> rule
      rule.timer != nil or rule.in_flight != false -> %{rule | pending: [change | rule.pending]}
      true -> arm_pending(%{rule | pending: [change | rule.pending]})
    end
  end

  defp arm_pending(%{pending: []} = rule), do: rule

  defp arm_pending(rule) do
    %{rule | timer: Process.send_after(self(), {:fire, rule.id}, rule.debounce)}
  end

  # A handler is a fun or `{module, function, args}`; the MFA form gets the
  # changes appended. Use the MFA form for a rule that outlives a hot reload:
  # a fun belongs to one version of its module's code, and the next reload of
  # that module purges the version, so the fun raises on every fire after it.
  # An external call resolves to the current version every time.
  defp run_handler({m, f, args}, changes) when is_atom(m) and is_atom(f) and is_list(args) do
    {:ok, apply(m, f, args ++ [changes])}
  rescue
    e -> {:error, Exception.message(e)}
  catch
    kind, reason -> {:error, "#{kind}: #{inspect(reason)}"}
  end

  defp run_handler(handler, changes) do
    {:ok, handler.(changes)}
  rescue
    e -> {:error, Exception.message(e)}
  catch
    kind, reason -> {:error, "#{kind}: #{inspect(reason)}"}
  end

  defp handler_ok?({:ok, {:error, _}}), do: false
  defp handler_ok?({:ok, _}), do: true
  defp handler_ok?({:error, _}), do: false

  defp handler_error({:ok, {:error, message}}), do: to_string(message)
  defp handler_error({:error, message}), do: to_string(message)

  # :locals is the phantom change buffer-set-local! broadcasts so views
  # repaint. It is not an edit. A rule that hears it and writes a local in
  # response feeds itself forever — morg did, at one full core. :all means
  # every EDIT source; the phantom stays excluded, as buffer.ex promises.
  defp source_ok?(%{sources: :all}, %{source: :locals}), do: false
  defp source_ok?(%{sources: :all}, _change), do: true
  defp source_ok?(%{sources: allowed}, %{source: src}), do: src in allowed

  defp matches?(:any, _change), do: true
  defp matches?({:contains, str}, %{inserted: text}), do: String.contains?(text, str)
  defp matches?(fun, change) when is_function(fun, 1), do: fun.(change)

  # no Editor (a bare test) means nothing is on screen anywhere: fire —
  # gating exists to spare the screen-less work, not to create it. An
  # Editor too busy to answer shows nothing: the rule parks, and the
  # next editor change asks again
  defp screen do
    if Process.whereis(Editor), do: Editor.visible_buffers(), else: :all
  catch
    :exit, _ -> %{visible: [], current: []}
  end

  # in scope: on screen, or in the same group as a current buffer
  defp in_scope?(ref, screen, groups \\ nil)
  defp in_scope?(_b, :all, _groups), do: true

  defp in_scope?(ref, %{visible: visible, current: current}, groups) do
    name = buffer_name(ref)

    cond do
      name == nil -> false
      name in visible -> true
      true ->
        by_name = groups || meta_groups([name | current])
        group = Map.get(by_name, name)
        group != nil and Enum.any?(current, &(Map.get(by_name, &1) == group))
    end
  end

  defp groups_for_screen(_parked, :all), do: %{}

  defp groups_for_screen(parked, %{current: current}) do
    names =
      parked
      |> Enum.map(fn {_id, ref} -> buffer_name(ref) end)
      |> Enum.reject(&is_nil/1)

    meta_groups(Enum.uniq(names ++ current))
  end

  # Read buffer groups from meta.db in one query rather than asking each buffer.
  defp meta_groups([]), do: %{}

  defp meta_groups(names) do
    if Process.whereis(MetaDb) do
      {_n, rows} =
        MetaDb.query(%{
          "names" => names,
          "hidden" => true,
          "context-only" => true,
          "fields" => ["group"]
        })

      Map.new(rows, fn [name, group] -> {name, group} end)
    else
      %{}
    end
  catch
    :exit, _ -> %{}
  end

  # a buffer's name, or nil when its process is gone
  defp buffer_name(ref) do
    Buffer.name(ref)
  catch
    :exit, _ -> nil
  end
end
