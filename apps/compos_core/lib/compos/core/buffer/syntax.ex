defmodule Compos.Core.Buffer.Syntax do
  @moduledoc """
  The tree-sitter worker of one buffer. It holds the parser, the tree and
  the display faces, so a parse never runs in the buffer process.

  A buffer starts its worker at the first question about syntax, and only
  when it has a `ts-lang`. A buffer that is not code has no worker. The
  worker and the buffer monitor each other and are not linked: the worker
  stops when the buffer goes, and a worker that crashes leaves the text
  alone. The next question starts a new one.

  The buffer sends each edit with the rope that it made. A question about
  the tree names the version that the caller saw, and waits here until the
  edits up to that version arrive.

  The faces are one row in an ETS table that the worker owns, so the table
  goes with the worker. `faces/1` reads it in the process that draws. A set
  of faces has the positions of the version it was made for, and the buffer
  publishes its recent edits with its row. The reader moves the faces
  through the edits that came after. Old faces therefore stay on their text
  from the first draw after a key, and the buffer does no work for them.
  """

  use GenServer, restart: :temporary

  alias Compos.Core.{Events, Rope, TS}

  @debounce 25
  @max_faces 8
  # Fontify a margin on both sides of the viewport so scrolling across
  # hundreds of lines hits cached faces with no re-parse and no second render.
  @scroll_margin 24_576

  # The buffer publishes this many edits. The worker moves its faces forward
  # at half of that, so a long run of edits does not lose them.
  @edit_limit 64

  # --- client ----------------------------------------------------------------

  @doc """
  Start the worker of the calling buffer. Answers the handle that the buffer
  publishes, or nil when LANG has no grammar.
  """
  def start(name, lang, rope, version) do
    case GenServer.start(__MODULE__, {self(), name, lang, rope, version}) do
      {:ok, pid} ->
        table = GenServer.call(pid, :table)
        %{pid: pid, ref: Process.monitor(pid), table: table}

      _ ->
        nil
    end
  catch
    # the worker went before it answered: the buffer carries on without one
    :exit, _ -> nil
  end

  @doc "Stop the worker. Its last message can still be in a parse."
  def stop(%{pid: pid, ref: ref}) do
    Process.demonitor(ref, [:flush])
    GenServer.cast(pid, :stop)
  end

  @doc """
  Send EDIT, `{version, start, old_end, new_end}`, and the ROPE after it.
  TREE is `:reset` for a wholesale change, which the parser reads again.
  """
  def edit(%{pid: pid}, edit, rope, tree), do: GenServer.cast(pid, {:edit, edit, rope, tree})

  def rename(%{pid: pid}, name), do: GenServer.cast(pid, {:rename, name})

  def fontify(%{pid: pid}, version, start, stop),
    do: GenServer.cast(pid, {:fontify, version, start, stop})

  @doc "Ask the tree, at VERSION or later: `:highlight`, `{:node, ...}` or `{:children, ...}`."
  def query(pid, version, request), do: GenServer.call(pid, {:query, version, request}, 30_000)

  @doc "Put EDIT on the list of recent edits, newest first."
  def note_edit(edits, edit), do: Enum.take([edit | edits], @edit_limit)

  @doc """
  The faces for a published row, or for the state of a buffer:
  `[{version, start, stop, spans}]`, at the positions of the row's version.
  Faces from a later version, or from before the recent edits, stay out.
  """
  def faces(%{syntax: %{table: table}, syntax_edits: edits, version: version}) do
    case :ets.lookup(table, :faces) do
      [{:faces, at, faces}] when at <= version ->
        since = Enum.take_while(edits, fn {v, _, _, _} -> v > at end)
        if length(since) == version - at, do: shift_faces(faces, Enum.reverse(since)), else: []

      _ ->
        []
    end
  rescue
    # the worker stopped and took its table
    ArgumentError -> []
  end

  def faces(_), do: []

  @doc "Move FACES through EDITS, oldest first. A span that an edit closes goes."
  def shift_faces(faces, edits), do: Enum.reduce(edits, faces, &shift_edit/2)

  defp shift_edit({_version, start, old_end, new_end}, faces) do
    shift = fn pos, edge ->
      cond do
        pos < start -> pos
        pos > old_end -> pos + new_end - old_end
        edge == :start -> start
        true -> new_end
      end
    end

    Enum.map(faces, fn {v, s, e, spans} ->
      spans =
        Enum.flat_map(spans, fn {a, b, scope} ->
          a = shift.(a, :start)
          b = shift.(b, :end)
          if b > a, do: [{a, b, scope}], else: []
        end)

      # the version stays, so old faces never answer a new request
      {v, shift.(s, :start), shift.(e, :end), spans}
    end)
  end

  # --- server ----------------------------------------------------------------

  @impl true
  def init({owner, name, lang, rope, version}) do
    case TS.ts_state_new(lang) do
      nil ->
        :ignore

      res ->
        Process.monitor(owner)

        {:ok,
         %{
           owner: owner,
           name: name,
           res: res,
           rope: rope,
           version: version,
           # the flattened rope and every span, once per version
           text: nil,
           spans: nil,
           pending: [],
           timer: nil,
           waiting: [],
           table: :ets.new(:compos_buffer_syntax, [:protected, read_concurrency: true]),
           # the faces, and the edits since the version they are at
           faces: [],
           edits: []
         }}
    end
  end

  @impl true
  def handle_call(:table, _from, state), do: {:reply, state.table, state}

  def handle_call({:query, version, request}, from, state) when version > state.version,
    do: {:noreply, %{state | waiting: [{version, from, request} | state.waiting]}}

  def handle_call({:query, _version, request}, _from, state) do
    {reply, state} = answer(request, state)
    {:reply, reply, state}
  end

  @impl true
  def handle_cast({:edit, {version, start, old_end, new_end} = edit, rope, tree}, state) do
    case tree do
      :reset ->
        TS.ts_state_reset(state.res)

      :edit ->
        {sr, sc} = point(state.rope, start)
        {oer, oec} = point(state.rope, old_end)
        {ner, nec} = point(rope, new_end)
        TS.ts_state_edit(state.res, start, old_end, new_end, sr, sc, oer, oec, ner, nec)
    end

    state = %{
      state
      | rope: rope,
        version: version,
        text: nil,
        spans: nil,
        edits: if(state.faces == [], do: [], else: [edit | state.edits])
    }

    state =
      if length(state.edits) >= div(@edit_limit, 2), do: publish(state, current(state)), else: state

    {:noreply, answer_waiting(state)}
  end

  def handle_cast({:fontify, version, start, stop}, state) do
    size = Rope.byte_size(state.rope)

    done? =
      Enum.any?(state.faces, fn {v, s, e, _} -> v == version and s <= start and e >= stop end)

    queued? =
      Enum.any?(state.pending, fn {v, s, e} -> v == version and s <= start and e >= stop end)

    if version != state.version or stop > size or done? or queued? do
      {:noreply, state}
    else
      padded_start = max(0, start - @scroll_margin)
      padded_stop = min(size, stop + @scroll_margin)
      request = {version, padded_start, padded_stop}
      pending = Enum.filter(state.pending, fn {v, _, _} -> v == version end) ++ [request]
      timer = state.timer || Process.send_after(self(), :fontify, @debounce)
      {:noreply, %{state | pending: pending, timer: timer}}
    end
  end

  def handle_cast({:rename, name}, state), do: {:noreply, %{state | name: name}}
  def handle_cast(:stop, state), do: {:stop, :normal, state}

  @impl true
  def handle_info(:fontify, state) do
    case Enum.filter(state.pending, fn {v, _, _} -> v == state.version end) do
      [] ->
        {:noreply, %{state | pending: [], timer: nil}}

      [{version, start, stop} | rest] ->
        {text, state} = text(state)
        spans = TS.ts_state_highlight_range(state.res, text, start, stop)
        kept = Enum.reject(current(state), fn {_, s, e, _} -> start <= s and stop >= e end)
        faces = Enum.take([{version, start, stop, spans} | kept], @max_faces)
        state = publish(%{state | pending: rest, timer: nil}, faces)
        Events.broadcast_display(state.name)

        # one range for each message, so an edit that waits goes first
        if rest == [],
          do: {:noreply, state},
          else: {:noreply, %{state | timer: Process.send_after(self(), :fontify, 0)}}
    end
  end

  def handle_info({:DOWN, _ref, :process, owner, _reason}, %{owner: owner} = state),
    do: {:stop, :normal, state}

  def handle_info(_, state), do: {:noreply, state}

  # the faces at the positions of the version this process holds
  defp current(state), do: shift_faces(state.faces, Enum.reverse(state.edits))

  defp publish(state, faces) do
    :ets.insert(state.table, {:faces, state.version, faces})
    %{state | faces: faces, edits: []}
  end

  defp answer_waiting(%{waiting: []} = state), do: state

  defp answer_waiting(state) do
    {ready, waiting} = Enum.split_with(state.waiting, fn {v, _, _} -> v <= state.version end)

    Enum.reduce(Enum.reverse(ready), %{state | waiting: waiting}, fn {_, from, request}, state ->
      {reply, state} = answer(request, state)
      GenServer.reply(from, reply)
      state
    end)
  end

  defp answer(:highlight, %{spans: nil} = state) do
    {text, state} = text(state)
    spans = TS.ts_state_highlight(state.res, text)
    {spans, %{state | spans: spans}}
  end

  defp answer(:highlight, state), do: {state.spans, state}

  defp answer({:node, kind, start, stop, op}, state) do
    {text, state} = text(state)
    {TS.ts_state_node(state.res, text, kind, start, stop, op), state}
  end

  defp answer({:children, kind, start, stop}, state) do
    {text, state} = text(state)
    {TS.ts_state_children(state.res, text, kind, start, stop), state}
  end

  defp text(%{text: nil} = state) do
    text = Rope.to_binary(state.rope)
    {text, %{state | text: text}}
  end

  defp text(state), do: {state.text, state}

  # a tree-sitter point: O(log n) lookups in the rope
  defp point(rope, pos) do
    line = Rope.byte_to_line(rope, pos)
    {line, pos - Rope.line_to_byte(rope, line)}
  end
end
