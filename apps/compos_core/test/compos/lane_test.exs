defmodule Compos.LaneTest do
  @moduledoc """
  Compos.Core.Lane.Worker: the serial worker behind a lane.

  A queued call is skipped once its caller is gone. An active call runs in a
  linked job process: caller death or timeout kills that job immediately while
  leaving the serial lane available for the next caller.
  """

  use ExUnit.Case, async: false
  import ExUnit.CaptureLog

  alias Compos.Core.{Buffer, Lane, Session}

  test "a job whose caller died before its turn is skipped, and a live caller still runs" do
    lane = {:lane_test, System.unique_integer([:positive])}
    me = self()

    handler = "lane-test-#{System.unique_integer([:positive])}"

    :telemetry.attach(
      handler,
      [:compos, :lane, :skipped],
      fn _event, _measure, meta, _ -> send(me, {:skipped, meta.label}) end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler) end)

    # hold the lane for longer than the next caller waits
    spawn(fn ->
      Lane.run(lane, fn _ -> Process.sleep(600) && {:reply, :held} end, 5_000, "hold")
    end)

    Process.sleep(50)

    # this caller waits 100 ms, then dies with its job still queued
    spawn(fn ->
      try do
        Lane.run(lane, fn _ -> send(me, :ran_for_a_dead_caller) && {:reply, :x} end, 100, "dead")
      catch
        :exit, _ -> :ok
      end
    end)

    assert_receive {:skipped, "dead"}, 2_000
    refute_received :ran_for_a_dead_caller

    assert Lane.run(lane, fn _ -> {:reply, :alive} end, 5_000, "alive") == :alive
    refute_received :ran_for_a_dead_caller
  end

  test "a running job dies with its caller and the lane immediately recovers" do
    lane = {:lane_test, System.unique_integer([:positive])}
    me = self()

    caller =
      spawn(fn ->
        Lane.run(
          lane,
          fn _ ->
            send(me, {:active_job, self()})
            receive do: (:never -> {:reply, :impossible})
          end,
          5_000,
          "caller death"
        )
      end)

    assert_receive {:active_job, job}, 1_000
    caller_monitor = Process.monitor(caller)
    job_monitor = Process.monitor(job)
    Process.exit(caller, :kill)

    assert_receive {:DOWN, ^caller_monitor, :process, ^caller, :killed}, 1_000
    assert_receive {:DOWN, ^job_monitor, :process, ^job, :killed}, 1_000
    assert Lane.run(lane, fn _ -> {:reply, :recovered} end, 1_000, "recovery") == :recovered
  end

  test "a timeout cancels the active job even when the caller catches the exit" do
    lane = {:lane_test, System.unique_integer([:positive])}
    me = self()

    caller =
      spawn(fn ->
        try do
          Lane.run(
            lane,
            fn _ ->
              send(me, {:timed_job, self()})
              receive do: (:never -> {:reply, :impossible})
            end,
            200,
            "timeout"
          )
        catch
          :exit, reason ->
            send(me, {:caught_timeout, self(), reason})
            receive do: (:stop -> :ok)
        end
      end)

    on_exit(fn -> if Process.alive?(caller), do: Process.exit(caller, :kill) end)

    assert_receive {:timed_job, job}, 1_000
    job_monitor = Process.monitor(job)
    assert_receive {:caught_timeout, ^caller, _reason}, 1_000
    assert Process.alive?(caller)
    assert_receive {:DOWN, ^job_monitor, :process, ^job, :killed}, 1_000
    assert Lane.run(lane, fn _ -> {:reply, :recovered} end, 1_000, "recovery") == :recovered
    send(caller, :stop)
  end

  test "a timed-out recursive Scheme eval is killed, logged in full, and recovers" do
    lane = {:lane_test, System.unique_integer([:positive])}
    marker = "timeout-source-tail-marker"
    source = ~s[(begin "#{String.duplicate("padding-", 20)}" (let loop () (loop)) "#{marker}")]

    log =
      capture_log(fn ->
        assert catch_exit(Session.eval(source, nil, 100, lane))
      end)

    assert log =~ marker
    assert {:ok, "42"} = Session.eval("(+ 40 2)", nil, 1_000, lane)
  end

  test "a lane job can re-enter its own lane without deadlocking" do
    lane = {:lane_test, System.unique_integer([:positive])}

    assert Lane.run(
             lane,
             fn _ ->
               nested = Lane.run(lane, fn _ -> {:reply, {:nested, Lane.current()}} end)
               {:reply, nested}
             end,
             1_000,
             "reentrant"
           ) == {:nested, lane}
  end

  test "killing a lane also kills its linked active job" do
    lane = {:lane_test, System.unique_integer([:positive])}
    me = self()

    spawn(fn ->
      Lane.run(
        lane,
        fn _ ->
          send(me, {:kill_job, self()})
          receive do: (:never -> {:reply, :impossible})
        end,
        5_000,
        "explicit kill"
      )
    end)

    assert_receive {:kill_job, job}, 1_000
    job_monitor = Process.monitor(job)
    assert :ok = Lane.kill(lane)
    assert_receive {:DOWN, ^job_monitor, :process, ^job, :killed}, 1_000
    assert Lane.run(lane, fn _ -> {:reply, :fresh} end, 1_000, "fresh") == :fresh
  end

  # The heap bound kills a runaway job outright. A cast job that ran inline
  # took the worker with it, and every caller queued on the lane exited
  # :killed - a key lookup on :ui crashed the LiveView.
  test "a killed cast job leaves the worker and its queued callers alive" do
    lane = {:lane_test, System.unique_integer([:positive])}
    me = self()

    Lane.cast(
      lane,
      fn _ ->
        send(me, {:cast_job, self()})
        Process.sleep(100)
        Process.exit(self(), :kill)
      end,
      "runaway"
    )

    assert_receive {:cast_job, job}, 1_000
    [{worker, _}] = wait_registered(lane)
    refute job == worker

    capture_log(fn ->
      assert Lane.run(lane, fn _ -> {:reply, :after} end, 2_000, "after") == :after
    end)

    assert Process.alive?(worker)
  end

  # A deferred eval answers through eval-resolve! long after the worker moved
  # on. Its caller still monitors the worker, so an idle retirement in between
  # failed the call with :normal.
  test "an idle worker stays while a deferred reply is pending" do
    lane = {:lane_test, System.unique_integer([:positive])}
    token = make_ref()
    me = self()

    caller =
      spawn(fn ->
        reply =
          Lane.run(
            lane,
            fn from ->
              Compos.Core.Roots.put({:eval_pending, token}, from)
              :noreply
            end,
            5_000,
            "deferred"
          )

        send(me, {:answered, reply})
      end)

    on_exit(fn -> Compos.Core.Roots.drop({:eval_pending, token}) end)

    [{worker, _}] = wait_registered(lane)
    ref = Process.monitor(worker)
    wait_pending(token)

    send(worker, :timeout)
    refute_receive {:DOWN, ^ref, :process, ^worker, _}, 100
    assert Process.alive?(caller)

    GenServer.reply(Compos.Core.Roots.take({:eval_pending, token}), :resolved)
    assert_receive {:answered, :resolved}, 1_000

    send(worker, :timeout)
    assert_receive {:DOWN, ^ref, :process, ^worker, :normal}, 1_000
  end

  test "for_buffer gives each grouped buffer its own lane so they run concurrently" do
    g = "grp:lane-test-#{System.unique_integer([:positive])}"
    a = "zz-lane-a-#{System.unique_integer([:positive])}"
    b = "zz-lane-b-#{System.unique_integer([:positive])}"
    {:ok, _} = Compos.Core.create_buffer(a)
    {:ok, _} = Compos.Core.create_buffer(b)
    Buffer.set_local(a, "group", g)
    Buffer.set_local(b, "group", g)

    on_exit(fn ->
      if Buffer.exists?(a), do: Compos.Core.kill_buffer(a)
      if Buffer.exists?(b), do: Compos.Core.kill_buffer(b)
    end)

    assert Lane.for_buffer(a) == {:buffer, a}
    assert Lane.for_buffer(b) == {:buffer, b}

    me = self()

    holder =
      spawn(fn ->
        Lane.run(
          Lane.for_buffer(a),
          fn _ ->
            send(me, {:a_holding, self()})
            receive do: (:release -> {:reply, :released})
          end,
          5_000,
          "hold a"
        )
      end)

    on_exit(fn -> if Process.alive?(holder), do: Process.exit(holder, :kill) end)
    assert_receive {:a_holding, a_job}, 1_000

    assert Lane.run(Lane.for_buffer(b), fn _ -> {:reply, :b_ran} end, 1_000, "run b") == :b_ran
    send(a_job, :release)
  end

  test "fire_change runs grouped buffers off :ui and minibuffers on :ui" do
    g = "grp:fc-test-#{System.unique_integer([:positive])}"
    buf = "zz-fc-buf-#{System.unique_integer([:positive])}"
    mb = " *minibuf-fc-#{System.unique_integer([:positive])}*"
    {:ok, _} = Compos.Core.create_buffer(buf)
    {:ok, _} = Compos.Core.create_buffer(mb)
    Buffer.set_local(buf, "group", g)
    Buffer.set_local(mb, "mode-name", "minibuffer-mode")

    on_exit(fn ->
      if Buffer.exists?(buf), do: Compos.Core.kill_buffer(buf)
      if Buffer.exists?(mb), do: Compos.Core.kill_buffer(mb)
    end)

    me = self()
    change = [%{pos: 0, inserted: "x", deleted: 0, source: :editor}]
    {:ok, cb} = Session.call_named("eval-string", ["(lambda (p i d s) p)"])

    ui_holder =
      spawn(fn ->
        Lane.run(
          :ui,
          fn _ ->
            send(me, {:ui_held, self()})
            receive do: (:release -> {:reply, :ok})
          end,
          5_000,
          "hold ui"
        )
      end)

    on_exit(fn -> if Process.alive?(ui_holder), do: Process.exit(ui_holder, :kill) end)
    assert_receive {:ui_held, ui_job}, 1_000

    # A regular buffer's change callback runs on its own lane even while :ui is blocked.
    spawn(fn ->
      res = Session.fire_change(cb, buf, change)
      send(me, {:buf_done, res})
    end)

    assert_receive {:buf_done, :ok}, 1_000

    # A minibuffer's change callback stays on :ui and waits until :ui is free.
    spawn(fn ->
      res = Session.fire_change(cb, mb, change)
      send(me, {:mb_done, res})
    end)

    refute_receive {:mb_done, _}, 100
    send(ui_job, :release)
    assert_receive {:mb_done, :ok}, 1_000
  end

  test "Agent.lane ignores legacy group lanes and isolates each chat" do
    slug = "zz-legacy-agent-#{System.unique_integer([:positive])}"
    Compos.Core.Roots.put({:agent_lane, slug}, {:group, "grp:old"})
    on_exit(fn -> Compos.Core.Roots.drop({:agent_lane, slug}) end)

    assert Compos.Core.Agent.lane(slug) == {:agent, slug}

    Compos.Core.Roots.put({:agent_lane, slug}, {:buffer, "*chat*"})
    assert Compos.Core.Agent.lane(slug) == {:buffer, "*chat*"}
  end

  test "debounce! scheduled from a buffer lane fires on that lane while :ui is blocked" do
    buf = "zz-deb-buf-#{System.unique_integer([:positive])}"
    me = self()

    ui_holder =
      spawn(fn ->
        Lane.run(
          :ui,
          fn _ ->
            send(me, {:ui_held, self()})
            receive do: (:release -> {:reply, :ok})
          end,
          5_000,
          "hold ui"
        )
      end)

    on_exit(fn -> if Process.alive?(ui_holder), do: Process.exit(ui_holder, :kill) end)
    assert_receive {:ui_held, ui_job}, 1_000

    assert {:ok, _} =
             Session.eval(
               ~s{(begin (define *zz-buf-deb* #f) (debounce! "zz-buf-deb-#{buf}" 10 (lambda (v) (set! *zz-buf-deb* v)) "ran"))},
               nil,
               5_000,
               {:buffer, buf}
             )

    Enum.reduce_while(1..40, nil, fn _, _ ->
      if Session.eval("*zz-buf-deb*", nil, 1_000, {:buffer, buf}) == {:ok, ~s{"ran"}},
        do: {:halt, :ok},
        else: (Process.sleep(15); {:cont, nil})
    end)

    assert Session.eval("*zz-buf-deb*", nil, 1_000, {:buffer, buf}) == {:ok, ~s{"ran"}}
    send(ui_job, :release)
  end

  test "high priority jobs run ahead of queued normal calls and casts" do
    lane = {:lane_test, System.unique_integer([:positive])}
    me = self()

    holder =
      spawn(fn ->
        Lane.run(
          lane,
          fn _ ->
            send(me, {:held, self()})
            receive do: (:release -> {:reply, :held})
          end,
          5_000,
          "hold"
        )
      end)

    on_exit(fn -> if Process.alive?(holder), do: Process.exit(holder, :kill) end)
    assert_receive {:held, job}, 1_000

    spawn(fn -> Lane.run(lane, fn _ -> send(me, {:ran, :normal_1}) && {:reply, :ok} end, 5_000, "n1") end)
    Process.sleep(15)
    spawn(fn -> Lane.run(lane, fn _ -> send(me, {:ran, :normal_2}) && {:reply, :ok} end, 5_000, "n2") end)
    Process.sleep(15)
    Lane.cast(lane, fn _ -> send(me, {:ran, :cast_1}) && {:reply, :ok} end, "c1")
    Process.sleep(15)

    spawn(fn ->
      Lane.run(lane, fn _ -> send(me, {:ran, :high_1}) && {:reply, :ok} end, 5_000, "h1", priority: :high)
    end)

    Process.sleep(15)

    spawn(fn ->
      Lane.run(lane, fn _ -> send(me, {:ran, :high_2}) && {:reply, :ok} end, 5_000, "h2", priority: :high)
    end)

    Process.sleep(15)
    send(job, :release)

    order =
      for _ <- 1..5 do
        assert_receive {:ran, tag}, 2_000
        tag
      end

    assert order == [:high_1, :high_2, :normal_1, :normal_2, :cast_1]
  end

  test "KeyDispatch.handle_key preempts queued normal work on :ui and labels the key" do
    me = self()
    cmd = "lane-priority-key-#{System.unique_integer([:positive])}"
    handler = "lane-key-label-#{System.unique_integer([:positive])}"

    :telemetry.attach(
      handler,
      [:compos, :lane, :job],
      fn _event, _measure, meta, _ ->
        if meta.lane == :ui and meta.label == "key <f9>", do: send(me, {:key_telemetry, meta.label})
      end,
      nil
    )

    {:ok, _} =
      Session.eval("""
      (begin
        (define-command "#{cmd}" "test" (lambda () (set! *lane-priority-trace* (cons 'key *lane-priority-trace*))))
        (define *lane-priority-trace* '())
        (global-set-key "<f9>" "#{cmd}"))
      """)

    on_exit(fn ->
      :telemetry.detach(handler)
      Session.eval("(global-unset-key \"<f9>\")")
    end)

    holder =
      spawn(fn ->
        Lane.run(
          :ui,
          fn _ ->
            send(me, {:ui_held, self()})
            receive do: (:release -> {:reply, :ok})
          end,
          5_000,
          "hold ui"
        )
      end)

    on_exit(fn -> if Process.alive?(holder), do: Process.exit(holder, :kill) end)
    assert_receive {:ui_held, ui_job}, 1_000

    spawn(fn ->
      Session.eval("(set! *lane-priority-trace* (cons 'normal *lane-priority-trace*))", nil, 5_000, :ui)
      send(me, :normal_done)
    end)

    Process.sleep(20)

    spawn(fn ->
      Compos.Core.KeyDispatch.handle_key("<f9>")
      send(me, :key_done)
    end)

    Process.sleep(20)
    send(ui_job, :release)

    assert_receive :key_done, 2_000
    assert_receive :normal_done, 2_000
    assert_receive {:key_telemetry, "key <f9>"}, 2_000

    # Newest is at the head (cons), so '(normal key) means 'key ran first.
    assert {:ok, "(normal key)"} = Session.eval("*lane-priority-trace*")
  end

  defp wait_registered(lane) do
    case Registry.lookup(Compos.Core.LaneRegistry, lane) do
      [] -> Process.sleep(5) && wait_registered(lane)
      found -> found
    end
  end

  defp wait_pending(token) do
    if Compos.Core.Roots.get({:eval_pending, token}),
      do: :ok,
      else: Process.sleep(5) && wait_pending(token)
  end
end
