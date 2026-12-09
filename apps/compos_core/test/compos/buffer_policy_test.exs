defmodule Compos.BufferPolicyTest do
  # Application env is global: these tests change it, so they run alone.
  use ExUnit.Case, async: false

  alias Compos.Core.Buffer
  alias Compos.Core.Buffer.Policy

  @keys [
    :buffer_undo_limit,
    :buffer_edit_log_limit,
    :buffer_checkpoint_debounce,
    :buffer_provenance_batch_limit
  ]

  setup do
    saved = for k <- @keys, do: {k, Application.fetch_env(:compos_core, k)}

    on_exit(fn ->
      for {k, v} <- saved do
        case v do
          {:ok, v} -> Application.put_env(:compos_core, k, v)
          :error -> Application.delete_env(:compos_core, k)
        end
      end
    end)

    for k <- @keys, do: Application.delete_env(:compos_core, k)
    name = "policy-#{System.unique_integer([:positive])}"
    {:ok, _} = Compos.Core.create_buffer(name, text: "")
    [{pid, _}] = Registry.lookup(Compos.Core.BufferRegistry, name)
    {:ok, name: name, buffer: pid}
  end

  test "the limits keep their old defaults" do
    assert Policy.undo_limit() == 500
    assert Policy.edit_log_limit() == 500
    assert Policy.checkpoint_debounce() == 1_500
    assert Policy.provenance_batch_limit() == 200
  end

  test "the application env overrides a limit at runtime" do
    Application.put_env(:compos_core, :buffer_undo_limit, 7)
    Application.put_env(:compos_core, :buffer_checkpoint_debounce, 10)
    assert Policy.undo_limit() == 7
    assert Policy.checkpoint_debounce() == 10
    assert Policy.edit_log_limit() == 500
  end

  test "a running buffer trims its edit journal at the configured limit", %{
    name: name,
    buffer: buffer
  } do
    Application.put_env(:compos_core, :buffer_edit_log_limit, 2)
    for _ <- 1..5, do: Buffer.insert_at(name, 0, "x")

    state = :sys.get_state(buffer)
    assert state.edit_log_len <= 4
    assert length(state.edit_log) == state.edit_log_len
    assert Buffer.text(name) == "xxxxx"
  end

  test "a current state passes upgrade untouched", %{name: name, buffer: buffer} do
    Buffer.insert_at(name, 0, "a")
    before = :sys.get_state(buffer)
    assert Buffer.text(name) == "a"
    assert :sys.get_state(buffer) == before
  end

  test "a state from before the newer fields takes them at its next message", %{
    name: name,
    buffer: buffer
  } do
    :sys.replace_state(buffer, fn state ->
      Map.drop(state, [:narrow_range, :log_current, :props, :syntax, :syntax_edits])
    end)

    Buffer.insert_at(name, 0, "hi")
    assert Buffer.text(name) == "hi"

    state = :sys.get_state(buffer)
    assert %{narrow_range: nil, log_current: false, syntax: nil, syntax_edits: []} = state
    assert is_map(state.props)
  end
end
