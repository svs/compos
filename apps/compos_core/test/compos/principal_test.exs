defmodule Compos.PrincipalTest do
  @moduledoc """
  Step 1 of docs/PERMISSIONS.md: the host-held principal. Elixir holds it
  in the process dictionary, which no Scheme primitive reaches; every lane
  job, Scheme task, debounce timer, event listener, shell or task callback
  and deferred reply carries the exact principal of the code that started
  it. Nothing is refused yet: a call with no principal runs as :nobody and
  is counted.
  """

  use ExUnit.Case

  alias Compos.Core.{Editor, EventListeners, Lane, Principal, Session}
  alias Compos.Core.Events.Log

  @agent {:agent, "pt-agent-a"}
  @other {:agent, "pt-agent-b"}

  setup do
    Compos.TestHelpers.one_window!()
    Editor.set_window_buffer("*scratch*")
    :ok
  end

  defp uid(prefix), do: "#{prefix}-#{System.unique_integer([:positive, :monotonic])}"

  defp eval_as(principal, code) do
    {:ok, printed} = Principal.with(principal, fn -> Session.eval(code) end)
    printed
  end

  defp eval!(code) do
    {:ok, printed} = Principal.with(:user, fn -> Session.eval(code) end)
    printed
  end

  defp wait_until(fun, timeout_ms \\ 5_000) do
    deadline = System.monotonic_time(:millisecond) + timeout_ms

    Stream.repeatedly(fn ->
      cond do
        fun.() ->
          true

        System.monotonic_time(:millisecond) > deadline ->
          flunk("condition not met within #{timeout_ms}ms")

        true ->
          Process.sleep(20)
          false
      end
    end)
    |> Enum.find(& &1)
  end

  describe "the principal itself" do
    test "a process holds none until Elixir gives it one, and none is :nobody, never :user" do
      assert Principal.held() == nil
      assert Principal.current() == :nobody
    end

    test "with/2 holds a principal for the call and restores the one before" do
      Principal.with(:user, fn ->
        Principal.with(@agent, fn -> assert Principal.current() == @agent end)
        assert Principal.current() == :user
      end)

      assert Principal.held() == nil
    end

    test "only principals are held" do
      assert_raise ArgumentError, fn -> Principal.put("user") end
      assert_raise ArgumentError, fn -> Principal.put({:agent, ""}) end
      assert_raise ArgumentError, fn -> Principal.put(:root) end
      assert Principal.held() == nil
    end
  end

  describe "lanes" do
    test "a lane job holds its caller's principal, whatever the lane's key" do
      for lane <- [:ui, {:buffer, uid("pt-buf")}, {:rpc, self()}] do
        assert Principal.with(@agent, fn ->
                 Lane.run(lane, fn _ -> {:reply, Principal.current()} end)
               end) == @agent

        assert Principal.with(:user, fn ->
                 Lane.run(lane, fn _ -> {:reply, Principal.current()} end)
               end) == :user
      end
    end

    test "nested lane jobs carry the exact owner across lanes" do
      inner = {:buffer, uid("pt-inner")}

      seen =
        Principal.with(@agent, fn ->
          Lane.run({:buffer, uid("pt-outer")}, fn _ ->
            {:reply, {Principal.current(), Lane.run(inner, fn _ -> {:reply, Principal.current()} end)}}
          end)
        end)

      assert seen == {@agent, @agent}
    end

    test "a cast job holds its caller's principal" do
      me = self()

      Principal.with(@other, fn ->
        Lane.cast({:buffer, uid("pt-cast")}, fn _ ->
          send(me, {:cast_ran, Principal.current()})
          {:reply, :ok}
        end)
      end)

      assert_receive {:cast_ran, @other}, 2_000
    end

    test "a caller with no principal runs as :nobody and is counted unowned" do
      label = "pt-unowned " <> uid("label")
      lane = {:pt_unowned_lane, uid("k")}

      assert Lane.run(lane, fn _ -> {:reply, Principal.current()} end, 5_000, label) == :nobody

      # counted once per lane kind and the label's first two words
      mine = for {:pt_unowned_lane, _, _} = row <- Principal.unowned(), do: row
      assert [{:pt_unowned_lane, ^label, n}] = mine
      assert n >= 1
    end
  end

  describe "Scheme sees, and cannot set, the principal" do
    test "current-principal names who the eval acts for" do
      assert eval_as(@agent, "(current-principal)") == ~s("agent:pt-agent-a")
      assert eval_as(:user, "(current-principal)") == ~s("user")
      assert eval_as({:system, :cron}, "(current-principal)") == ~s("system:cron")
      {:ok, nobody} = Session.eval("(current-principal)")
      assert nobody == ~s("nobody")
    end

    test "with-edit-author is an attribution label and carries no authority" do
      code = ~s{(list (with-edit-author "user" (lambda () (current-principal)))
                      (with-edit-author "agent:pt-agent-b" (lambda () (current-principal)))
                      (with-edit-author #f (lambda () (current-principal)))
                      (current-principal))}

      assert eval_as(@agent, code) ==
               ~s{("agent:pt-agent-a" "agent:pt-agent-a" "agent:pt-agent-a" "agent:pt-agent-a")}

      # the author still labels edits, as before
      assert eval_as(@agent, ~s{(with-edit-author "user" (lambda () (current-edit-author)))}) == ~s("user")
    end

    test "with-edit-author inside a task or a timer forges nothing either" do
      eval!("(define *pt-forge* #f)")

      code = ~s{(with-edit-author "user"
                  (lambda ()
                    (task-await (task-spawn (lambda ()
                      (with-edit-author "user" (lambda () (current-principal))))))))}

      assert eval_as(@agent, code) == ~s("agent:pt-agent-a")

      eval_as(@agent, ~s{(with-edit-author "user"
        (lambda () (debounce! "pt-forge" 10 (lambda (x) (set! *pt-forge* (current-principal))) #f)))})

      wait_until(fn -> eval!("*pt-forge*") != "#f" end)
      assert eval!("*pt-forge*") == ~s("agent:pt-agent-a")
    end

    test "eval, apply and closures reach no setter" do
      code = ~s{(list (boundp 'set-principal!) (boundp 'principal-set!) (boundp 'with-principal)
                      (boundp 'process-put!) (boundp 'current-principal-set!)
                      (apply current-principal '())
                      (eval '(current-principal))
                      ((lambda (f) (f)) current-principal))}

      assert eval_as(@agent, code) ==
               ~s{(#f #f #f #f #f "agent:pt-agent-a" "agent:pt-agent-a" "agent:pt-agent-a")}
    end

    test "no Elixir primitive sets a principal from a Scheme value" do
      # every place that gives a process a principal is a host entry point
      # or hands on one the host already held. A new call site must be one
      # of these shapes, or this test names it for review.
      allowed = [
        ~r/Principal\.put\(principal\)/,
        ~r/Principal\.put\(st\.principal\)/,
        ~r/Principal\.put_agent\(slug\)/,
        # an agent's event handler: the editor's policy hand for that chat
        ~r/Principal\.put_policy\(slug\)/,
        ~r/Principal\.with\(principal, /,
        ~r/Principal\.bind\(principal, /,
        # host bookkeeping names its own source, a constant in the code
        ~r/Principal\.put\(\{:system, :[a-z_]+\}\)/
      ]

      user_entry = ["compos_ui/lib/compos/ui/editor_live.ex", "compos_ui/lib/compos/ui/mobile_live.ex"]
      apps = Path.expand("../../..", __DIR__)

      offenders =
        for file <- Path.wildcard(Path.join(apps, "*/lib/**/*.ex")),
            not String.ends_with?(file, "core/principal.ex"),
            {line, n} <- file |> File.read!() |> String.split("\n") |> Enum.with_index(1),
            line =~ ~r/Principal\.(put|with|bind|put_agent|put_policy)\(/,
            not Enum.any?(allowed, &(line =~ &1)),
            not (line =~ "Principal.put(:user)" and Enum.any?(user_entry, &String.ends_with?(file, &1))),
            do: "#{Path.relative_to(file, apps)}:#{n}: #{String.trim(line)}"

      assert offenders == []
    end
  end

  describe "the MCP tool lane" do
    # what Compos.Rpc.McpServer evaluates for a tools/call; its own socket
    # path is covered in compos_rpc's mcp_server_test.exs
    test "eval-scheme and eval-scheme-read act for the principal the host holds" do
      for tool <- ["eval-scheme", "eval-scheme-read"] do
        assert mcp_as(@agent, tool, "pt-agent-a") == ~s("agent:pt-agent-a")
      end
    end

    test "the author a call names gives it no principal" do
      for tool <- ["eval-scheme", "eval-scheme-read"] do
        assert mcp_as(@agent, tool, "pt-agent-b") == ~s("agent:pt-agent-a")
        assert mcp_as(nil, tool, "pt-agent-b") == ~s("nobody")
      end
    end
  end

  defp mcp_as(principal, tool, author) do
    args = Base.encode64(Jason.encode!(%{code: "(current-principal)"}))
    code = ~s{(mcp-proxy-call "#{tool}" "#{args}" "agent:#{author}")}
    run = fn -> Session.eval(code, nil, 30_000, {:rpc, self()}) end
    {:ok, b64} = if principal, do: Principal.with(principal, run), else: run.()
    b64 |> String.trim("\"") |> Base.decode64!()
  end

  describe "spawned work inherits the exact owner" do
    test "nested Scheme tasks" do
      code = ~s{(task-await (task-spawn (lambda ()
                  (list (current-principal)
                        (task-await (task-spawn (lambda ()
                          (task-await (task-spawn (lambda () (current-principal))))))))))) }

      assert eval_as(@agent, code) == ~s{("agent:pt-agent-a" "agent:pt-agent-a")}
      assert eval_as(@other, code) == ~s{("agent:pt-agent-b" "agent:pt-agent-b")}
    end

    test "a task-run! callback" do
      eval!("(define *pt-cb* #f)")
      eval_as(@agent, ~s{(task-run! (lambda () 1) (lambda (ok v) (set! *pt-cb* (current-principal))))})
      wait_until(fn -> eval!("*pt-cb*") != "#f" end)
      assert eval!("*pt-cb*") == ~s("agent:pt-agent-a")
    end

    test "debounce timers fire for whoever set them" do
      eval!("(define *pt-deb-a* #f) (define *pt-deb-u* #f) (define *pt-deb-n* #f)")
      eval_as(@agent, ~s{(debounce! "pt-deb-a" 10 (lambda (x) (set! *pt-deb-a* (current-principal))) #f)})
      eval_as(:user, ~s{(debounce! "pt-deb-u" 10 (lambda (x) (set! *pt-deb-u* (current-principal))) #f)})

      # a timer set inside a timer
      eval_as(@other, ~s{(debounce! "pt-deb-n1" 10
        (lambda (x) (debounce! "pt-deb-n2" 10 (lambda (y) (set! *pt-deb-n* (current-principal))) #f)) #f)})

      wait_until(fn ->
        eval!("(and *pt-deb-a* *pt-deb-u* *pt-deb-n* #t)") == "#t"
      end)

      assert eval!("*pt-deb-a*") == ~s("agent:pt-agent-a")
      assert eval!("*pt-deb-u*") == ~s("user")
      assert eval!("*pt-deb-n*") == ~s("agent:pt-agent-b")
    end

    test "a shell callback" do
      eval!("(define *pt-sh* #f)")

      eval_as(@agent, ~s{(shell-command->string "echo hi" "/tmp"
        (lambda (out) (set! *pt-sh* (list (current-principal) out))))})

      wait_until(fn -> eval!("*pt-sh*") != "#f" end, 10_000)
      assert eval!("(car *pt-sh*)") == ~s("agent:pt-agent-a")
    end

    test "an event listener runs its handler for whoever started it" do
      id = uid("pt-listen")
      topic = "test:" <> id
      on_exit(fn -> EventListeners.stop(id) end)

      eval!(~s{(begin (define *pt-el* #f)
                      (define (pt--el-handler l es) (set! *pt-el* (current-principal)) 'done))})

      # a spec cannot name its own principal: the caller's is stored
      :ok =
        Principal.with(@agent, fn ->
          EventListeners.start(%{
            id: id,
            topic: topic,
            handler: "pt--el-handler",
            quiet_ms: 10,
            max_wait_ms: 50,
            keep: false,
            principal: :user
          })
        end)

      Log.append(topic, {:sym, "ping"}, "x")
      wait_until(fn -> eval!("*pt-el*") != "#f" end)
      assert eval!("*pt-el*") == ~s("agent:pt-agent-a")
    end

    test "a deferred reply is answered by work that holds the deferring principal" do
      eval!("(define *pt-defer* #f)")

      code = ~s{(let ((tok (eval-defer!)))
                  (task-run! (lambda () 41)
                    (lambda (ok v)
                      (set! *pt-defer* (current-principal))
                      (eval-resolve! tok (+ v 1))))
                  'deferred)}

      assert eval_as(@agent, code) == "42"
      assert eval!("*pt-defer*") == ~s("agent:pt-agent-a")
    end
  end
end
