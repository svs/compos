defmodule Compos.Core.Rex.Block do
  @moduledoc """
  One Rex block as a terminal buffer. The block's program runs on the Rex
  server; this process reads its screen from the block's data connection
  and answers the buffer's terminal the way `Compos.Core.Terminal` does,
  under the same registry and with the same messages, so the terminal view
  and `term-mode` draw it, type into it and size it unchanged.

  The stream, as Rex sends it: a WELCOME, a Ghostty snapshot that is
  skipped, then the program's output with Rex's own messages among it,
  each `ESC _ rex1;NONCE;JSON ESC \\`. The first paint comes from the
  block's `format` method, as escape sequences; the output that comes
  meanwhile waits and follows it.
  """

  use GenServer, restart: :temporary

  require Logger

  alias Compos.Core.{Buffer, Rex, Roots, Session}
  alias Compos.Core.Rex.Socket

  @registry Compos.Core.TerminalRegistry
  @raw_flush_ms 16
  @resize_settle_ms 100
  @history_limit 512 * 1024
  @screen_limit 512 * 1024
  # how long the output settles before the buffer takes the screen's text
  @screen_ms 400
  # a part of the first paint; escaped as JSON, it must stay under the
  # server's message limit of 1 MiB, so the rest comes by blob_read
  @paint_bytes 262_144
  @format_args %{
    format: "vt",
    extra_charsets: true,
    extra_cursor: true,
    extra_hyperlink: true,
    extra_keyboard: true,
    extra_kitty_keyboard: true,
    extra_modes: true,
    extra_protection: true,
    extra_pwd: true,
    extra_scrolling_region: true,
    extra_style: true,
    extra_tabstops: true,
    unwrap: true,
    max_bytes: @paint_bytes
  }

  @doc """
  Show block BLOCK of SESSION, on the Rex connection SERVER, in BUFFER.
  """
  def start(buffer, server, session, block) do
    DynamicSupervisor.start_child(
      Compos.Core.TerminalSupervisor,
      {__MODULE__, buffer: buffer, server: server, session: session, block: block}
    )
  end

  def start_link(opts) do
    buffer = Keyword.fetch!(opts, :buffer)
    label = "rex #{opts[:server]} #{opts[:block]}"

    GenServer.start_link(__MODULE__, opts,
      name: {:via, Registry, {@registry, buffer, {label, true, []}}}
    )
  end

  @doc "The block BUFFER shows, as `{server, session, block}`, or nil."
  def of(buffer) do
    case Registry.lookup(@registry, buffer) do
      [{pid, {"rex " <> _, _, _}}] -> Compos.Core.Conn.call(pid, :block, nil)
      _ -> nil
    end
  end

  # --- process ----------------------------------------------------------

  @impl true
  def init(opts) do
    buffer = Keyword.fetch!(opts, :buffer)
    Compos.Core.create_buffer(buffer)

    state = %{
      buffer: buffer,
      server: Keyword.fetch!(opts, :server),
      session: Keyword.fetch!(opts, :session),
      block: Keyword.fetch!(opts, :block),
      stage: :connecting,
      socket: nil,
      decoder: Socket.decoder(),
      marker: nil,
      carry: "",
      snapshot: "",
      paint: [],
      held: [],
      cols: 80,
      rows: 24,
      sized: nil,
      desired: nil,
      owned: false,
      resize_timer: nil,
      mark: 0,
      subscribers: %{},
      # processes told of every screen this block settles on (a rex chat)
      watchers: [],
      raw_pending: [],
      raw_timer: nil,
      history: :queue.new(),
      history_bytes: 0,
      exited: false
    }

    {:ok, state, {:continue, :connect}}
  end

  @impl true
  def handle_continue(:connect, state) do
    me = self()
    Rex.subscribe(state.server, me)

    # attach first: data.connect asks for a session this connection is attached to
    Rex.request(state.server, "session.attach", %{session_id: state.session}, fn _ ->
      Rex.request(
        state.server,
        "data.connect",
        %{
          session_id: state.session,
          block_id: state.block,
          data_ref_id: "terminal",
          subprotocol: "rex.data.terminal.v1"
        },
        &send(me, {:ticket, &1})
      )
    end)

    {:noreply, state}
  end

  @impl true
  # PID gets {:rex_screen, BLOCK, TEXT} each time the screen settles
  def handle_call({:watch, pid}, _from, state) do
    Process.monitor(pid)
    {:reply, :ok, Map.put(state, :watchers, Enum.uniq([pid | Map.get(state, :watchers, [])]))}
  end

  def handle_call({:send, text}, _from, state) do
    state = claim(state)
    method(state, "com.superlogical.terminal.write", %{data: text})
    {:reply, :ok, state}
  end

  def handle_call({:resize, cols, rows}, _from, state) do
    if state.resize_timer, do: Process.cancel_timer(state.resize_timer)
    timer = Process.send_after(self(), {:settle_size, cols, rows}, @resize_settle_ms)
    {:reply, :ok, %{state | resize_timer: timer}}
  end

  def handle_call(:size, _from, state), do: {:reply, {state.cols, state.rows}, state}
  def handle_call(:mark, _from, state), do: {:reply, state.mark, state}
  def handle_call(:tty, _from, state), do: {:reply, nil, state}
  def handle_call(:status, _from, state), do: {:reply, nil, state}
  def handle_call(:block, _from, state), do: {:reply, {state.server, state.session, state.block}, state}

  def handle_call({:rename, new}, _from, state) do
    [{_, value}] = Registry.lookup(@registry, state.buffer)

    case Registry.register(@registry, new, value) do
      {:ok, _} ->
        Registry.unregister(@registry, state.buffer)
        Enum.each(Map.keys(state.subscribers), &send(&1, {:terminal_renamed, state.buffer, new}))
        {:reply, :ok, %{state | buffer: new}}

      {:error, reason} ->
        {:reply, {:error, reason}, state}
    end
  end

  def handle_call({:subscribe, subscriber}, _from, state) do
    subscribers =
      Map.put_new_lazy(state.subscribers, subscriber, fn -> Process.monitor(subscriber) end)

    history = state.history |> :queue.to_list() |> IO.iodata_to_binary()
    {:reply, {:ok, history}, %{state | subscribers: subscribers}}
  end

  @impl true
  def handle_info({:ticket, {:ok, %{"ticket" => ticket}}}, state) do
    with {:ok, bytes} when byte_size(bytes) == 16 <- Base.url_decode64(ticket, padding: false),
         %{path: path} <- Rex.info(state.server),
         {:ok, socket, rest} <- Socket.open(path, "/api/data", "rex.data.terminal.v1"),
         :ok <- Socket.send_binary(socket, <<1>> <> bytes) do
      state = take(%{state | socket: socket, stage: :greeting}, rest)
      :inet.setopts(socket, active: :once)
      {:noreply, state}
    else
      other -> failed(state, "cannot open the block's stream: #{inspect(other)}")
    end
  end

  def handle_info({:ticket, {:error, message}}, state),
    do: failed(state, "data.connect: #{message}")

  def handle_info({:ticket, other}, state), do: failed(state, "data.connect: #{inspect(other)}")

  def handle_info({:tcp, socket, data}, %{socket: socket} = state) do
    state = take(state, data)
    if state.socket, do: :inet.setopts(socket, active: :once)
    {:noreply, state}
  end

  def handle_info({:tcp_closed, socket}, %{socket: socket} = state),
    do: ended(state, "the block's stream closed")

  def handle_info({:tcp_error, socket, reason}, %{socket: socket} = state),
    do: ended(state, "the block's stream failed: #{inspect(reason)}")

  def handle_info({:paint, {:ok, payload}}, state) do
    state = %{state | paint: [Map.get(payload, "content", "") | state.paint]}

    case payload do
      %{"id" => id} when is_integer(id) -> {:noreply, read_blob(state, id)}
      _ -> {:noreply, painted(state)}
    end
  end

  def handle_info({:blob, id, {:ok, payload}}, state) do
    state = %{state | paint: [Map.get(payload, "data", "") | state.paint]}
    if payload["eof"], do: {:noreply, painted(state)}, else: {:noreply, read_blob(state, id)}
  end

  def handle_info({kind, {:error, message}}, state) when kind in [:paint, :blob],
    do: failed(state, "the first paint failed: #{message}")

  def handle_info({:blob, _id, {:error, message}}, state),
    do: failed(state, "the first paint failed: #{message}")

  def handle_info({:settle_size, cols, rows}, state) do
    # Map.put: a block opened before these keys existed has none
    state = state |> Map.put(:resize_timer, nil) |> Map.put(:desired, {cols, rows})

    cond do
      # the first size a pane reports takes the block: its program then
      # draws for this pane, not for the grid of the client that owned it
      not Map.get(state, :owned, false) ->
        {:noreply, claim(state)}

      Map.get(state, :sized) == {cols, rows} ->
        {:noreply, state}

      true ->
        method(state, "com.superlogical.terminal.resize", %{columns: cols, rows: rows})
        {:noreply, Map.put(state, :sized, {cols, rows})}
    end
  end

  def handle_info({:rex_event, _server, %{"type" => "compos_closed"}}, state),
    do: ended(state, "the Rex connection closed")

  # another client took the block: the next key or size takes it back
  def handle_info(
        {:rex_event, _server,
         %{
           "payload" => %{
             "payload" => %{
               "event" => %{
                 "type" => "block_owner_changed",
                 "payload" => %{"block_id" => block, "owner" => owner}
               }
             }
           }
         }},
        %{block: block} = state
      ) do
    mine = match?(%{client_id: ^owner}, Rex.info(state.server))
    {:noreply, Map.put(state, :owned, mine)}
  end

  def handle_info({:rex_event, _server, _json}, state), do: {:noreply, state}

  def handle_info(:flush_raw, state), do: {:noreply, flush_raw(%{state | raw_timer: nil})}

  def handle_info(:screen, state) do
    state = Map.put(state, :screen_timer, nil)

    if Map.get(state, :screen_busy),
      do: {:noreply, Map.put(state, :screen_again, true)},
      else: {:noreply, ask_screen(state)}
  end

  def handle_info({:screen_part, {:ok, payload}}, state), do: {:noreply, screen_part(state, payload)}

  def handle_info({:screen_part, {:error, message}}, state) do
    Logger.debug("rex block #{state.block}: the screen text failed: #{message}")
    {:noreply, Map.put(state, :screen_busy, false)}
  end

  def handle_info({:DOWN, _ref, :process, pid, _}, state),
    do:
      {:noreply,
       state
       |> Map.put(:subscribers, Map.delete(state.subscribers, pid))
       |> Map.put(:watchers, List.delete(Map.get(state, :watchers, []), pid))}

  def handle_info(_other, state), do: {:noreply, state}

  @impl true
  def terminate(_reason, state) do
    if state.socket, do: Socket.close(state.socket)
    :ok
  end

  # --- the stream -------------------------------------------------------

  defp take(state, data) do
    {messages, decoder} = Socket.decode(state.decoder, data)
    Enum.reduce(messages, %{state | decoder: decoder}, &frame/2)
  end

  defp frame({:binary, bytes}, state), do: stream(state, bytes)

  defp frame({:ping, payload}, state) do
    if state.socket, do: Socket.pong(state.socket, payload)
    state
  end

  defp frame({:close, code, reason}, state) do
    send(self(), {:tcp_closed, state.socket})
    Logger.debug("rex block #{state.block}: closed #{code} #{reason}")
    state
  end

  defp frame(_other, state), do: state

  defp stream(%{stage: :greeting} = state, <<0x81, _token::binary-size(15), _::binary-size(8), nonce::little-64>>),
    do: %{state | stage: :snapshot, marker: "\e_rex1;#{nonce};"}

  defp stream(%{stage: :greeting} = state, <<0x82, reason>>) do
    send(self(), {:ticket, {:error, "the server refused the stream: reason #{reason}"}})
    state
  end

  defp stream(%{stage: :greeting} = state, other) do
    send(self(), {:ticket, {:error, "the server answered #{byte_size(other)} bytes"}})
    state
  end

  defp stream(%{stage: :snapshot} = state, bytes), do: skip_snapshot(%{state | snapshot: state.snapshot <> bytes})

  defp stream(state, bytes), do: output_with_messages(state, state.carry <> bytes)

  # "GHOSTSNP", a version of two bytes, then records with a header of ten
  # bytes (a tag of two and a length of four among them) up to and
  # including the one tagged 6. What follows is the program's.
  defp skip_snapshot(%{snapshot: snapshot} = state) do
    cond do
      byte_size(snapshot) < 8 ->
        state

      binary_part(snapshot, 0, 8) != "GHOSTSNP" ->
        start_paint(%{state | snapshot: ""}, snapshot)

      true ->
        case walk(snapshot, 10) do
          {:done, at} ->
            rest = binary_part(snapshot, at, byte_size(snapshot) - at)
            start_paint(%{state | snapshot: ""}, rest)

          :more ->
            state
        end
    end
  end

  defp walk(snapshot, at) when at + 10 <= byte_size(snapshot) do
    <<tag::little-16, length::little-32, _::binary-size(4)>> = binary_part(snapshot, at, 10)
    next = at + 10 + length

    cond do
      next > byte_size(snapshot) -> :more
      tag == 6 -> {:done, next}
      true -> walk(snapshot, next)
    end
  end

  defp walk(_snapshot, _at), do: :more

  defp start_paint(state, rest) do
    me = self()

    Rex.request(
      state.server,
      "com.superlogical.terminal.format",
      %{session_id: state.session, block_id: state.block, args: @format_args},
      &send(me, {:paint, &1})
    )

    output_with_messages(%{state | stage: :painting, paint: []}, rest)
  end

  defp read_blob(state, id) do
    me = self()
    offset = state.paint |> IO.iodata_length()

    Rex.request(
      state.server,
      "com.superlogical.terminal.blob_read",
      %{
        session_id: state.session,
        block_id: state.block,
        args: %{id: id, offset: offset, max_bytes: @paint_bytes}
      },
      &send(me, {:blob, id, &1})
    )

    state
  end

  defp painted(state) do
    paint = state.paint |> Enum.reverse() |> IO.iodata_to_binary()
    held = state.held |> Enum.reverse() |> IO.iodata_to_binary()
    state = %{state | stage: :live, paint: [], held: []}
    state |> output(paint) |> output(held)
  end

  # The program's output with Rex's messages taken out. A message, or the
  # start of one, at the end of BYTES waits in the carry for the next part.
  defp output_with_messages(state, bytes) do
    marker = state.marker

    case :binary.match(bytes, marker) do
      {at, length} ->
        state = output_or_hold(state, binary_part(bytes, 0, at))
        after_marker = binary_part(bytes, at + length, byte_size(bytes) - at - length)

        case :binary.match(after_marker, "\e\\") do
          {end_at, 2} ->
            json = binary_part(after_marker, 0, end_at)
            rest = binary_part(after_marker, end_at + 2, byte_size(after_marker) - end_at - 2)
            state |> rex_message(json) |> Map.put(:carry, "") |> output_with_messages(rest)

          :nomatch ->
            %{state | carry: binary_part(bytes, at, byte_size(bytes) - at)}
        end

      :nomatch ->
        {plain, carry} = split_partial(bytes, marker)
        %{output_or_hold(state, plain) | carry: carry}
    end
  end

  # The longest tail of BYTES that the marker starts with waits.
  defp split_partial(bytes, marker) do
    size = byte_size(bytes)
    longest = min(size, byte_size(marker) - 1)

    keep =
      Enum.find(longest..1//-1, 0, fn n ->
        binary_part(bytes, size - n, n) == binary_part(marker, 0, n)
      end)

    {binary_part(bytes, 0, size - keep), binary_part(bytes, size - keep, keep)}
  end

  defp rex_message(state, json) do
    case Jason.decode(json) do
      {:ok, %{"type" => "resize", "cols" => cols, "rows" => rows}} ->
        %{state | cols: cols, rows: rows}

      {:ok, %{"type" => "child_exited"}} ->
        send(self(), {:tcp_closed, state.socket})
        %{state | exited: true}

      _ ->
        state
    end
  end

  defp output_or_hold(state, ""), do: state
  defp output_or_hold(%{stage: :painting} = state, bytes), do: %{state | held: [bytes | state.held]}
  defp output_or_hold(state, bytes), do: output(state, bytes)

  defp output(state, ""), do: state

  defp output(state, bytes) do
    state = %{state | raw_pending: [bytes | state.raw_pending]}

    if state.raw_timer,
      do: state,
      else: %{state | raw_timer: Process.send_after(self(), :flush_raw, @raw_flush_ms)}
  end

  defp flush_raw(state) do
    raw = state.raw_pending |> Enum.reverse() |> IO.iodata_to_binary()

    if raw == "" do
      state
    else
      Enum.each(Map.keys(state.subscribers), &send(&1, {:terminal_data, state.buffer, raw}))
      {history, bytes} = history_push(state.history, state.history_bytes, raw)

      %{state | raw_pending: [], history: history, history_bytes: bytes}
      |> schedule_screen()
    end
  end

  # The buffer's text is the block's screen as the server's Ghostty holds
  # it, scrollback and all, as plain text: fetched once the output settles
  # and put in place of the old text, never added to it. Raw output added
  # up repeats every line a program redraws (a prompt and its command, as
  # many times as the line was drawn).
  defp schedule_screen(state) do
    case Map.get(state, :screen_timer) do
      nil -> Map.put(state, :screen_timer, Process.send_after(self(), :screen, @screen_ms))
      _ -> state
    end
  end

  defp ask_screen(state) do
    me = self()

    Rex.request(
      state.server,
      "com.superlogical.terminal.format",
      %{
        session_id: state.session,
        block_id: state.block,
        args: %{format: "text", trim: true, unwrap: true, max_bytes: @paint_bytes}
      },
      &send(me, {:screen_part, &1})
    )

    state |> Map.put(:screen_busy, true) |> Map.put(:screen_parts, []) |> Map.put(:screen_id, nil)
  end

  defp screen_part(state, payload) do
    part = payload["content"] || payload["data"] || ""
    parts = [part | Map.get(state, :screen_parts, [])]
    id = payload["id"] || Map.get(state, :screen_id)
    done = if Map.has_key?(payload, "eof"), do: payload["eof"] == true, else: is_nil(payload["id"])
    state = state |> Map.put(:screen_parts, parts) |> Map.put(:screen_id, id)

    if done or is_nil(id) do
      put_screen(state, parts |> Enum.reverse() |> IO.iodata_to_binary())
    else
      me = self()

      Rex.request(
        state.server,
        "com.superlogical.terminal.blob_read",
        %{
          session_id: state.session,
          block_id: state.block,
          args: %{id: id, offset: IO.iodata_length(parts), max_bytes: @paint_bytes}
        },
        &send(me, {:screen_part, &1})
      )

      state
    end
  end

  defp put_screen(state, text) do
    text = bounded_tail(text, @screen_limit)

    if Buffer.text(state.buffer) != text do
      Buffer.replace_range(state.buffer, 0, Buffer.byte_size(state.buffer), text, source: :process)
      Enum.each(Map.get(state, :watchers, []), &send(&1, {:rex_screen, state.block, text}))
    end

    state =
      state
      |> Map.put(:screen_busy, false)
      |> Map.put(:screen_parts, [])
      |> Map.put(:mark, byte_size(text))

    if Map.get(state, :screen_again),
      do: state |> Map.put(:screen_again, false) |> schedule_screen(),
      else: state
  end

  defp bounded_tail(text, limit) when byte_size(text) <= limit, do: text

  defp bounded_tail(text, limit) do
    tail = binary_part(text, byte_size(text) - limit, limit)

    # start on a whole line, so on a whole character too
    case :binary.match(tail, "\n") do
      {at, 1} -> binary_part(tail, at + 1, byte_size(tail) - at - 1)
      :nomatch -> if String.valid?(tail), do: tail, else: bounded_tail(text, limit - 1)
    end
  end

  defp history_push(history, bytes, raw) do
    history_trim(:queue.in(raw, history), bytes + byte_size(raw))
  end

  defp history_trim(history, bytes) when bytes <= @history_limit, do: {history, bytes}

  defp history_trim(history, bytes) do
    {{:value, oldest}, rest} = :queue.out(history)
    excess = bytes - @history_limit

    if byte_size(oldest) > excess do
      # The oldest chunk holds more than the excess, as the first paint of
      # a long block does (megabytes in one chunk): its head goes, from a
      # line start, and the newest of it stays. Dropping it whole left a
      # block that is shown again only its last prompt.
      tail = binary_part(oldest, excess, byte_size(oldest) - excess)

      tail =
        case :binary.match(tail, "\n") do
          {at, 1} -> binary_part(tail, at + 1, byte_size(tail) - at - 1)
          :nomatch -> tail
        end

      {:queue.in_r(tail, rest), bytes - byte_size(oldest) + byte_size(tail)}
    else
      history_trim(rest, bytes - byte_size(oldest))
    end
  end

  # Rex sizes a block to its owner's grid; another client's size is only
  # a wish. Showing the block in a pane, or typing in it, takes it, and
  # the block then takes this pane's size.
  defp claim(%{owned: true} = state), do: state

  defp claim(state) do
    state = Map.merge(%{desired: nil}, state)

    Rex.request(
      state.server,
      "session.own_block",
      %{session_id: state.session, block_ids: [state.block], mode: "take"},
      fn _ -> :ok end
    )

    case state.desired do
      {cols, rows} ->
        method(state, "com.superlogical.terminal.resize", %{columns: cols, rows: rows})
        state |> Map.put(:owned, true) |> Map.put(:sized, {cols, rows})

      nil ->
        Map.put(state, :owned, true)
    end
  end

  defp method(state, name, args) do
    block = state.block

    Rex.request(
      state.server,
      name,
      %{session_id: state.session, block_id: block, args: args},
      fn
        {:ok, _} -> :ok
        {:error, message} -> Logger.debug("rex #{name} #{block}: #{message}")
      end
    )
  end

  # --- the end ----------------------------------------------------------

  defp failed(state, reason), do: ended(state, reason)

  defp ended(state, reason) do
    state = flush_raw(state)
    note = if state.exited, do: "\n[the block's program exited]\n", else: "\n[#{reason}]\n"
    Buffer.append(state.buffer, note, source: :process)
    status = if state.exited, do: 0, else: 1

    Enum.each(Map.keys(state.subscribers), &send(&1, {:terminal_exit, state.buffer, status}))

    # Scheme hears an exit only when the program ended: a lost connection
    # ends this process too, but the block runs on, and its buffer must
    # stay for the reconnect (term-kill-buffer-on-exit closes on an exit)
    with true <- state.exited,
         handler when handler != nil <- Roots.get({:on_event, "terminal-exit"}) do
      buffer = state.buffer

      Task.Supervisor.start_child(Compos.Core.TaskSupervisor, fn ->
        Session.apply_callback(handler, [buffer, status], nil, {:terminal, buffer})
      end)
    end

    {:stop, :normal, %{state | socket: nil}}
  end
end
