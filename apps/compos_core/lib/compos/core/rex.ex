defmodule Compos.Core.Rex do
  @moduledoc """
  A connection to a Rex server, the terminal multiplexer: its control
  protocol over the server's Unix socket. One process per server, by the
  name Scheme gives it. The mechanism only: what to attach to, which
  blocks get buffers and what an event means is Scheme's (`rex.scm`).

  The process says hello, then keeps the requests it sent until their
  responses come back. Every other message the server sends, an event,
  goes to Scheme's `(on-event! 'rex HANDLER)` as `(HANDLER NAME JSON)`,
  in order, and to the processes that asked for them (`Rex.Block`).
  """

  # a connection that dies comes back by itself (a stop asked for does not):
  # its new process says hello, and Scheme attaches again on the welcome
  use GenServer, restart: :transient

  require Logger

  alias Compos.Core.{Roots, Session}
  alias Compos.Core.Rex.Socket

  @registry Compos.Core.RexRegistry
  # the revision of the control API compos speaks, and the oldest it takes:
  # a server below 12 answers a paged paint (max_bytes) whole
  @api_revision 19
  @api_min_revision 12
  @log_max 200

  @doc """
  The local server's socket, where `rex` keeps it. The :rex_socket
  setting overrides it: a test run points it into its own home, so the
  boot does not attach to the Rex server of the person running the tests.
  """
  def default_socket do
    Application.get_env(:compos_core, :rex_socket) || system_socket()
  end

  defp system_socket do
    case :os.type() do
      {:unix, :darwin} ->
        Path.expand("~/Library/Application Support/rex/server.sock")

      _ ->
        dir = System.get_env("XDG_RUNTIME_DIR") || "/run/user/#{uid()}"
        Path.join([dir, "rex", "server.sock"])
    end
  end

  defp uid do
    case System.cmd("id", ["-u"]) do
      {out, 0} -> String.trim(out)
      _ -> "0"
    end
  end

  @doc "Connect to the server at PATH as NAME; `{:ok, pid}`."
  def start(name, path) when is_binary(name) and is_binary(path) do
    ensure_registry()

    case whereis(name) do
      nil ->
        DynamicSupervisor.start_child(
          Compos.Core.TerminalSupervisor,
          {__MODULE__, name: name, path: Path.expand(path)}
        )

      pid ->
        {:ok, pid}
    end
  end

  @doc false
  def ensure_registry do
    case Process.whereis(@registry) do
      nil ->
        case DynamicSupervisor.start_child(
               Compos.Core.TerminalSupervisor,
               {Registry, keys: :unique, name: @registry}
             ) do
          {:ok, _} -> :ok
          {:error, {:already_started, _}} -> :ok
        end

      _ ->
        :ok
    end
  end

  def start_link(opts) do
    name = Keyword.fetch!(opts, :name)
    GenServer.start_link(__MODULE__, opts, name: {:via, Registry, {@registry, {:conn, name}}})
  end

  @doc "The connection NAME, or nil."
  def whereis(name) do
    if Process.whereis(@registry) do
      case Registry.lookup(@registry, {:conn, name}) do
        [{pid, _}] -> pid
        [] -> nil
      end
    end
  end

  @doc "The names of every connection."
  def names do
    if Process.whereis(@registry) do
      Registry.select(@registry, [{{{:conn, :"$1"}, :_, :_}, [], [:"$1"]}]) |> Enum.sort()
    else
      []
    end
  end

  @doc "Close the connection NAME."
  def stop(name) do
    case whereis(name) do
      nil -> :ok
      pid -> GenServer.stop(pid, :normal)
    end
  end

  @doc """
  The connection's state: `%{name, path, status, client_id, server_revision,
  error}`. STATUS is `:connecting`, `:ready` or `:closed`.
  """
  def info(name) do
    case whereis(name) do
      nil -> nil
      pid -> Compos.Core.Conn.call(pid, :info, nil)
    end
  end

  @doc "The frames this connection sent and took, oldest first."
  def log(name) do
    case whereis(name) do
      nil -> []
      pid -> pid |> Compos.Core.Conn.call(:log, []) |> Enum.reverse()
    end
  end

  @doc """
  Send METHOD with PAYLOAD, a map, and do not wait. CALLBACK gets
  `{:ok, payload}` or `{:error, message}` from the connection's process.
  """
  def request(name, method, payload, callback) when is_function(callback, 1) do
    case whereis(name) do
      nil -> callback.({:error, "no Rex connection #{name}"})
      pid -> GenServer.cast(pid, {:request, method, payload, callback})
    end

    :ok
  end

  @doc "Send METHOD with PAYLOAD and wait for the answer, at most TIMEOUT ms."
  def call(name, method, payload, timeout \\ 10_000) do
    me = self()
    ref = make_ref()
    request(name, method, payload, fn result -> send(me, {ref, result}) end)

    receive do
      {^ref, result} -> result
    after
      timeout -> {:error, "#{method}: no answer in #{timeout} ms"}
    end
  end

  @doc "Send every event of connection NAME to PID as `{:rex_event, name, message}`."
  def subscribe(name, pid \\ self()) do
    case whereis(name) do
      nil -> {:error, :no_connection}
      conn -> GenServer.call(conn, {:subscribe, pid})
    end
  end

  # --- process ----------------------------------------------------------

  @impl true
  def init(opts) do
    state = %{
      name: Keyword.fetch!(opts, :name),
      path: Keyword.fetch!(opts, :path),
      socket: nil,
      decoder: Socket.decoder(),
      status: :connecting,
      client_id: nil,
      server_revision: nil,
      error: nil,
      next: 0,
      pending: %{},
      waiting: [],
      subscribers: %{},
      relay: nil,
      log: []
    }

    {:ok, state, {:continue, :connect}}
  end

  @impl true
  def handle_continue(:connect, state) do
    with {:ok, socket, rest} <- Socket.open(state.path, "/api/control", "rex.control.v1"),
         :ok <- Socket.send_text(socket, hello()) do
      state = %{state | socket: socket} |> log(:out, "hello")
      state = take(state, rest)
      :inet.setopts(socket, active: :once)
      {:noreply, state}
    else
      {:error, reason} ->
        reason = if is_binary(reason), do: reason, else: inspect(reason)
        relay(state, %{"type" => "compos_closed", "reason" => reason})
        {:stop, :normal, %{state | status: :closed, error: reason}}
    end
  end

  defp hello do
    Jason.encode!(%{
      type: "hello",
      api_revision: @api_revision,
      api_min_revision: @api_min_revision,
      client: %{kind: "other", platform: platform(), name: "compos", version: version()}
    })
  end

  defp platform do
    case :os.type() do
      {:unix, :darwin} -> "macos"
      _ -> "linux"
    end
  end

  defp version do
    case Application.spec(:compos_core, :vsn) do
      nil -> "0"
      vsn -> to_string(vsn)
    end
  end

  @impl true
  def handle_cast({:request, method, payload, callback}, %{status: :ready} = state),
    do: {:noreply, send_request(state, method, payload, callback)}

  def handle_cast({:request, method, payload, callback}, %{status: :connecting} = state),
    do: {:noreply, %{state | waiting: [{method, payload, callback} | state.waiting]}}

  def handle_cast({:request, method, _payload, callback}, state) do
    callback.({:error, "#{method}: the connection is closed"})
    {:noreply, state}
  end

  @impl true
  def handle_call(:info, _from, state) do
    {:reply, Map.take(state, [:name, :path, :status, :client_id, :server_revision, :error]),
     state}
  end

  def handle_call(:log, _from, state), do: {:reply, state.log, state}

  def handle_call({:subscribe, pid}, _from, state) do
    subscribers =
      Map.put_new_lazy(state.subscribers, pid, fn -> Process.monitor(pid) end)

    {:reply, :ok, %{state | subscribers: subscribers}}
  end

  @impl true
  def handle_info({:tcp, socket, data}, %{socket: socket} = state) do
    state = take(state, data)
    if state.socket, do: :inet.setopts(socket, active: :once)
    {:noreply, state}
  end

  def handle_info({:tcp_closed, socket}, %{socket: socket} = state),
    do: closed(state, "the server closed the connection")

  def handle_info({:tcp_error, socket, reason}, %{socket: socket} = state),
    do: closed(state, inspect(reason))

  def handle_info({:DOWN, _ref, :process, pid, _}, state),
    do: {:noreply, %{state | subscribers: Map.delete(state.subscribers, pid)}}

  def handle_info(_other, state), do: {:noreply, state}

  @impl true
  def terminate(_reason, state) do
    if state.socket, do: Socket.close(state.socket)
    fail_pending(state, "the connection closed")
    :ok
  end

  defp closed(state, reason) do
    fail_pending(state, reason)
    relay(state, %{"type" => "compos_closed", "reason" => reason})
    {:stop, :normal, %{state | socket: nil, status: :closed, error: reason, pending: %{}}}
  end

  defp fail_pending(state, reason) do
    Enum.each(state.pending, fn {_, {method, callback}} ->
      callback.({:error, "#{method}: #{reason}"})
    end)

    Enum.each(state.waiting, fn {method, _, callback} ->
      callback.({:error, "#{method}: #{reason}"})
    end)
  end

  defp take(state, data) do
    {messages, decoder} = Socket.decode(state.decoder, data)
    Enum.reduce(messages, %{state | decoder: decoder}, &message/2)
  end

  defp message({:text, text}, state) do
    case Jason.decode(text) do
      {:ok, json} -> server_message(json, log(state, :in, text))
      {:error, _} -> log(state, :in, "(not JSON) " <> String.slice(text, 0, 200))
    end
  end

  defp message({:ping, payload}, state) do
    if state.socket, do: Socket.pong(state.socket, payload)
    state
  end

  defp message({:close, code, reason}, state) do
    state = relay(state, %{"type" => "compos_closed", "reason" => "#{code} #{reason}"})
    %{state | status: :closed, error: "closed: #{code} #{reason}"}
  end

  defp message(_other, state), do: state

  defp server_message(%{"type" => "welcome"} = json, state) do
    state = %{
      state
      | status: :ready,
        client_id: get_in(json, ["client", "id"]),
        server_revision: json["api_server_revision"]
    }

    state = relay(state, json)

    state.waiting
    |> Enum.reverse()
    |> Enum.reduce(%{state | waiting: []}, fn {method, payload, callback}, state ->
      send_request(state, method, payload, callback)
    end)
  end

  defp server_message(%{"type" => "response", "id" => id} = json, state) do
    case Map.pop(state.pending, id) do
      {nil, _} ->
        state

      {{_method, callback}, pending} ->
        result =
          case json do
            %{"error" => %{"message" => message}} -> {:error, message}
            %{"error" => error} -> {:error, inspect(error)}
            _ -> {:ok, Map.get(json, "payload", %{})}
          end

        safely(callback, result)
        %{state | pending: pending}
    end
  end

  defp server_message(json, state) do
    Enum.each(Map.keys(state.subscribers), &send(&1, {:rex_event, state.name, json}))
    relay(state, json)
  end

  defp send_request(state, method, payload, callback) do
    id = Integer.to_string(state.next + 1)
    text = Jason.encode!(%{type: "request", id: id, method: method, payload: payload || %{}})

    case Socket.send_text(state.socket, text) do
      :ok ->
        %{state | next: state.next + 1, pending: Map.put(state.pending, id, {method, callback})}
        |> log(:out, text)

      {:error, reason} ->
        safely(callback, {:error, "#{method}: #{inspect(reason)}"})
        state
    end
  end

  defp safely(callback, result) do
    callback.(result)
  rescue
    error -> Logger.warning("rex callback: #{Exception.message(error)}")
  end

  # Scheme hears the events one at a time and in order, through one relay.
  defp relay(state, json) do
    state = ensure_relay(state)
    send(state.relay, {:event, state.name, Jason.encode!(json)})
    state
  end

  defp ensure_relay(%{relay: pid} = state) when is_pid(pid) do
    if Process.alive?(pid), do: state, else: %{state | relay: spawn_link(&relay_loop/0)}
  end

  defp ensure_relay(state), do: %{state | relay: spawn_link(&relay_loop/0)}

  @doc false
  def relay_loop do
    receive do
      {:event, name, json} ->
        with handler when handler != nil <- Roots.get({:on_event, "rex"}) do
          Session.apply_callback(handler, [name, json], nil, {:rex, name})
        end

        __MODULE__.relay_loop()
    end
  end

  defp log(state, dir, text) do
    entry = %{at: System.system_time(:millisecond), dir: dir, text: String.slice(text, 0, 2_000)}
    %{state | log: Enum.take([entry | state.log], @log_max)}
  end
end
