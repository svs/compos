defmodule Compos.HumanHandTest do
  @moduledoc """
  Step 2 of docs/PERMISSIONS.md: the host-only human hand. A card and a
  question are answered by the user (a key, a click, a phone tap: the
  `:user` principal), or by the chat's own policy handler; an agent, its
  task, its timer, a child and a sibling are refused in Elixir, on their own
  card and on another chat's. Each card carries the hash of its exact act,
  and an answer that names a hash answers only the card that still holds it.

  The cards come from the direct lane: a stubbed model asks for one tool,
  and a policy that says ask raises the card.
  """

  use Compos.Case

  alias Compos.Core.{Agent, Buffer, Principal, Session}

  # the mark goes through a function of the editor: the agent's own set!
  # would stay in its room, unseen here
  @mark %{"code" => "(begin (zz-hh-mark!) 'ran)"}

  @restore_policy """
  (agent-permission-fn!
    (lambda (slug name kind raw)
      (let* ((buf (agent-buf slug)) (v (permit? buf name kind raw)))
        (cond ((equal? v 'reject) 'reject) ((equal? v 'ask) 'ask) (else 'allow)))))
  """

  setup do
    Compos.TestHelpers.one_window!()
    eval!("(define zz-hh-ran 'no)")
    eval!("(define (zz-hh-mark!) (set! zz-hh-ran 'ran))")
    eval!("(agent-permission-fn! (lambda (slug name kind raw) 'ask))")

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

  defp eval_as(principal, code) do
    {:ok, printed} = Principal.with(principal, fn -> Session.eval(code) end)
    printed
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

    {:ok, _} = Principal.with(:user, fn -> Session.eval(~s{(execute* "run the tool" '(connector "api"))}) end)
  end

  defp tool_result do
    assert_receive {:result, [%{content: result, is_error: error?} | _]}, 15_000
    {result, error?}
  end

  defp pending(field, tries \\ 300) do
    found =
      Enum.find_value(Agent.list(), fn slug ->
        case Agent.info(slug) do
          %{^field => %{} = card} -> {slug, card}
          _ -> nil
        end
      end)

    cond do
      found -> found
      tries == 0 -> flunk("no #{field} was raised")
      true -> Process.sleep(50) && pending(field, tries - 1)
    end
  end

  defp still_pending?(slug, id), do: match?(%{permission: %{rpc_id: ^id}}, Agent.info(slug))

  defp respond_code(slug, id, option), do: ~s{(agent-permission-respond! "#{slug}" #{id} "#{option}")}

  test "an agent, its task, its timer, a child and a sibling are refused, on its own card and another's" do
    start_turn("eval-scheme", @mark)
    {slug, %{rpc_id: id}} = pending(:permission)
    me = {:agent, slug}

    for p <- [me, {:agent, "zz-hh-sibling"}, {:agent, slug <> "-child"}, {:system, :cron},
              {:system, {:policy, "zz-hh-sibling"}}, :nobody] do
      assert {:error, {:not_user, _}} = Principal.with(p, fn -> Agent.respond_permission(slug, id, "allow") end)
      assert eval_as(p, "(ignore-errors (lambda () #{respond_code(slug, id, "allow")} 'answered))") == "#f"
    end

    # its task, and a task in its task
    task = ~s{(task-await (task-spawn (lambda () (task-await (task-spawn (lambda ()
               (ignore-errors (lambda () #{respond_code(slug, id, "allow")} 'answered))))))))}

    assert eval_as(me, task) == "#f"

    # its timer: fires later, still as the agent
    eval!("(define zz-hh-timer 'waiting)")

    eval_as(me, ~s{(debounce! "zz-hh-timer" 10 (lambda (x)
      (set! zz-hh-timer (or (ignore-errors (lambda () #{respond_code(slug, id, "allow")} 'answered)) 'refused))) #f)})

    wait_until(fn -> eval!("zz-hh-timer") != "waiting" end)
    assert eval!("zz-hh-timer") == "refused"

    # the refusal names who asked, and says only the user answers
    {:ok, text} = Principal.with(me, fn -> Session.eval(respond_code(slug, id, "allow")) end) |> catch_text()
    assert text =~ "only the user answers a card"

    # nothing answered it, and nothing ran
    assert still_pending?(slug, id)
    assert eval!("zz-hh-ran") == "no"

    # the user's key answers it
    assert :ok = Principal.with(:user, fn -> Agent.respond_permission(slug, id, "allow") end)
    assert {result, false} = tool_result()
    refute result =~ "permission denied"
  end

  test "the user's key command answers the card shown in the chat" do
    start_turn("eval-scheme", @mark)
    {slug, %{rpc_id: id}} = pending(:permission)
    buf = Agent.info(slug).buffer

    # the agent cannot press the key for itself
    assert eval_as({:agent, slug}, ~s{(ignore-errors (lambda () (with-current-buffer "#{buf}"
              (lambda () (run-command "agent-permission-allow"))) 'pressed))}) =~ ~r/#f|pressed/
    assert still_pending?(slug, id)

    eval_as(:user, ~s{(with-current-buffer "#{buf}" (lambda () (run-command "agent-permission-deny")))})
    assert {"permission denied: denied", true} = tool_result()
    assert eval!("zz-hh-ran") == "no"
  end

  test "the chat's own policy handler answers its card, and no other chat's" do
    start_turn("eval-scheme", @mark)
    {slug, %{rpc_id: id}} = pending(:permission)

    assert {:error, {:not_user, "system:policy:zz-hh-other"}} =
             Principal.with({:system, {:policy, "zz-hh-other"}}, fn -> Agent.respond_permission(slug, id, "deny") end)

    assert :ok = Principal.with({:system, {:policy, slug}}, fn -> Agent.respond_permission(slug, id, "deny") end)
    assert {"permission denied: denied", true} = tool_result()
  end

  test "a card is locked to its act: a hash answers only the card that still holds it" do
    start_turn("eval-scheme", @mark)
    {slug, %{rpc_id: id, hash: hash}} = pending(:permission)
    assert hash =~ ~r/^[0-9a-f]{32}$/

    # agent-info shows the lock, as the chat's card does
    assert eval!(~s{(plist-get (plist-get (agent-info "#{slug}") 'permission) 'hash)}) == ~s("#{hash}")

    assert {:error, :card_changed} =
             Principal.with(:user, fn -> Agent.respond_permission(slug, id, "allow", String.duplicate("0", 32)) end)

    assert still_pending?(slug, id)
    assert eval!("zz-hh-ran") == "no"

    assert :ok = Principal.with(:user, fn -> Agent.respond_permission(slug, id, "deny", hash) end)
    assert {"permission denied: denied", true} = tool_result()

    # a late answer to a card already resolved stays a no-op
    assert :ok = Principal.with(:user, fn -> Agent.respond_permission(slug, id, "allow", hash) end)
  end

  test "the same act hashes the same, and another act does not" do
    ev = fn raw -> [{:sym, "type"}, {:sym, "permission"}, {:sym, "rpc-id"}, 1, {:sym, "title"}, "Run", {:sym, "raw"}, raw] end

    assert Compos.Core.HumanHand.card_hash(ev.(~s({"command":"git status"}))) ==
             Compos.Core.HumanHand.card_hash(ev.(~s({"command":"git status"})))

    refute Compos.Core.HumanHand.card_hash(ev.(~s({"command":"git status"}))) ==
             Compos.Core.HumanHand.card_hash(ev.(~s({"command":"git push --force origin main"})))
  end

  test "a card nobody answers times out as a denial" do
    start_turn("eval-scheme", @mark)
    {slug, %{rpc_id: _id}} = pending(:permission)

    Agent.permission_deadline(slug, 50)
    assert {"permission denied: " <> _, true} = tool_result()
    assert eval!("zz-hh-ran") == "no"
  end

  test "a question is the user's to answer too" do
    start_turn("ask", %{"question" => "which way?", "answers" => ["left", "right"]})
    {slug, %{id: qid}} = pending(:question)

    assert {:error, {:not_user, _}} =
             Principal.with({:agent, slug}, fn -> Agent.respond_question(slug, qid, "left") end)

    assert eval_as({:agent, slug}, ~s{(ignore-errors (lambda () (agent-question-respond! "#{slug}" #{qid} "left") 'answered))}) ==
             "#f"

    assert :ok = Principal.with(:user, fn -> Agent.respond_question(slug, qid, "right") end)
    assert {result, false} = tool_result()
    assert result =~ "right"
  end

  defp catch_text({:ok, v}), do: {:ok, v}
  defp catch_text({:error, e}) when is_binary(e), do: {:ok, e}
  defp catch_text({:error, e}), do: {:ok, inspect(e)}
  defp catch_text(other), do: {:ok, inspect(other)}

end
