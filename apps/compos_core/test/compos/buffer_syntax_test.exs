defmodule Compos.BufferSyntaxTest do
  use ExUnit.Case

  alias Compos.Core.{Buffer, BufferView, Events, TS}
  alias Compos.Core.Buffer.Syntax

  @text "defmodule A do\n  def b, do: 42\nend\n"

  setup do
    name = "syntax-#{System.unique_integer([:positive])}"
    {:ok, _} = Compos.Core.create_buffer(name, text: @text)
    [{pid, _}] = Registry.lookup(Compos.Core.BufferRegistry, name)
    {:ok, name: name, buffer: pid}
  end

  defp worker(name) do
    case BufferView.get(name, :syntax) do
      %{pid: pid} -> pid
      _ -> nil
    end
  end

  # ask for the whole text, and wait for the faces of this version
  defp fontify(name) do
    Events.subscribe_display(name)
    v = Buffer.version(name)
    size = Buffer.byte_size(name)
    Buffer.request_fontification(name, v, 0, size)
    assert_receive {:buffer_display, ^name}, 5_000
    assert {^v, 0, ^size, spans} = hd(BufferView.get(name, :fontification))
    spans
  end

  defp dead!(pid) do
    ref = Process.monitor(pid)
    assert_receive {:DOWN, ^ref, :process, ^pid, _}, 5_000
  end

  describe "lifecycle" do
    test "a buffer with no language has no worker", %{name: name} do
      assert Buffer.ts_highlight(name) == []
      assert Buffer.ts_node(name, "", 0, 0, "self") == nil
      assert Buffer.ts_children(name, "", 0, 0) == []
      Buffer.request_fontification(name, Buffer.version(name), 0, 5)
      assert Buffer.ts_highlight(name) == []
      assert worker(name) == nil
    end

    test "the first question starts the worker, not the language", %{name: name} do
      Buffer.set_local(name, "ts-lang", "elixir")
      assert worker(name) == nil
      assert Buffer.ts_highlight(name) == TS.ts_highlight("elixir", @text)
      assert is_pid(worker(name))
    end

    test "a language with no grammar has no worker", %{name: name} do
      Buffer.set_local(name, "ts-lang", "no-such-language")
      assert Buffer.ts_highlight(name) == []
      assert worker(name) == nil
      Buffer.set_local(name, "ts-lang", "elixir")
      assert Buffer.ts_highlight(name) != []
    end

    test "the worker stops when the language leaves", %{name: name} do
      Buffer.set_local(name, "ts-lang", "elixir")
      assert fontify(name) != []
      pid = worker(name)
      Buffer.set_local(name, "ts-lang", false)
      assert worker(name) == nil
      assert BufferView.get(name, :fontification) == []
      dead!(pid)
    end

    test "a killed buffer leaves no worker", %{name: name} do
      Buffer.set_local(name, "ts-lang", "elixir")
      Buffer.ts_highlight(name)
      pid = worker(name)
      Compos.Core.kill_buffer(name)
      dead!(pid)
    end

    test "a buffer that crashes leaves no worker", %{name: name, buffer: buffer} do
      Buffer.set_local(name, "ts-lang", "elixir")
      Buffer.ts_highlight(name)
      pid = worker(name)
      Process.exit(buffer, :kill)
      dead!(pid)
    end
  end

  test "a crash of the worker keeps the buffer, and the next question starts another", %{
    name: name,
    buffer: buffer
  } do
    Buffer.set_local(name, "ts-lang", "elixir")
    assert fontify(name) != []
    first = worker(name)
    Process.exit(first, :kill)
    dead!(first)
    assert BufferView.get(name, :fontification) == []

    # no wait: the buffer may not know of the crash yet
    Buffer.insert_at(name, 0, "# x\n")
    assert Buffer.ts_highlight(name) == TS.ts_highlight("elixir", "# x\n" <> @text)
    assert Process.alive?(buffer)
    assert worker(name) not in [nil, first]
    assert fontify(name) != []
  end

  test "a buffer from before the worker takes the new state at its next message", %{
    name: name,
    buffer: buffer
  } do
    Buffer.set_local(name, "ts-lang", "elixir")

    :sys.replace_state(buffer, fn state ->
      state
      |> Map.drop([:syntax, :syntax_edits])
      |> Map.merge(%{
        ts: %{res: TS.ts_state_new("elixir"), spans: nil},
        fontify: %{task: nil, timer: nil, pending: [], cache: []}
      })
    end)

    Buffer.insert_at(name, 0, "# x\n")
    # a timer that the old code set, and the questions that it sent
    send(buffer, :fontify)
    assert GenServer.call(buffer, :ts_highlight) == []
    assert GenServer.call(buffer, {:ts_node, "", 0, 0, "self"}) == nil
    assert GenServer.call(buffer, {:ts_children, "", 0, 0}) == []
    assert Buffer.ts_highlight(name) == TS.ts_highlight("elixir", "# x\n" <> @text)
    assert fontify(name) != []
    assert GenServer.whereis(Buffer.via(name)) == buffer
  end

  test "a question waits for the edits up to its version", %{name: name} do
    Buffer.set_local(name, "ts-lang", "elixir")
    Buffer.ts_highlight(name)
    pid = worker(name)
    v = Buffer.version(name)
    question = Task.async(fn -> Syntax.query(pid, v + 1, :highlight) end)
    assert Task.yield(question, 50) == nil
    Buffer.insert_at(name, 0, "# λ\n")
    assert Task.await(question) == TS.ts_highlight("elixir", "# λ\n" <> @text)
  end

  test "a busy worker does not hold up an edit", %{name: name} do
    Buffer.set_local(name, "ts-lang", "elixir")
    Buffer.ts_highlight(name)
    pid = worker(name)
    :sys.suspend(pid)
    Buffer.insert_at(name, 0, "# x\n")
    assert Buffer.text(name) == "# x\n" <> @text
    :sys.resume(pid)
    assert Buffer.ts_highlight(name) == TS.ts_highlight("elixir", "# x\n" <> @text)
  end

  test "the tree follows random edits and undo", %{name: name} do
    Buffer.set_local(name, "ts-lang", "elixir")
    :rand.seed(:exsss, {1, 2, 3})

    for i <- 1..60 do
      # whole characters: an edit inside one is not a valid edit
      head = name |> Buffer.text() |> String.slice(0, 3) |> byte_size()

      case rem(i, 5) do
        0 -> Buffer.undo(name)
        1 -> Buffer.delete_range(name, 0, head)
        _ -> Buffer.insert_at(name, 0, Enum.random(["x = 1\n", "# λ\n", "\"s\"\n"]))
      end

      assert Buffer.ts_highlight(name) == TS.ts_highlight("elixir", Buffer.text(name))
    end
  end

  test "a display event carries the new name after a rename", %{name: name} do
    Buffer.set_local(name, "ts-lang", "elixir")
    Buffer.ts_highlight(name)
    new = name <> "-new"
    assert :ok == GenServer.call(Buffer.via(name), {:rename, new, nil})
    assert fontify(new) != []
  end

  test "fontification pads a mid-buffer request so nearby scrolling hits cache" do
    big = "syntax-big-#{System.unique_integer([:positive])}"
    body = String.duplicate("def f(x), do: x + 1\n", 4_000)
    {:ok, _} = Compos.Core.create_buffer(big, text: body)
    on_exit(fn -> if Compos.Core.Buffer.exists?(big), do: Compos.Core.kill_buffer(big) end)
    Buffer.set_local(big, "ts-lang", "elixir")
    Events.subscribe_display(big)
    v = Buffer.version(big)

    Buffer.request_fontification(big, v, 40_000, 42_000)
    assert_receive {:buffer_display, ^big}, 5_000
    [{^v, s, e, spans}] = BufferView.get(big, :fontification)
    assert s < 40_000
    assert e > 42_000
    assert spans != []

    # A nearby scroll inside the padded window triggers no second fontify.
    Buffer.request_fontification(big, v, 42_000, 44_000)
    refute_receive {:buffer_display, ^big}, 100
  end

  test "faces stay through more edits than the buffer publishes", %{name: name} do
    Buffer.set_local(name, "ts-lang", "elixir")
    # a face that starts where text goes in grows; keep the first one clear
    Buffer.insert_at(name, 0, "\n")
    spans = fontify(name)
    for _ <- 1..200, do: Buffer.insert_at(name, 0, "\n")
    # the worker has every edit when it answers
    Buffer.ts_highlight(name)
    assert [{_, _, _, moved}] = BufferView.get(name, :fontification)
    assert moved == Enum.map(spans, fn {s, e, face} -> {s + 200, e + 200, face} end)
  end

  describe "faces/1" do
    setup do
      table = :ets.new(:faces, [:public])
      :ets.insert(table, {:faces, 5, [{5, 10, 20, [{12, 15, "a"}]}]})
      {:ok, row: %{syntax: %{table: table}, syntax_edits: [], version: 5}}
    end

    test "moves the faces through the edits after them", %{row: row} do
      edits = [{7, 0, 2, 0}, {6, 0, 0, 3}, {5, 0, 0, 9}]
      assert Syntax.faces(%{row | version: 7, syntax_edits: edits}) == [{5, 11, 21, [{13, 16, "a"}]}]
    end

    test "answers nothing for an older row, a gap in the edits, or no worker", %{row: row} do
      assert Syntax.faces(%{row | version: 4}) == []
      assert Syntax.faces(%{row | version: 7, syntax_edits: [{7, 0, 0, 1}]}) == []
      assert Syntax.faces(%{row | syntax: nil}) == []
      :ets.delete(row.syntax.table)
      assert Syntax.faces(row) == []
    end

    test "a span that an edit closes goes" do
      assert Syntax.shift_faces([{1, 0, 9, [{2, 4, "a"}, {6, 8, "b"}]}], [{2, 1, 5, 1}]) ==
               [{1, 0, 5, [{2, 4, "b"}]}]
    end
  end
end
