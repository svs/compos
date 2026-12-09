defmodule Compos.CacheEconomicsTest do
  @moduledoc """
  R2's done-when: the api lane stops paying a surcharge for nothing.

  A prompt cache only pays if the prefix repeats. These tests hold the
  three things that used to move it every turn — the system prompt, the
  tool list, and the replayed history — and check that what a turn spends
  is recorded on every way out of it, not only the happy one.
  """

  use Compos.Case

  alias Compos.Core.{Agent, Buffer, Editor, ModelCatalog, Session}

  defp focus(buf),
    do: {:ok, _} = Session.eval(~s[(begin (switch-to-buffer! "#{buf}") (end-of-buffer!))])

  # a companion chat belongs to the frame's group, and a group's chat comes
  # back from its log: a group a test left the frame in revives that chat,
  # history and all, for the next test
  defp leave_groups! do
    Session.eval("""
    (begin (set-frame-local! 'current-group #f)
           (set-frame-local! 'previous-group #f)
           (set-frame-local! 'pinned-group #f))
    """)
  end

  setup do
    Editor.minibuffer_close()
    Compos.TestHelpers.one_window!()
    # a buffer created beside a grouped one joins its group: start beside none
    Editor.set_window_buffer("*scratch*")
    leave_groups!()

    on_exit(fn ->
      leave_groups!()
      Application.delete_env(:compos_core, :llm_chat_fun)
      Application.delete_env(:compos_core, :llm_req_opts)
      Application.delete_env(:compos_core, :llm_retry_base_ms)
      Application.delete_env(:compos_core, :llm_max_tokens)
      Enum.each(Agent.list(), &Agent.kill/1)

      Enum.each(Compos.Core.list_buffers(), fn name ->
        if String.starts_with?(name, "*chat") or String.starts_with?(name, "*doc") or
             Buffer.get_local(name, "agent-slug"),
           do: Compos.Core.kill_buffer(name)
      end)

      Compos.TestHelpers.one_window!()
    end)

    :ok
  end

  defp stub_chat(fun), do: Application.put_env(:compos_core, :llm_chat_fun, fun)

  defp reply(text, usage \\ %{"input_tokens" => 5, "output_tokens" => 2}) do
    {:ok,
     %{
       "stop_reason" => "end_turn",
       "content" => [%{"type" => "text", "text" => text}],
       "usage" => usage
     }}
  end

  defp api_chat(name) do
    {:ok, _} = Session.eval(~s{(execute* "" '(connector "api"))})
    _ = name
    "*chat:a1*"
  end

  # --- the prefix ------------------------------------------------------------

  test "editing a watched buffer does not move the system prompt" do
    me = self()
    stub_chat(fn req -> send(me, {:req, req}) && reply("ok") end)
    # first, so a failure below cannot leave the next test without tools
    on_exit(fn -> Session.eval("(set! chat-use-tools #t)") end)

    # a companion chat over one document, tools OFF: the branch that used
    # to inline the whole buffer into the system prompt
    # name the chat from the command's own result: picking it out of the
    # buffer list finds whichever *chat:* another test left behind
    chat =
      eval!(~s[(begin
        (buffer-create "*doc1*")
        (buffer-append! "*doc1*" "the first draft\\n")
        (switch-to-buffer! "*doc1*")
        (set! chat-use-tools #f)
        (run-command "chat-companion")
        (current-buffer))])
      |> String.trim(~s{"})

    # a group's chat may be revived from its log, named by its path
    assert eval!("(chat-buffer? \"" <> chat <> "\")") == "#t"
    # the stubbed wire is the api lane; the default connector is an ACP one
    eval!("(buffer-set-local! \"" <> chat <> "\" 'agent-connector \"api\")")

    focus(chat)
    type("read it")
    press(["RET"])
    assert_receive {:req, first}, 2_000
    # let the reply land before typing again: a turn that is still writing
    # its transcript moves the input region under the keystrokes
    assert eventually(fn -> Buffer.text(chat) =~ "ok" end)

    eval!(~s[(buffer-append! "*doc1*" "a second paragraph appeared\\n")])

    focus(chat)
    type("now read it again")
    press(["RET"])
    assert_receive {:req, second}, 2_000

    # THE invariant: the cached prefix did not move
    assert first.system == second.system

    # the system prompt holds no workspace: the document is named in the
    # Chat context block of the first user message (docs/PROMPTS.md)
    refute first.system =~ "*doc1*"
    refute first.system =~ "the first draft"
    assert first.messages |> List.first() |> Map.get(:content) =~ "*doc1*"

    # the edit moved nothing cached: the new turn is the only new text, and
    # the document's words reach the model through its tools, not the prompt
    last = second.messages |> List.last() |> Map.get(:content)
    assert last =~ "now read it again"
    refute last =~ "a second paragraph appeared"
  end

  test "switching between two group buffers does not move the system prompt" do
    me = self()
    stub_chat(fn req -> send(me, {:req, req}) && reply("ok") end)
    on_exit(fn -> Session.eval("(set! chat-use-tools #t)") end)

    # a group of TWO documents, tools OFF: the branch that enumerates the
    # members into the system prompt. group-docs orders them by MRU, so a
    # plain switch used to reorder the list and rewrite the prompt.
    chat =
      eval!(~s[(begin
        (buffer-create "*doc-a*")
        (buffer-append! "*doc-a*" "alpha draft\\n")
        (buffer-create "*doc-b*")
        (buffer-append! "*doc-b*" "beta draft\\n")
        ;; a group record, as the editor makes one: a legacy 'group local
        ;; set after the buffer exists may never be migrated into one
        (define *ce-docs-group* (group-record-create! "ce-docs-#{System.unique_integer([:positive])}"))
        (buffer-add-group! "*doc-a*" *ce-docs-group*)
        (buffer-add-group! "*doc-b*" *ce-docs-group*)
        (set! chat-use-tools #f)
        (switch-to-buffer! "*doc-a*")
        (run-command "chat-companion")
        (current-buffer))])
      |> String.trim(~s{"})

    # a group's chat may be revived from its log, named by its path
    assert eval!("(chat-buffer? \"" <> chat <> "\")") == "#t"
    # the stubbed wire is the api lane; the default connector is an ACP one
    eval!("(buffer-set-local! \"" <> chat <> "\" 'agent-connector \"api\")")

    # turn 1 with *doc-a* most recently used
    order1 = eval!(~s[(begin (switch-to-buffer! "*doc-a*") (group-docs *ce-docs-group*))])
    focus(chat)
    type("first")
    press(["RET"])
    assert_receive {:req, first}, 2_000
    assert eventually(fn -> Buffer.text(chat) =~ "ok" end)

    # turn 2 with *doc-b* most recently used — the MRU order flips
    order2 = eval!(~s[(begin (switch-to-buffer! "*doc-b*") (group-docs *ce-docs-group*))])
    focus(chat)
    type("second")
    press(["RET"])
    assert_receive {:req, second}, 2_000

    # the switch really reordered the members: the test is not vacuous
    refute order1 == "()"
    refute order1 == order2

    # the members ride the Chat context block of the first user message,
    # never the system prompt (docs/PROMPTS.md)
    refute first.system =~ "*doc-a*"
    refute first.system =~ "*doc-b*"
    assert first.messages |> List.first() |> Map.get(:content) =~ "*doc-a*"

    # THE invariant: the reorder did not move the cached prefix
    assert first.system == second.system
  end

  test "a chat freezes its tool list, says when it is stale, and refreshes on request" do
    me = self()
    stub_chat(fn req -> send(me, {:req, req}) && reply("ok") end)

    buf = api_chat("tools")
    eval!(~s[(buffer-set-local! "#{buf}" 'chat-presets '(compos))])
    focus(buf)
    type("hello")
    press(["RET"])
    assert_receive {:req, first}, 2_000
    assert eventually(fn -> Buffer.text(buf) =~ "ok" end)
    frozen = length(first.tools)
    assert frozen > 0

    # an MCP server finishing its handshake mid-chat, in miniature
    eval!(~s[(define-tool! 'a-late-arrival "registered mid-chat" '() (lambda (a) "hi"))])

    on_exit(fn ->
      Session.eval(
        ~s[(set! *llm-tools* (remove (lambda (t) (equal? (car t) 'a-late-arrival)) *llm-tools*))]
      )
    end)

    focus(buf)
    type("again")
    press(["RET"])
    assert_receive {:req, second}, 2_000
    assert eventually(fn -> Buffer.text(buf) =~ "again" end)

    # the running conversation kept the list it started with
    assert length(second.tools) == frozen
    refute Enum.any?(second.tools, &(&1.name == "a-late-arrival"))

    # ...and the chat knows the editor has moved on
    assert eventually(fn -> eval!("(chat-tools-stale? \"" <> buf <> "\")") == "#t" end)

    # adopting the new set is the user's call, and it costs one cache miss
    focus(buf)
    eval!(~s{(run-command "chat-refresh-tools")})
    assert eval!("(chat-tools-stale? \"" <> buf <> "\")") == "#f"

    focus(buf)
    type("third")
    press(["RET"])
    assert_receive {:req, third}, 2_000
    assert Enum.any?(third.tools, &(&1.name == "a-late-arrival"))
  end

  # --- what a turn costs -----------------------------------------------------

  test "a cancelled turn still reports its usage, attributed" do
    me = self()

    stub_chat(fn req ->
      if Enum.any?(req.messages, &is_list(&1.content)) do
        # round 2: hold the turn open so it can be cancelled mid-flight
        send(me, {:holding, self()})

        receive do
          :release -> :ok
        after
          5_000 -> :ok
        end

        reply("never seen")
      else
        {:ok,
         %{
           "stop_reason" => "tool_use",
           "content" => [
             %{
               "type" => "tool_use",
               "id" => "t1",
               "name" => "eval-scheme",
               "input" => %{"code" => "(+ 1 1)"}
             }
           ],
           "usage" => %{
             "input_tokens" => 400,
             "output_tokens" => 20,
             "cache_read_input_tokens" => 900
           }
         }}
      end
    end)

    buf = api_chat("cancel")
    focus(buf)
    type("run a tool then hang")
    press(["RET"])

    assert_receive {:holding, _task}, 2_000

    # chat-abort cancels the turn (C-RET is chat-send-next now)
    focus(buf)
    {:ok, _} = Compos.Core.Session.eval(~s{(with-current-buffer "#{buf}" (lambda () (run-command "chat-abort")))})
    assert eventually(fn -> match?(%{status: :idle}, Agent.info(slug_of("*chat:a1*"))) end)

    # the round that DID complete is reported: cancelling is not a refund
    slug = slug_of("*chat:a1*")
    assert eventually(fn -> Enum.any?(usage_reports(), &(&1["slug"] == slug)) end)
    report = usage_reports() |> Enum.filter(&(&1["slug"] == slug)) |> List.last()

    assert report["end"] == "cancelled"
    assert report["backend"] == "req-llm"
    assert report["usage"]["input_tokens"] == 400
    assert report["usage"]["cache_read_input_tokens"] == 900

    # the chat's own totals agree with the report
    assert eventually(fn ->
             eval!(~s{(plist-get (chat-usage-total "#{buf}") 'cache-read)}) == "900"
           end)
  end

  test "chat-cost states the hit rate, which is the number that matters" do
    stub_chat(fn _req ->
      reply("ok", %{
        "input_tokens" => 100,
        "output_tokens" => 10,
        "cache_read_input_tokens" => 900,
        "cache_creation_input_tokens" => 0
      })
    end)

    buf = api_chat("cost")
    focus(buf)
    type("hello")
    press(["RET"])
    assert eventually(fn -> Buffer.text(buf) =~ "ok" end)

    focus(buf)
    eval!(~s{(run-command "chat-cost")})
    echo = Editor.snapshot().echo

    assert echo =~ "900 read"
    # 900 cached against 1000 billed
    assert echo =~ "90% of input cached"
  end

  test "a reply cut off at the token limit says so" do
    stub_chat(fn _req ->
      {:ok,
       %{
         "stop_reason" => "max_tokens",
         "content" => [%{"type" => "text", "text" => "It begins and then"}],
         "usage" => %{"input_tokens" => 5, "output_tokens" => 4}
       }}
    end)

    buf = api_chat("truncated")
    focus(buf)
    type("write me an essay")
    press(["RET"])

    assert eventually(fn -> Buffer.text(buf) =~ "truncated" end)
    assert Buffer.text(buf) =~ "hit the model's output limit"
  end

  # --- the wire ---------------------------------------------------------------

  test "an overloaded provider is retried, not handed back to the user" do
    Application.put_env(:compos_core, :llm_retry_base_ms, 1)
    {:ok, counter} = Agent0.start()

    # req_llm's own retry off: the editor's retry is the one under test, and
    # req_llm's backs off for seconds
    Application.put_env(:compos_core, :llm_req_opts,
      max_retries: 0,
      req_http_options: [
        plug: fn conn ->
          n = Agent0.bump(counter)

          if n < 3 do
            # 529 is Anthropic for "overloaded" — req_llm does not retry it
            conn
            |> Plug.Conn.put_resp_content_type("application/json")
            |> Plug.Conn.resp(529, Jason.encode!(%{"error" => %{"message" => "overloaded"}}))
          else
            conn
            |> Plug.Conn.put_resp_content_type("application/json")
            |> Plug.Conn.resp(
              200,
              Jason.encode!(%{
                "id" => "msg_1",
                "type" => "message",
                "role" => "assistant",
                "model" => "claude-sonnet-5",
                "content" => [%{"type" => "text", "text" => "through at last"}],
                "stop_reason" => "end_turn",
                "usage" => %{"input_tokens" => 3, "output_tokens" => 3}
              })
            )
          end
        end
      ]
    )

    # keys.scm owns the chain: a provider with no registered key is an
    # error, not a fallback to the environment
    {:ok, _} = Session.eval(~s{(register-llm-key! 'anthropic "sk-test")})

    on_exit(fn -> Session.eval(~s{(set! *llm-keys* '())}) end)

    assert {:ok, text} = Compos.Core.LLM.request("are you there")
    assert text =~ "through at last"
    # two refusals, then the answer — the user never resent anything
    assert Agent0.value(counter) == 3
  end

  # --- the catalog ------------------------------------------------------------

  test "max_tokens comes from the model catalog, not a flat guess" do
    :persistent_term.put(:compos_llmdb, %{
      "anthropic" => %{
        "models" => %{"claude-sonnet-5" => %{"limit" => %{"output" => 64_000}}}
      }
    })

    on_exit(fn -> :persistent_term.erase(:compos_llmdb) end)

    # the figure is the bundled catalog's, whatever it says this release;
    # the assertion is that every spelling reads the same entry and an
    # unknown model reads nothing
    n = ModelCatalog.max_tokens("claude-sonnet-5")
    assert is_integer(n) and n > 0
    assert ModelCatalog.max_tokens("anthropic:claude-sonnet-5") == n
    assert ModelCatalog.max_tokens("openrouter:anthropic/claude-sonnet-5") == n
    assert ModelCatalog.max_tokens("no-such-model") == nil
  end

  defp eventually(fun, tries \\ 40) do
    cond do
      fun.() ->
        true

      tries == 0 ->
        false

      true ->
        Process.sleep(50)
        eventually(fun, tries - 1)
    end
  end
end

defmodule Agent0 do
  @moduledoc "A counter the plug can bump from whatever process Finch runs it in."
  def start, do: Elixir.Agent.start_link(fn -> 0 end)
  def bump(pid), do: Elixir.Agent.get_and_update(pid, fn n -> {n + 1, n + 1} end)
  def value(pid), do: Elixir.Agent.get(pid, & &1)
end
