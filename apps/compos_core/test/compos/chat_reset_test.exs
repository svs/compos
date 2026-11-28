defmodule Compos.ChatResetTest do
  @moduledoc """
  What a chat's model change and revive open on the ACP transport.

  chat-reset and the chat locals are Scheme and live in
  scheme/stdlib/chat-mode/chat-reset-test.scm. These two stay here: they
  read what the Agent process opens on the transport.
  """

  use Compos.Case

test "C-c m on an ACP chat reconnects on the new model" do
    Compos.Test.FakeTransport.own!()
    Application.put_env(:compos_core, :acp_transport, Compos.Test.FakeTransport)

    on_exit(fn ->
      Application.delete_env(:compos_core, :acp_transport)
      Compos.Core.Agent.kill("zz9")
    end)

    eval!(~s{(begin
      (switch-to-buffer! (group-chat "modelg"))
      (set-mode! "chat-mode")
      (buffer-set-local! (current-buffer) 'agent-slug "zz9")
      (buffer-set-local! (current-buffer) 'agent-connector "claude-code")
      #t)})

    eval!(~s{(run-command "chat-set-model")})
    Enum.each(String.graphemes("claude-opus-5"), &Compos.Core.KeyDispatch.handle_key/1)
    Compos.Core.KeyDispatch.handle_key("RET")

    # a fresh session spawned on the connector, model pinned and shown
    assert_receive {:transport_open, _}, 1_000
    assert_receive {:transport_cmd, cmd}, 1_000
    assert cmd =~ "claude-agent-acp"
    assert eval!(~s{(buffer-local (current-buffer) 'agent-model)}) == ~s{"claude-opus-5"}
  end

  test "a stale cross-connector model is dropped on revive" do
    Compos.Test.FakeTransport.own!()
    Application.put_env(:compos_core, :acp_transport, Compos.Test.FakeTransport)

    on_exit(fn ->
      Application.delete_env(:compos_core, :acp_transport)
      Compos.Core.Agent.kill("zz8")
    end)

    eval!(~s{(begin
      (switch-to-buffer! (group-chat "staleg"))
      (set-mode! "chat-mode")
      (buffer-set-local! (current-buffer) 'agent-slug "zz8")
      (buffer-set-local! (current-buffer) 'agent-connector "claude-code")
      (buffer-set-local! (current-buffer) 'agent-model "gpt-5.6-luna")
      (agent-revive! "zz8")
      #t)})

    assert_receive {:transport_open, _}, 1_000
    assert eval!(~s{(buffer-local (current-buffer) 'agent-model)}) == "#f"
    assert eval!(~s{(buffer-local (current-buffer) 'agent-connector)}) == ~s{"claude-code"}
  end

  end
