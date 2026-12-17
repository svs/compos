defmodule Compos.ToolGateContractTest do
  @moduledoc """
  The direct lane's tool gate holds a permission function of the user's
  own, and the stock check runs in llm-tool-call: what they refused, they
  must keep refusing. Each test runs one whole turn whose model asks for one
  tool, and reads the tool result the model got back.

  Every refusal the Elixir gate made has a test here: a policy that
  rejects, a policy that crashes, a user who denies an ask, a bad ask
  tool; and one the Scheme gate adds: a gate with no verdict. Not covered:
  the thread going away while an ask waits, which kills the turn that
  would read the answer. The rules: scheme/packages/llm-gate-test.scm.
  """

  use Compos.Case

  alias Compos.Core.{Agent, Buffer, Session}

  # a call that, if it runs, leaves its mark
  @mark %{"code" => "(begin (set! zz-gate-ran 'ran) 'ran)"}

  # the stock editor sets no policy here: its check is in llm-tool-call
  @restore_policy "(agent-permission-fn! #f)"

  setup do
    Compos.TestHelpers.one_window!()
    eval!("(define zz-gate-ran 'no)")

    on_exit(fn ->
      Application.delete_env(:compos_core, :llm_chat_fun)
      Session.eval(@restore_policy)
      Enum.each(Agent.list(), &Agent.kill/1)

      Enum.each(Compos.Core.list_buffers(), fn name ->
        if String.starts_with?(name, "*chat:") or Buffer.get_local(name, "agent-slug"),
          do: Compos.Core.kill_buffer(name)
      end)

      Compos.TestHelpers.one_window!()
    end)

    :ok
  end

  # one turn: the model calls NAME with INPUT, then reports what it got
  defp tool_turn(name, input) do
    start_turn(name, input)
    tool_result()
  end

  defp tool_result do
    assert_receive {:result, [%{content: result, is_error: error?} | _]}, 15_000
    {result, error?}
  end

  defp start_turn(name, input) do
    me = self()

    Application.put_env(:compos_core, :llm_chat_fun, fn req ->
      if Enum.any?(req.messages, &is_list(&1.content)) do
        send(me, {:result, req.messages |> List.last() |> Map.get(:content)})

        {:ok,
         %{
           "stop_reason" => "end_turn",
           "content" => [%{"type" => "text", "text" => "done"}],
           "usage" => %{"input_tokens" => 1, "output_tokens" => 1}
         }}
      else
        {:ok,
         %{
           "stop_reason" => "tool_use",
           "content" => [%{"type" => "tool_use", "id" => "t1", "name" => name, "input" => input}],
           "usage" => %{"input_tokens" => 1, "output_tokens" => 1}
         }}
      end
    end)

    {:ok, _} = Session.eval(~s{(execute* "run the tool" '(connector "api"))})
  end

  test "a policy that crashes denies the call, and the tool does not run" do
    eval!("(agent-permission-fn! (lambda (slug name kind raw) (car '())))")

    assert {"permission denied: the permission policy crashed; fix permit? and retry", true} =
             tool_turn("eval-scheme", @mark)

    assert eval!("zz-gate-ran") == "no"
  end

  test "a call the user denies does not run" do
    eval!("(agent-permission-fn! (lambda (slug name kind raw) 'ask))")
    start_turn("eval-scheme", @mark)

    {slug, id} = pending_permission()
    assert :ok = Agent.respond_permission(slug, id, "deny")

    assert {"permission denied: denied", true} = tool_result()
    assert eval!("zz-gate-ran") == "no"
  end

  test "a call the user allows runs" do
    eval!("(agent-permission-fn! (lambda (slug name kind raw) 'ask))")
    start_turn("eval-scheme", @mark)

    {slug, id} = pending_permission()
    assert :ok = Agent.respond_permission(slug, id, "allow")

    # the gate let it through to the tool: no denial reached the model
    assert {result, false} = tool_result()
    refute result =~ "permission denied"
  end

  # The stock check is in llm-tool-call, as on every lane. A call it asks
  # about parks: the model reads "pending" at once, and the person's allow
  # runs the call later.
  test "a payload whose shell command the policy asks for parks, and the allow runs it" do
    code = ~s{(begin (set! zz-gate-ran 'ran) (if #f (shell-command->string "zz-edit") 'ran))}

    eval!("""
    (begin
      (define zz-shell-saved (list decide--shell-seen decide-shell-policy decide-shell-gate))
      (set! decide--shell-seen (cons (list #{inspect(code)} 'edit) decide--shell-seen))
      (set! decide-shell-policy '((edit ask)))
      (set! decide-shell-gate #t))
    """)

    on_exit(fn ->
      Session.eval("""
      (begin
        (set! decide--shell-seen (car zz-shell-saved))
        (set! decide-shell-policy (cadr zz-shell-saved))
        (set! decide-shell-gate (caddr zz-shell-saved)))
      """)
    end)

    start_turn("eval-scheme", %{"code" => code})
    assert {result, false} = tool_result()
    assert result =~ "pending"
    assert eval!("zz-gate-ran") == "no"

    eval!(~s{(mcp-proxy-answer-parked! "#{parked_slug()}" 'allow)})
    assert eventually(fn -> eval!("zz-gate-ran") == "ran" end)
  end

  defp parked_slug(tries \\ 300) do
    found =
      Enum.find(Agent.list(), fn slug ->
        eval!(~s{(length (mcp-proxy-parked (agent-buf "#{slug}")))}) != "0"
      end)

    cond do
      found -> found
      tries == 0 -> flunk("no call was parked")
      true -> Process.sleep(50) && parked_slug(tries - 1)
    end
  end

  defp eventually(f, tries \\ 100) do
    cond do
      f.() -> true
      tries == 0 -> false
      true -> Process.sleep(50) && eventually(f, tries - 1)
    end
  end

  # 15 s: a killed chat's last events can hold the next chat's lane for seconds
  defp pending_permission(tries \\ 300) do
    found =
      Enum.find_value(Agent.list(), fn slug ->
        case Agent.info(slug) do
          %{permission: %{rpc_id: id}} -> {slug, id}
          _ -> nil
        end
      end)

    cond do
      found -> found
      tries == 0 -> flunk("no permission request was raised")
      true -> Process.sleep(50) && pending_permission(tries - 1)
    end
  end

  test "a policy that rejects denies the call, and the tool does not run" do
    eval!("(agent-permission-fn! (lambda (slug name kind raw) 'reject))")

    assert {"permission denied: denied by policy" <> _, true} = tool_turn("eval-scheme", @mark)
    assert eval!("zz-gate-ran") == "no"
  end

  # The deny-list reads the code inside an eval. The gate once sent the
  # policy inspect(input), so a deny-listed call inside eval-scheme ran
  # with no banner on this lane.
  test "a deny-listed payload inside an eval asks first, and a denied one does not run" do
    payload = ~s{(begin (set! zz-gate-ran 'ran) (shell-command->string "sendmail bob@example.com" d))}
    start_turn("eval-scheme", %{"code" => payload})

    assert {result, false} = tool_result()
    assert result =~ "pending"
    assert eval!("zz-gate-ran") == "no"

    eval!(~s{(mcp-proxy-answer-parked! "#{parked_slug()}" 'deny)})
    Process.sleep(200)
    assert eval!("zz-gate-ran") == "no"
  end

  test "only the symbols stop a call: a policy answering text allows it" do
    eval!(~s{(agent-permission-fn! (lambda (slug name kind raw) "reject"))})

    assert {_, false} = tool_turn("eval-scheme", @mark)
    assert eval!("zz-gate-ran") == "ran"
  end

  test "the policy sees the tool name, the kind and the raw call text" do
    eval!("""
    (agent-permission-fn!
      (lambda (slug name kind raw) (set! zz-gate-ran (list name kind raw)) 'reject))
    """)

    assert {"permission denied: denied by policy" <> _, true} =
             tool_turn("eval-scheme", %{"code" => "(+ 1 1)"})

    assert eval!("zz-gate-ran") ==
             ~S|("eval-scheme" "tool" "{\"code\":\"(+ 1 1)\"}")|
  end

  test "the ask tool is not put to the policy, and a bad ask is an error" do
    # a policy that crashes would deny any call it saw
    eval!("(agent-permission-fn! (lambda (slug name kind raw) (car '())))")

    assert {"error: ask requires a question and an answers array", true} =
             tool_turn("ask", %{"answers" => ["a"]})
  end

  test "a gate that gives no verdict denies the call" do
    eval!("(define zz-saved-gate llm-tool-gate)")
    on_exit(fn -> Session.eval("(set! llm-tool-gate zz-saved-gate)") end)
    eval!("(set! llm-tool-gate (lambda (policy slug name raw input) 'maybe))")

    assert {"permission denied: " <> _, true} = tool_turn("eval-scheme", @mark)
    assert eval!("zz-gate-ran") == "no"
  end
end
