defmodule Compos.BufferViewTest do
  @moduledoc """
  The buffer read model (`Compos.Core.BufferView`).

  A live buffer publishes one public ETS row, and every reader takes that row
  instead of sending the buffer a message. The tests here hold the two facts
  that make the row safe to trust: it never lags the process that owns it,
  and a reader gets an answer even when that process cannot reply.
  """

  use ExUnit.Case, async: false

  alias Compos.Core.{Buffer, BufferStore, BufferView, Editor}

  setup do
    name = "*view-#{System.unique_integer([:positive])}*"
    {:ok, ^name} = Compos.Core.create_buffer(name, text: "hello\nworld\n")
    on_exit(fn -> Compos.Core.kill_buffer(name) end)
    %{name: name}
  end

  defp view!(name) do
    {:ok, view} = BufferView.fetch(name)
    view
  end

  describe "the row follows the buffer" do
    test "a new buffer publishes before anyone can ask", %{name: name} do
      view = view!(name)
      assert BufferView.text(view) == "hello\nworld\n"
      assert view.size == 12
      assert view.version == 0
    end

    test "an insert lands in the row", %{name: name} do
      Buffer.goto(name, 0)
      Buffer.insert(name, "say ")

      view = view!(name)
      assert BufferView.text(view) == "say hello\nworld\n"
      assert view.size == 16
      assert view.point == 4
      assert view.version == Buffer.version(name)
    end

    test "a delete lands in the row", %{name: name} do
      Buffer.delete_range(name, 0, 6)
      assert BufferView.text(view!(name)) == "world\n"
      assert view!(name).size == 6
    end

    test "point, mark, and read-only land in the row", %{name: name} do
      Buffer.goto(name, 3)
      Buffer.set_mark(name, 7)
      Buffer.set_read_only(name, true)

      view = view!(name)
      assert view.point == 3
      assert view.mark == 7
      assert view.read_only
    end

    test "locals, overlays, and folds land in the row", %{name: name} do
      Buffer.set_local(name, "mode-name", "Fundamental")
      Buffer.set_overlays(name, "test", [{0, 5, "f-keyword"}])
      Buffer.set_hidden(name, "test", [{1, 3}])

      view = view!(name)
      assert view.locals["mode-name"] == "Fundamental"
      assert view.overlay_gen == Buffer.overlay_gen(name)

      # the row keeps the per-tag trees; the reader flattens them
      assert Map.keys(view.overlays) == ["test"]
      assert Compos.Core.Itree.to_list(view.overlays["test"]) == [{0, 5, "f-keyword"}]
      assert BufferView.overlays(view) == [{0, 5, "f-keyword"}]
      assert BufferView.hidden(view) == [{1, 3}]
      assert Buffer.overlays(name) == [{0, 5, "f-keyword"}]
      assert Buffer.hidden(name) == [{1, 3}]
    end

    test "narrowing lands in the row and old hot-loaded rows stay wide", %{name: name} do
      old_view = name |> view!() |> Map.delete(:narrow_range)
      assert BufferView.snapshot_of(old_view, nil).narrow_range == nil

      :ok = Buffer.narrow(name, 6, 11)
      assert view!(name).narrow_range == {6, 11}
      assert Buffer.render_snapshot(name).narrow_range == {6, 11}
    end

    test "the row is written before the write is answered", %{name: name} do
      # A caller that writes and then reads must never see the state it
      # replaced. The publish runs inside the callback, so the ETS row is
      # current by the time `insert` returns.
      for i <- 1..50 do
        Buffer.append(name, "#{i}\n")
        assert BufferView.text(view!(name)) == Buffer.text(name)
      end
    end

    test "the row is current before the change event announces it", %{name: name} do
      # A subscriber wakes on the event and reads the row without asking the
      # buffer. If the row were written after the send, a client could paint
      # one edit behind and stay there, because no further event would come.
      Compos.Core.Events.subscribe(name)

      writer = spawn_link(fn -> for i <- 1..200, do: Buffer.append(name, "#{i}\n") end)

      for _ <- 1..200 do
        assert_receive {:buffer_change, ^name, %{version: announced}}, 2_000
        {:ok, view} = BufferView.fetch(name)

        assert view.version >= announced,
               "row is at version #{view.version}, behind the announced #{announced}"
      end

      Compos.Core.Events.unsubscribe(name)
      Process.unlink(writer)
    end

    test "a save clears modified in the row", %{name: name} do
      path = Path.join(System.tmp_dir!(), "view-save-#{System.unique_integer([:positive])}.txt")
      on_exit(fn -> File.rm(path) end)

      Buffer.append(name, "x")
      assert view!(name).modified

      {:ok, ^path} = Buffer.save(name, path)
      refute view!(name).modified
      assert view!(name).path == path
    end
  end

  describe "reads do not need the process" do
    test "a suspended buffer still renders", %{name: name} do
      [{pid, _}] = Registry.lookup(Compos.Core.BufferRegistry, name)

      # This is the whole point of the read model. A buffer busy with a
      # reparse, a checkpoint or a save cannot answer, and before the row
      # existed every reader waited on it - including the Editor, which
      # holds the entire editor while it renders.
      :sys.suspend(pid)

      try do
        assert Buffer.text(name) == "hello\nworld\n"
        assert Buffer.point(name) == 0
        assert Buffer.byte_size(name) == 12
        assert Buffer.locals(name)["mode-name"] == nil
        assert Buffer.render_snapshot(name).text == "hello\nworld\n"

        # and the process really is unable to answer
        catch_exit(GenServer.call(pid, :text, 50))
      after
        :sys.resume(pid)
      end
    end

    test "a suspended buffer does not stall the editor", %{name: name} do
      Editor.set_window_buffer(name)
      [{pid, _}] = Registry.lookup(Compos.Core.BufferRegistry, name)
      :sys.suspend(pid)

      try do
        state = Editor.render_state()
        assert render_text(state.tree, name) == "hello\nworld\n"
      after
        :sys.resume(pid)
        Editor.set_window_buffer("*scratch*")
      end
    end
  end

  describe "the row matches the process" do
    test "render_snapshot reads the same either way", %{name: name} do
      Buffer.goto(name, 8)
      Buffer.set_local(name, "mode-name", "Text")
      Buffer.set_overlays(name, "t", [{0, 3, "f-string"}])

      [{pid, _}] = Registry.lookup(Compos.Core.BufferRegistry, name)
      from_row = Buffer.render_snapshot(name)
      from_process = GenServer.call(pid, {:render_snapshot, nil})

      assert from_row == from_process
    end

    test "a per-window point wins over the buffer point", %{name: name} do
      Buffer.set_win_point(name, 77, 6)

      assert Buffer.render_snapshot(name, 77).point == 6
      assert Buffer.render_snapshot(name, 77).line == 2
      assert Buffer.render_snapshot(name).point == Buffer.point(name)
    end

    test "a stored point past the end is clamped on read", %{name: name} do
      Buffer.set_win_point(name, 78, 11)
      Buffer.delete_range(name, 0, 10)

      assert Buffer.render_snapshot(name, 78).point <= Buffer.byte_size(name)
    end
  end

  describe "the row's lifetime" do
    test "a rename moves the row and leaves nothing behind", %{name: name} do
      renamed = name <> "-renamed"
      :ok = Buffer.rename(name, renamed, nil)
      on_exit(fn -> Compos.Core.kill_buffer(renamed) end)

      assert BufferView.fetch(name) == :error
      assert BufferView.text(view!(renamed)) == "hello\nworld\n"
      assert view!(renamed).name == renamed
    end

    test "a dead buffer keeps a dormant row, and the text reads from its checkpoint" do
      name = "*view-dormant-#{System.unique_integer([:positive])}*"
      {:ok, ^name} = Compos.Core.create_buffer(name, text: "persisted")
      on_exit(fn -> BufferStore.forget(name) end)

      [{pid, _}] = Registry.lookup(Compos.Core.BufferRegistry, name)
      ref = Process.monitor(pid)
      Buffer.checkpoint_now(name)
      GenServer.stop(pid, :normal)
      assert_receive {:DOWN, ^ref, :process, ^pid, _}

      # the registry drops its own entry on its own monitor, so a moment
      # after ours; the row settles and the entry goes, in whichever order
      wait_until(fn ->
        match?({:ok, %{live: false}}, BufferView.fetch(name)) and not Buffer.exists?(name)
      end)

      assert BufferView.field(name, :size) == {:ok, 9}
      assert Buffer.text(name) == "persisted"
      refute Buffer.exists?(name)
    end

    test "a crash of the model heals, and no buffer dies with it", %{name: name} do
      [{buffer, _}] = Registry.lookup(Compos.Core.BufferRegistry, name)
      view = Process.whereis(BufferView)
      ref = Process.monitor(view)
      Process.exit(view, :kill)
      assert_receive {:DOWN, ^ref, :process, ^view, :killed}

      # the buffer that owned a row is still alive and still answering
      assert Process.alive?(buffer)
      assert Buffer.text(name) == "hello\nworld\n"

      # and the row comes back without waiting for the next edit
      wait_until(fn -> match?({:ok, _}, BufferView.fetch(name)) end)
      assert BufferView.text(view!(name)) == "hello\nworld\n"

      # the adopted buffer is watched again, so its row still goes when it does
      other = "*view-adopted-#{System.unique_integer([:positive])}*"
      {:ok, ^other} = Compos.Core.create_buffer(other, text: "x")
      Compos.Core.kill_buffer(other)
      wait_until(fn -> BufferView.fetch(other) == :error end)
    end

    test "a Ref reads through the row", %{name: name} do
      ref = Buffer.ref(name)
      assert {:ok, view} = BufferView.fetch(ref)
      assert view.name == name
      assert Buffer.text(ref) == "hello\nworld\n"
    end

    test "a Ref follows a rename through the row", %{name: name} do
      ref = Buffer.ref(name)
      renamed = name <> "-moved"
      :ok = Buffer.rename(name, renamed, nil)
      on_exit(fn -> Compos.Core.kill_buffer(renamed) end)

      assert {:ok, view} = BufferView.fetch(ref)
      assert view.name == renamed
    end
  end

  defp render_text(%{type: :split, children: children}, name),
    do: Enum.find_value(children, &render_text(&1, name))

  defp render_text(%{type: :leaf, buffer: buffer, text: text}, name),
    do: if(buffer == name, do: text)

  defp wait_until(fun, tries \\ 100) do
    cond do
      fun.() -> :ok
      tries == 0 -> flunk("condition never held")
      true -> Process.sleep(10) && wait_until(fun, tries - 1)
    end
  end

  describe "a field read" do
    test "copies the one field, not the row", %{name: name} do
      Buffer.set_local(name, "agent-overlays", Enum.map(1..2000, &[&1, &1 + 1, "f"]))
      Buffer.set_local(name, "small", 1)

      assert {:ok, 0} = BufferView.field(name, :point)
      assert {:ok, %{"small" => 1}} = BufferView.field(name, :locals)
      assert Buffer.get_local(name, "small") == 1

      # the projection copies the field alone: the row is far larger
      {:ok, view} = BufferView.fetch(name)

      assert :erts_debug.flat_size(view) >
               10 * :erts_debug.flat_size(BufferView.field(name, :version))
    end

    test "a name without a row reads as :error" do
      assert BufferView.field("*no-such-view-#{System.unique_integer()}*", :locals) == :error
      assert BufferView.field(:not_a_name, :locals) == :error
    end

    test "a key the row lacks reads as :error", %{name: name} do
      assert BufferView.field(name, :no_such_field) == :error
    end
  end

  describe "a local read" do
    test "copies the one local, not the whole locals map", %{name: name} do
      Buffer.set_local(name, "chat-block-index", Enum.map(1..2000, &[&1, &1 + 1, "tool"]))
      Buffer.set_local(name, "mode-name", "chat-mode")

      assert {:ok, "chat-mode"} = BufferView.local(name, "mode-name")
      assert Buffer.get_local(name, "mode-name") == "chat-mode"

      big = :erts_debug.flat_size(elem(BufferView.field(name, :locals), 1))
      small = :erts_debug.flat_size(elem(BufferView.local(name, "mode-name"), 1))
      assert big > 10 * small
    end

    test "a name without a row reads as :error" do
      assert BufferView.local("*no-such-view-#{System.unique_integer()}*", "mode-name") == :error
      assert BufferView.local(:not_a_name, "mode-name") == :error
    end

    test "a local the row lacks reads as :absent", %{name: name} do
      Buffer.set_local(name, "mode-name", "chat-mode")
      assert BufferView.local(name, "no-such-local") == :absent
    end

    test "a buffer with no locals set at all reads as :absent", %{name: name} do
      assert BufferView.local(name, "mode-name") == :absent
      assert Buffer.get_local(name, "mode-name") == nil
    end
  end

  # A large local lives in its own row. The buffer's row holds a stand-in,
  # so a read of point or of a small local copies neither the large value
  # nor the row it used to swell; every reader still sees the value.
  test "a large local lives in its own row and every reader still sees it", %{name: name} do
    big = for i <- 1..2000, do: ["block", i, String.duplicate("x", 20)]
    Buffer.set_local(name, "big-tree", big)
    Buffer.set_local(name, "small", 7)

    [{^name, row}] = :ets.lookup(BufferView.table(), name)
    assert BufferView.big_ref?(row.locals["big-tree"])
    assert row.locals["small"] == 7
    assert :erlang.external_size(row) < 16_384

    assert Buffer.get_local(name, "big-tree") == big
    assert Buffer.get_local(name, "small") == 7
    assert Buffer.locals(name)["big-tree"] == big
    assert Buffer.text(name) == "hello\nworld\n"
    assert BufferView.snapshot(name).locals["big-tree"] == big

    # a lazy snapshot keeps the stand-in, and equal stand-ins name one value
    lazy = BufferView.snapshot(name, nil, ["big-tree"]).locals["big-tree"]
    assert BufferView.big_ref?(lazy)
    assert BufferView.big_value(lazy) == big
    Buffer.set_local(name, "small", 8)
    assert BufferView.snapshot(name, nil, ["big-tree"]).locals["big-tree"] == lazy

    # a new value gets a new stand-in; a small value leaves no row behind
    Buffer.set_local(name, "big-tree", big ++ [["one", "more"]])
    refute BufferView.snapshot(name, nil, ["big-tree"]).locals["big-tree"] == lazy
    Buffer.set_local(name, "big-tree", 1)
    assert Buffer.get_local(name, "big-tree") == 1
    assert :ets.lookup(BufferView.table(), {:big_local, name, "big-tree"}) == []
    assert :ets.lookup(BufferView.big_table(), {:big_local, name, "big-tree"}) == []
  end

  test "a large local is stored once in big_table, not duplicated in the buffer heap, and survives BufferView restart and rename", %{name: name} do
    big = for i <- 1..2000, do: ["block", i, String.duplicate("x", 20)]
    Buffer.set_local(name, "big-tree", big)

    [{pid, _}] = Registry.lookup(Compos.Core.BufferRegistry, name)
    state = :sys.get_state(pid)
    assert BufferView.big_ref?(state.locals["big-tree"])
    assert [{_, ^big}] = :ets.lookup(BufferView.big_table(), {:big_local, name, "big-tree"})

    # survives BufferView restart
    view = Process.whereis(BufferView)
    Process.exit(view, :kill)
    wait_until(fn -> Process.whereis(BufferView) not in [nil, view] end)
    wait_until(fn -> match?({:ok, _}, BufferView.fetch(name)) end)
    assert Buffer.get_local(name, "big-tree") == big

    # rename moves the big row cleanly
    renamed = name <> "-moved"
    :ok = Buffer.rename(name, renamed, nil)
    on_exit(fn -> Compos.Core.kill_buffer(renamed) end)
    assert Buffer.get_local(renamed, "big-tree") == big
    assert :ets.lookup(BufferView.big_table(), {:big_local, name, "big-tree"}) == []
    assert [{_, ^big}] = :ets.lookup(BufferView.big_table(), {:big_local, renamed, "big-tree"})
    assert BufferView.big_keys(name) == %{}
    assert %{"big-tree" => _} = BufferView.big_keys(renamed)
  end

  defp big_term, do: for(i <- 1..2000, do: ["block", i, String.duplicate("x", 20)])

  describe "large-local bookkeeping" do
    test "a kill drops every large row and the record of stand-ins", %{name: name} do
      Buffer.set_local(name, "big-tree", big_term())
      assert %{"big-tree" => ref} = BufferView.big_keys(name)
      assert BufferView.big_ref?(ref)

      Compos.Core.kill_buffer(name)
      wait_until(fn -> BufferView.fetch(name) == :error end)

      assert :ets.lookup(BufferView.big_table(), {:big_local, name, "big-tree"}) == []
      assert BufferView.big_keys(name) == %{}
    end

    test "forget drops the large rows of the name it leaves" do
      name = "*view-forget-#{System.unique_integer([:positive])}*"
      BufferView.put(%{name: name, id: "id-" <> name, locals: %{"big" => big_term()}})
      assert %{"big" => _} = BufferView.big_keys(name)

      BufferView.forget(name)
      assert :ets.lookup(BufferView.big_table(), {:big_local, name, "big"}) == []
      assert BufferView.big_keys(name) == %{}
      assert BufferView.fetch(name) == :error
    end

    test "a large value published without its stand-in gets one, and is stored once" do
      name = "*view-bypass-#{System.unique_integer([:positive])}*"
      on_exit(fn -> BufferView.forget(name) end)
      big = big_term()
      view = %{name: name, id: "id-" <> name, locals: %{"big" => big, "small" => 1}}

      BufferView.put(view)
      [{^name, row}] = :ets.lookup(BufferView.table(), name)
      ref = row.locals["big"]
      assert BufferView.big_ref?(ref)
      assert row.locals["small"] == 1
      assert BufferView.big_value(ref) == big

      # the same value again keeps its stand-in and is not written again:
      # a row removed behind its back stays removed
      :ets.delete(BufferView.big_table(), {:big_local, name, "big"})
      :ets.insert(BufferView.big_table(), {{:big_local, name, "big"}, :marker})
      BufferView.put(view)
      [{^name, row}] = :ets.lookup(BufferView.table(), name)
      assert row.locals["big"] == ref
      assert BufferView.big_value(ref) == :marker

      # a new value gets a new stand-in and its own row
      BufferView.put(%{view | locals: %{"big" => big ++ [["one", "more"]]}})
      [{^name, row}] = :ets.lookup(BufferView.table(), name)
      refute row.locals["big"] == ref
      assert BufferView.big_value(row.locals["big"]) == big ++ [["one", "more"]]

      # a large local that leaves the map takes its row with it
      BufferView.put(%{view | locals: %{"small" => 2}})
      assert :ets.lookup(BufferView.big_table(), {:big_local, name, "big"}) == []
      assert BufferView.big_keys(name) == %{}
    end

    test "the publishing process keeps no bookkeeping of its own", %{name: name} do
      Buffer.set_local(name, "big-tree", big_term())
      BufferView.put(%{name: name <> "-p", id: "id-p" <> name, locals: %{"big" => big_term()}})
      on_exit(fn -> BufferView.forget(name <> "-p") end)

      [{pid, _}] = Registry.lookup(Compos.Core.BufferRegistry, name)
      own = for {{BufferView, _, _}, _} = e <- Process.get(), do: e
      {:dictionary, dict} = Process.info(pid, :dictionary)
      theirs = for {{BufferView, _, _}, _} = e <- dict, do: e
      assert own == []
      assert theirs == []
    end
  end

  describe "the large-locals table" do
    alias Compos.Core.BufferView.BigTable

    test "is owned by a supervised holder" do
      pid = Process.whereis(BigTable)
      assert is_pid(pid)
      assert :ets.info(BufferView.big_table(), :owner) == pid

      assert Enum.any?(Supervisor.which_children(Compos.Core.Supervisor), fn {id, child, _, _} ->
               id == BigTable and child == pid
             end)
    end

    test "without its holder, the first caller starts one, and the supervised one comes back" do
      :ok = Supervisor.terminate_child(Compos.Core.Supervisor, BigTable)
      assert :ets.whereis(:compos_buffer_big) == :undefined

      # a failure part way must still leave the supervised holder running
      on_exit(fn ->
        unless Process.whereis(BigTable) do
          if holder = Process.whereis(:compos_buffer_big_holder), do: Process.exit(holder, :kill)
          wait_until(fn -> :ets.whereis(:compos_buffer_big) == :undefined end)
          Supervisor.restart_child(Compos.Core.Supervisor, BigTable)
        end
      end)

      # a daemon hot-loaded without the child: the lazy holder makes the table
      assert BufferView.big_table() == :compos_buffer_big
      holder = Process.whereis(:compos_buffer_big_holder)
      assert is_pid(holder)
      assert :ets.info(:compos_buffer_big, :owner) == holder

      # a supervised holder that finds the table leaves it to the lazy one
      {:ok, pid} = Supervisor.restart_child(Compos.Core.Supervisor, BigTable)
      assert :ets.info(:compos_buffer_big, :owner) == holder

      # and once the lazy one is gone, a restart owns a new table
      :ok = Supervisor.terminate_child(Compos.Core.Supervisor, BigTable)
      refute Process.alive?(pid)
      Process.exit(holder, :kill)
      wait_until(fn -> :ets.whereis(:compos_buffer_big) == :undefined end)
      {:ok, pid} = Supervisor.restart_child(Compos.Core.Supervisor, BigTable)
      assert :ets.info(:compos_buffer_big, :owner) == pid
    end
  end

  describe "the local-size cutoffs" do
    test "live in BufferView and the store indexes by them" do
      assert BufferView.meta_local_bytes() == 1024
      assert BufferView.big_local_bytes() == 16_384

      fits = String.duplicate("x", BufferView.meta_local_bytes() - 100)
      over = String.duplicate("x", BufferView.meta_local_bytes() + 1)
      assert BufferStore.small_locals(%{"fits" => fits, "over" => over}) == %{"fits" => fits}
    end
  end
end
