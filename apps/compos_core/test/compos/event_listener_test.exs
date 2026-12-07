defmodule Compos.EventListenerTest do
  @moduledoc """
  Supervised durable event listeners (`Compos.Core.EventListener` and
  `Compos.Core.EventListeners`): per-listener isolation, SQLite durability,
  atomic commit fencing, partial batch commits, burst coalescing, native `at`
  timers, BEAM `Process.monitor` watch, and ephemeral restart handling.
  """

  use ExUnit.Case

  alias Compos.Core.{EventListeners, Session}
  alias Compos.Core.Events.Log

  defp uid(prefix), do: "#{prefix}-#{System.unique_integer([:positive, :monotonic])}"

  defp eval!(code) do
    {:ok, printed} = Session.eval(code)
    printed
  end

  defp wait_until(fun, timeout_ms \\ 5_000) do
    deadline = System.monotonic_time(:millisecond) + timeout_ms

    Stream.repeatedly(fn ->
      case fun.() do
        false ->
          if System.monotonic_time(:millisecond) > deadline do
            flunk("condition not met within #{timeout_ms}ms")
          end

          Process.sleep(25)
          false

        nil ->
          if System.monotonic_time(:millisecond) > deadline do
            flunk("condition not met within #{timeout_ms}ms")
          end

          Process.sleep(25)
          false

        value ->
          value
      end
    end)
    |> Enum.find(& &1)
  end

  defp cleanup_listener(id) do
    on_exit(fn -> EventListeners.stop(id) end)
    id
  end

  test "EventListeners supervisor starts before Session in the core supervision tree" do
    children = Enum.reverse(Supervisor.which_children(Compos.Core.Supervisor))
    ids = for {id, _, _, _} <- children, do: id
    assert Enum.find_index(ids, &(&1 == EventListeners)) < Enum.find_index(ids, &(&1 == Session))
    assert Process.whereis(EventListeners) != nil
  end

  test "Log.commit_listener fences on expected cursor and commits atomically" do
    id = cleanup_listener(uid("fence"))
    seq0 = Log.seq()
    :ok = Log.put_listener(id, %{id: id, topic: "test:#{id}"}, seq0)

    # wrong expected cursor commits nothing
    assert {:error, :moved} =
             Log.commit_listener(id, seq0 + 99, seq0 + 100, false, [{"test:#{id}:audit", {:sym, "x"}, "bad"}])

    assert Log.newest("test:#{id}:audit", 5) == []
    assert Log.get_listener(id).cursor == seq0

    # matching expected cursor appends event and advances cursor atomically
    assert {:ok, [audit_seq]} =
             Log.commit_listener(id, seq0, seq0 + 5, false, [{"test:#{id}:audit", {:sym, "ok"}, "good"}])

    assert is_integer(audit_seq)
    assert Log.get_listener(id).cursor == seq0 + 5
    assert length(Log.newest("test:#{id}:audit", 5)) == 1

    # drop?: true deletes the listener in the same transaction
    assert {:ok, [_]} =
             Log.commit_listener(id, seq0 + 5, seq0 + 6, true, [{"test:#{id}:audit", {:sym, "done"}, "bye"}])

    assert Log.get_listener(id) == nil
  end

  test "one failing listener in backoff never blocks or stalls another listener" do
    bad_id = cleanup_listener(uid("bad"))
    good_id = cleanup_listener(uid("good"))
    bad_topic = "test:#{bad_id}"
    good_topic = "test:#{good_id}"

    eval!(~s{(begin
      (define *t-el-good* '())
      (define *t-el-bad-tries* 0)
      (define (t--el-bad l es)
        (set! *t-el-bad-tries* (+ *t-el-bad-tries* 1))
        #f)
      (define (t--el-good l es)
        (set! *t-el-good* (append *t-el-good* (map (lambda (e) (plist-get e 'data)) es)))
        'done))})

    :ok =
      EventListeners.start(%{
        id: bad_id,
        topic: bad_topic,
        handler: "t--el-bad",
        quiet_ms: 10,
        max_wait_ms: 50,
        backoff_ms: 5_000,
        max_attempts: 4,
        keep: false
      })

    :ok =
      EventListeners.start(%{
        id: good_id,
        topic: good_topic,
        handler: "t--el-good",
        quiet_ms: 10,
        max_wait_ms: 50,
        keep: false
      })

    Log.append(bad_topic, {:sym, "ping"}, "fail-me")
    wait_until(fn -> eval!("*t-el-bad-tries*") != "0" end)
    assert EventListeners.status(bad_id).status == :backoff

    # good listener delivers immediately while bad listener is in backoff
    t0 = System.monotonic_time(:millisecond)
    Log.append(good_topic, {:sym, "ping"}, "hello-good")
    wait_until(fn -> eval!("*t-el-good*") =~ "hello-good" end)
    assert System.monotonic_time(:millisecond) - t0 < 2_000
    wait_until(fn -> EventListeners.get(good_id) == nil end)
  end

  test "burst coalescing delivers rapid events in one batch in order" do
    id = cleanup_listener(uid("burst"))
    topic = "test:#{id}"

    eval!(~s{(begin
      (define *t-el-batches* '())
      (define (t--el-burst l es)
        (set! *t-el-batches* (cons (map (lambda (e) (plist-get e 'data)) es) *t-el-batches*))
        'done))})

    :ok =
      EventListeners.start(%{
        id: id,
        topic: topic,
        handler: "t--el-burst",
        quiet_ms: 180,
        max_wait_ms: 1_000,
        keep: false
      })

    Log.append(topic, {:sym, "received"}, "m1")
    Process.sleep(30)
    Log.append(topic, {:sym, "received"}, "m2")
    Process.sleep(30)
    Log.append(topic, {:sym, "received"}, "m3")

    wait_until(fn -> eval!("(length *t-el-batches*)") == "1" end)
    assert eval!("(car *t-el-batches*)") == ~s{("m1" "m2" "m3")}
  end

  test "partial batch commit advances cursor past delivered events and never double-delivers on retry" do
    id = cleanup_listener(uid("partial"))
    topic = "test:#{id}"

    eval!(~s{(begin
      (define *t-el-seen* '())
      (define *t-el-fail-once* #t)
      (define (t--el-partial l es)
        (let loop ((xs es) (last-ok #f))
          (if (null? xs)
              'continue
              (let ((e (car xs)))
                (if (and (equal? (plist-get e 'data) "second") *t-el-fail-once*)
                    (begin
                      (set! *t-el-fail-once* #f)
                      (list 'partial last-ok "transient failure on second"))
                    (begin
                      (set! *t-el-seen* (append *t-el-seen* (list (plist-get e 'data))))
                      (loop (cdr xs) (plist-get e 'seq)))))))))})

    :ok =
      EventListeners.start(%{
        id: id,
        topic: topic,
        handler: "t--el-partial",
        quiet_ms: 120,
        max_wait_ms: 400,
        backoff_ms: 60,
        max_backoff_ms: 120,
        keep: true
      })

    Log.append(topic, {:sym, "msg"}, "first")
    Log.append(topic, {:sym, "msg"}, "second")
    Log.append(topic, {:sym, "msg"}, "third")

    wait_until(fn -> eval!("(length *t-el-seen*)") == "3" end)
    # first was delivered once, not twice
    assert eval!("*t-el-seen*") == ~s{("first" "second" "third")}
  end

  test "native at timer fires past-due immediately and cancelled future timer never fires" do
    past_id = cleanup_listener(uid("at-past"))
    cancel_id = cleanup_listener(uid("at-cancel"))
    now = System.os_time(:second)

    eval!(~s{(begin
      (define *t-el-at-fired* '())
      (define (t--el-at l es)
        (set! *t-el-at-fired* (cons (list (plist-get l 'id) (plist-get (car es) 'kind)) *t-el-at-fired*))
        'done))})

    :ok =
      EventListeners.start(%{
        id: past_id,
        topic: "time:#{past_id}",
        handler: "t--el-at",
        quiet_ms: 10,
        max_wait_ms: 50,
        at: now - 5,
        keep: false
      })

    :ok =
      EventListeners.start(%{
        id: cancel_id,
        topic: "time:#{cancel_id}",
        handler: "t--el-at",
        quiet_ms: 10,
        max_wait_ms: 50,
        at: now + 1,
        keep: false
      })

    :ok = EventListeners.stop(cancel_id)

    wait_until(fn -> eval!("*t-el-at-fired*") =~ past_id end)
    assert eval!("*t-el-at-fired*") =~ "due"
    Process.sleep(1_200)
    refute eval!("*t-el-at-fired*") =~ cancel_id
  end

  test "watched process crash immediately wakes listener with failed event" do
    id = cleanup_listener(uid("watch-crash"))
    topic = "job:test:#{id}"

    eval!(~s{(begin
      (define *t-el-watch* #f)
      (define (t--el-watch l es)
        (set! *t-el-watch* (car es))
        'done))})

    :ok =
      EventListeners.start(%{
        id: id,
        topic: topic,
        handler: "t--el-watch",
        quiet_ms: 10,
        max_wait_ms: 50,
        keep: false
      })

    pid = spawn(fn -> receive do :boom -> exit(:kaboom) end end)
    :ok = EventListeners.watch(id, pid)
    send(pid, :boom)

    wait_until(fn -> eval!("*t-el-watch*") != "#f" end)
    assert eval!("(plist-get *t-el-watch* 'kind)") == "failed"
    assert eval!("(format \"~s\" (plist-get *t-el-watch* 'data))") =~ "kaboom"
    wait_until(fn -> EventListeners.get(id) == nil end)
  end

  test "watched process normal exit without publishing wakes listener with failed event" do
    id = cleanup_listener(uid("watch-silent"))
    topic = "job:test:#{id}"

    eval!(~s{(begin
      (define *t-el-silent* #f)
      (define (t--el-silent l es)
        (set! *t-el-silent* (car es))
        'done))})

    :ok =
      EventListeners.start(%{
        id: id,
        topic: topic,
        handler: "t--el-silent",
        quiet_ms: 10,
        max_wait_ms: 50,
        keep: false
      })

    pid = spawn(fn -> :ok end)
    :ok = EventListeners.watch(id, pid)

    wait_until(fn -> eval!("*t-el-silent*") != "#f" end)
    assert eval!("(plist-get *t-el-silent* 'kind)") == "failed"
    assert eval!("(format \"~s\" (plist-get *t-el-silent* 'data))") =~ "without publishing"
  end

  test "ephemeral listener from a previous boot wakes with interrupted instead of hanging" do
    id = cleanup_listener(uid("ephemeral"))
    topic = "job:test:#{id}"

    eval!(~s{(begin
      (define *t-el-int* #f)
      (define (t--el-int l es)
        (set! *t-el-int* (car es))
        'done))})

    # Write a row directly into SQLite pretending it came from an older daemon boot
    spec = %{
      id: id,
      topic: topic,
      handler: "t--el-int",
      quiet_ms: 10,
      max_wait_ms: 50,
      keep: false,
      ephemeral: true,
      boot_id: "previous-boot-0",
      data: [{:sym, "id"}, id, {:sym, "topic"}, topic]
    }

    :ok = Log.put_listener(id, spec, Log.seq())
    EventListeners.boot_all()

    wait_until(fn -> eval!("*t-el-int*") != "#f" end)
    assert eval!("(plist-get *t-el-int* 'kind)") == "interrupted"
    assert eval!("(format \"~s\" (plist-get *t-el-int* 'data))") =~ "daemon restarted"
    wait_until(fn -> EventListeners.get(id) == nil end)
  end

  test "concurrent starts and stops never lose updates" do
    prefix = uid("conc")
    ids = for i <- 1..20, do: "#{prefix}-#{i}"
    on_exit(fn -> Enum.each(ids, &EventListeners.stop/1) end)

    ids
    |> Enum.map(fn id ->
      Task.async(fn ->
        :ok =
          EventListeners.start(%{
            id: id,
            topic: "test:#{id}",
            handler: "t--el-noop",
            quiet_ms: 100,
            keep: true
          })
      end)
    end)
    |> Enum.each(&Task.await(&1, 5_000))

    live = MapSet.new(Enum.map(EventListeners.list(), & &1.id))
    assert Enum.all?(ids, &MapSet.member?(live, &1))

    # Stop the even ones concurrently
    {evens, odds} = Enum.split_with(ids, fn id -> rem(String.to_integer(List.last(String.split(id, "-"))), 2) == 0 end)

    evens
    |> Enum.map(fn id -> Task.async(fn -> EventListeners.stop(id) end) end)
    |> Enum.each(&Task.await(&1, 5_000))

    live2 = MapSet.new(Enum.map(EventListeners.list(), & &1.id))
    assert Enum.all?(odds, &MapSet.member?(live2, &1))
    assert Enum.all?(evens, &(not MapSet.member?(live2, &1)))
  end

  test "event-listener-watch! monitors a SchemeTask spawned inside a thunk" do
    # a job: topic is private to the chat it is published from: no chat that
    # an earlier test left on show may be the current buffer here
    Compos.Core.Editor.set_window_buffer(uid("el-plain"))
    id = cleanup_listener(uid("scheme-watch"))
    topic = "job:test:#{id}"

    eval!(~s{(begin
      (define *t-el-sw* #f)
      (define (t--el-sw l es)
        (set! *t-el-sw* (car es))
        'done))})

    :ok =
      EventListeners.start(%{
        id: id,
        topic: topic,
        handler: "t--el-sw",
        quiet_ms: 10,
        max_wait_ms: 50,
        keep: false
      })

    eval!(~s{(event-listener-watch! "#{id}"
               (lambda ()
                 (task-spawn (lambda () (app-pause 50) (event-publish! "#{topic}" 'done "task-ok")))))})

    wait_until(fn -> eval!("*t-el-sw*") != "#f" end)
    assert eval!("(plist-get *t-el-sw* 'kind)") == "done"
    assert eval!("(plist-get *t-el-sw* 'data)") == ~s{"task-ok"}
  end
end
