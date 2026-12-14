defmodule Compos.Core.MCP.Conn do
  @moduledoc """
  One MCP server connection. Transports:

    stdio — %{"command" => c, "args" => [...], "env" => %{...}}: subprocess
    via Port, newline-delimited JSON-RPC.

    http — %{"url" => u, "headers" => [...]}: streamable HTTP; each request
    is a POST (run in a Task so a slow fetch never blocks status queries),
    responses may be plain JSON or a single-response SSE stream. The
    mcp-session-id from initialize is echoed on every later request.

  The handshake (initialize -> notifications/initialized -> tools/list) runs
  async on connect; when the tool list lands it is published via
  MCP.publish/2 and the editor gets a `mcp: <name> ready` message. Resources
  and prompts are asked for afterwards, and only when `initialize` advertised
  the capability — an unsolicited `resources/list` earns a -32601 from
  servers that have none, and a failed handshake request kills the
  connection. They are cold data (the hub's detail view), so they stay in
  this process rather than in the persistent_term the tool loop reads.

  Env and header values arrive literal. A spec written with "@VAR" key
  references resolves in Scheme (packages/keys.scm, called from
  packages/mcp.scm) before it reaches this process: where a secret lives
  is policy, and this module holds none.

  Requests in flight live in `pending` (id -> from | internal tag); a died
  subprocess fails them all instead of leaving callers hanging. Every frame
  in either direction, plus lifecycle notes, lands in a bounded `log` —
  what `l` shows in the hub, and the only way to see why a server that
  won't start won't start.
  """

  use GenServer, restart: :temporary
  require Logger

  alias Compos.Core.{Conn, JsonRpc, MCP, Session}

  @protocol "2025-06-18"
  @call_timeout 120_000

  def start_link({name, spec}) do
    GenServer.start_link(__MODULE__, {name, spec},
      name: {:via, Registry, {Compos.Core.MCPRegistry, name}}
    )
  end

  def status(pid), do: Conn.call(pid, :status, :busy)

  @doc "Call a tool; returns {:ok, text} | {:input_required, result} | {:error, msg}."
  def call_tool(pid, tool, args, extra_params \\ %{}, opts \\ []) do
    GenServer.call(pid, {:call_tool, tool, args, extra_params, opts[:slug]}, @call_timeout)
  catch
    :exit, reason -> {:error, "mcp call timed out or connection died: #{inspect(reason)}"}
  end

  @doc "Status plus the counts the hub lists: %{status, type, resources, prompts}."
  def summary(pid),
    do: Conn.call(pid, :summary, %{status: :busy, type: :unknown, resources: 0, prompts: 0})

  @doc "Everything the hub's detail view shows: server_info, resources, prompts."
  def detail(pid), do: Conn.call(pid, :detail, nil)

  @doc "The frame log, oldest first: [%{at, dir, text}]."
  def log(pid), do: Conn.call(pid, :log, [])

  @impl true
  def init({name, spec}) do
    Process.flag(:trap_exit, true)

    state = %{
      name: name,
      spec: spec,
      transport: nil,
      status: :connecting,
      buf: "",
      pending: %{},
      next_id: 1,
      server_info: %{},
      caps: %{},
      resources: [],
      prompts: [],
      log: [],
      last_slug: nil,
      # cleared when a server refuses the 2026-07-28 _meta (HTTP 400 or JSON-RPC error)
      elicitation_meta: true
    }

    {:ok, state, {:continue, :connect}}
  end

  @impl true
  def handle_continue(:connect, %{spec: %{"url" => url} = spec} = state) do
    headers =
      [
        {"accept", "application/json, text/event-stream"}
        | resolve_headers(spec["headers"] || %{})
      ]

    state = %{state | transport: {:http, url, headers, nil}}
    {:noreply, send_req(state, "initialize", initialize_params(), :initialize)}
  end

  def handle_continue(:connect, %{spec: %{"command" => _} = spec} = state) do
    case Conn.spawn(spec) do
      {:error, msg} ->
        {:noreply, fail_boot(state, msg)}

      {:ok, port, _exe} ->
        state = %{state | transport: {:stdio, port}}
        {:noreply, send_req(state, "initialize", initialize_params(), :initialize)}
    end
  end

  def handle_continue(:connect, state),
    do: {:noreply, fail_boot(state, "spec needs \"command\" (stdio) or \"url\" (http)")}

  @impl true
  def handle_call(:status, _from, state), do: {:reply, state.status, state}

  def handle_call(:summary, _from, state) do
    {:reply,
     %{
       status: state.status,
       type: transport_type(state),
       resources: length(state.resources),
       prompts: length(state.prompts)
     }, state}
  end

  def handle_call(:detail, _from, state) do
    {:reply,
     %{
       status: state.status,
       type: transport_type(state),
       server_info: state.server_info,
       resources: state.resources,
       prompts: state.prompts
     }, state}
  end

  def handle_call(:log, _from, state), do: {:reply, Conn.entries(state), state}

  def handle_call({:call_tool, tool, args, extra_params, slug}, from, state) do
    extra = extra_params || %{}
    params_without_meta = Map.merge(%{"name" => tool, "arguments" => args}, extra)
    attach_meta? = Map.get(state, :elicitation_meta, true) and not Map.has_key?(extra, "_meta")

    {params, tag} =
      if attach_meta? do
        {Map.put(params_without_meta, "_meta", elicitation_meta()),
         {:reply, from, {:retry_without_meta, params_without_meta}}}
      else
        {params_without_meta, {:reply, from}}
      end

    state = if slug, do: %{state | last_slug: slug}, else: state
    {:noreply, send_req(state, "tools/call", params, tag)}
  end

  # --- wire in (stdio) ------------------------------------------------------

  @impl true
  def handle_info({port, {:data, chunk}}, %{transport: {:stdio, port}} = state) do
    {frames, buf} = JsonRpc.decode_lines(state.buf <> chunk)
    state = Enum.reduce(frames, %{state | buf: buf}, &handle_message/2)
    {:noreply, state}
  end

  def handle_info({port, {:exit_status, code}}, %{transport: {:stdio, port}} = state) do
    Session.message("mcp: #{state.name} exited (#{code})")

    for {_, tag} <- state.pending do
      case reply_from(tag) do
        {:ok, from} -> GenServer.reply(from, {:error, "mcp server exited"})
        :error -> :ok
      end
    end

    :persistent_term.erase({:compos_mcp, state.name})
    state = log(state, :note, "process exited (#{code})")
    {:stop, :normal, if(code == 0, do: state, else: %{state | status: :error})}
  end

  # a Task doing an HTTP round-trip delivers the decoded response here
  def handle_info({:http_response, id, result}, state) do
    case result do
      {:ok, msg, session_id} ->
        state = store_session(state, session_id)
        {:noreply, handle_message(msg, state)}

      {:ok, msg, session_id, :retried} ->
        state =
          state
          |> store_session(session_id)
          |> strip_pending_retry(id)

        {:noreply, handle_message(msg, state)}

      {:error, reason} ->
        {tag, pending} = Map.pop(state.pending, id)
        state = %{state | pending: pending}

        case reply_from(tag) do
          {:ok, from} ->
            GenServer.reply(from, {:error, reason})
            {:noreply, state}

          :error when tag == nil ->
            {:noreply, state}

          :error ->
            {:noreply, fail_boot(state, reason)}
        end
    end
  end

  def handle_info({:elicitation_reply, id, response}, state) do
    {:noreply, send_msg(state, JsonRpc.response(id, response))}
  end

  def handle_info(:drop_elicitation_meta, state),
    do: {:noreply, Map.put(state, :elicitation_meta, false)}

  def handle_info(:stop_conn, state), do: {:stop, :normal, state}
  def handle_info({:EXIT, _, _}, state), do: {:noreply, state}
  def handle_info(_, state), do: {:noreply, state}

  # a connection that fails takes its log with it, and the hub would have
  # nothing to show for the row that just went red — leave the last words
  # (status, reason, frames) behind for MCP.last/1
  @impl true
  def terminate(reason, state) do
    Conn.leave(state, MCP, state.name, reason)

    case state.transport do
      {:stdio, port} -> Conn.close_port(port)
      _ -> :ok
    end

    :ok
  end

  # --- protocol -------------------------------------------------------------

  defp initialize_params do
    %{
      protocolVersion: @protocol,
      capabilities: %{elicitation: %{form: %{}}},
      clientInfo: %{name: "compos", version: "0.1.0"}
    }
  end

  defp elicitation_meta do
    %{
      "io.modelcontextprotocol/protocolVersion" => "2026-07-28",
      "io.modelcontextprotocol/clientInfo" => %{"name" => "compos", "version" => "0.1.0"},
      "io.modelcontextprotocol/clientCapabilities" => %{"elicitation" => %{"form" => %{}}}
    }
  end

  # every frame is logged before it is acted on, so the hub's log reads as
  # the conversation actually happened
  defp handle_message(msg, state), do: dispatch(msg, log(state, :in, msg))

  # responses to our requests
  defp dispatch(%{"id" => id} = msg, state) when not is_map_key(msg, "method") do
    {tag, pending} = Map.pop(state.pending, id)
    state = %{state | pending: pending}

    case {tag, msg} do
      {nil, _} ->
        state

      {{:reply, from}, msg} ->
        dispatch_tool_reply(from, nil, msg, state)

      {{:reply, from, retry}, msg} ->
        dispatch_tool_reply(from, retry, msg, state)

      # only the handshake is fatal: a server that declines to list its
      # resources still serves tools perfectly well
      {handshake, %{"error" => err}} when handshake in [:initialize, :tools] ->
        fail_boot(state, err["message"] || Jason.encode!(err))

      {_optional, %{"error" => _}} ->
        state

      {:initialize, %{"result" => result}} ->
        %{state | server_info: result["serverInfo"] || %{}, caps: result["capabilities"] || %{}}
        |> send_notification("notifications/initialized", %{})
        |> send_req("tools/list", %{}, :tools)

      {:tools, %{"result" => %{"tools" => tools}}} ->
        MCP.publish(state.name, tools, state.spec)
        Session.message("mcp: #{state.name} ready (#{length(tools)} tools)")
        MCP.notify(state.name, :ready)
        discover(%{state | status: :ready})

      {:resources, %{"result" => %{"resources" => rs}}} ->
        MCP.notify(state.name, :ready)
        %{state | resources: rs}

      {:prompts, %{"result" => %{"prompts" => ps}}} ->
        MCP.notify(state.name, :ready)
        %{state | prompts: ps}

      _ ->
        state
    end
  end

  # server-initiated: answer pings and stateful elicitation/create, ignore the rest
  defp dispatch(%{"method" => "ping", "id" => id}, state),
    do: send_msg(state, JsonRpc.response(id, %{}))

  defp dispatch(%{"method" => "elicitation/create", "id" => id, "params" => params}, state) do
    me = self()
    name = state.name
    slug = state.last_slug

    Task.Supervisor.start_child(Compos.Core.TaskSupervisor, fn ->
      response =
        Compos.Core.MCP.Elicitation.respond_stateful(name, nil, params || %{}, slug: slug)

      send(me, {:elicitation_reply, id, response})
    end)

    state
  end

  defp dispatch(_msg, state), do: state

  defp dispatch_tool_reply(from, {:retry_without_meta, retry_params}, %{"error" => err}, state) do
    if meta_rejection_error?(err) do
      state
      |> Map.put(:elicitation_meta, false)
      |> log(:note, "server rejected elicitation _meta; retrying without it")
      |> send_req("tools/call", retry_params, {:reply, from})
    else
      GenServer.reply(from, {:error, err["message"] || Jason.encode!(err)})
      state
    end
  end

  defp dispatch_tool_reply(
         from,
         _retry,
         %{"result" => %{"resultType" => "input_required"} = result},
         state
       ) do
    GenServer.reply(from, {:input_required, result})
    state
  end

  defp dispatch_tool_reply(from, _retry, %{"result" => result}, state) do
    GenServer.reply(from, result_text(result))
    state
  end

  defp dispatch_tool_reply(from, _retry, %{"error" => err}, state) do
    GenServer.reply(from, {:error, err["message"] || Jason.encode!(err)})
    state
  end

  defp dispatch_tool_reply(from, _retry, msg, state) do
    GenServer.reply(from, {:error, "unexpected mcp response: #{Jason.encode!(msg)}"})
    state
  end

  @doc false
  def meta_rejection_error?(%{"code" => -32022}), do: true

  def meta_rejection_error?(err) when is_map(err) do
    msg = err["message"]
    data = err["data"]

    data_text =
      cond do
        is_binary(data) -> data
        data == nil -> ""
        true -> Jason.encode!(data)
      end

    text =
      [msg, data_text]
      |> Enum.filter(&is_binary/1)
      |> Enum.join(" ")
      |> String.downcase()

    String.contains?(text, "unsupported protocol version") or
      String.contains?(text, "io.modelcontextprotocol/") or
      (String.contains?(text, "protocol") and String.contains?(text, "2026-07-28"))
  end

  def meta_rejection_error?(_), do: false

  # the optional halves of the protocol, asked for only where advertised
  defp discover(state) do
    Enum.reduce([{"resources", :resources}, {"prompts", :prompts}], state, fn {cap, tag}, acc ->
      if is_map(state.caps[cap]),
        do: send_req(acc, "#{cap}/list", %{}, tag),
        else: acc
    end)
  end

  defp result_text(%{"isError" => true} = result), do: {:error, content_text(result)}
  defp result_text(result), do: {:ok, content_text(result)}

  defp content_text(%{"content" => blocks}) when is_list(blocks) do
    blocks
    |> Enum.map(fn
      %{"type" => "text", "text" => t} -> t
      %{"type" => other} -> "[#{other} content]"
      _ -> ""
    end)
    |> Enum.join("\n")
  end

  defp content_text(result), do: Jason.encode!(result)

  # --- wire out -------------------------------------------------------------

  defp send_req(state, method, params, tag) do
    id = state.next_id

    %{state | next_id: id + 1, pending: Map.put(state.pending, id, tag)}
    |> send_msg(JsonRpc.request(id, method, params))
  end

  defp send_notification(state, method, params),
    do: send_msg(state, JsonRpc.notification(method, params))

  defp send_msg(state, msg), do: state |> log(:out, msg) |> transmit(msg)

  defp transmit(%{transport: {:stdio, port}} = state, msg) do
    Port.command(port, JsonRpc.encode(msg))
    state
  end

  defp transmit(%{transport: {:http, url, headers, session_id}} = state, msg) do
    me = self()
    id = msg["id"]

    headers =
      if session_id, do: [{"mcp-session-id", session_id} | headers], else: headers

    post = fn m -> Req.post(url, json: m, headers: headers, receive_timeout: @call_timeout) end

    Task.Supervisor.start_child(Compos.Core.TaskSupervisor, fn ->
      first = post.(msg)

      # a server older than 2026-07-28 may refuse the elicitation _meta with a
      # 400: send the call again without it, and stop sending it to that server
      {reply, retried?} =
        case {first, msg} do
          {{:ok, %{status: 400}}, %{"params" => %{"_meta" => _} = params}} ->
            send(me, :drop_elicitation_meta)
            {post.(%{msg | "params" => Map.delete(params, "_meta")}), true}

          _ ->
            {first, false}
        end

      case reply do
        {:ok, %{status: status, body: body, headers: rh}} when status in 200..299 ->
          sid = rh |> Map.get("mcp-session-id", []) |> List.first()

          if id do
            case decode_http_body(body, id) do
              nil ->
                send(me, {:http_response, id, {:error, "empty mcp response"}})

              decoded ->
                ok =
                  if retried?,
                    do: {:ok, decoded, sid, :retried},
                    else: {:ok, decoded, sid}

                send(me, {:http_response, id, ok})
            end
          end

        {:ok, %{status: status, body: body}} ->
          if id, do: send(me, {:http_response, id, {:error, http_error(status, body)}})

        {:error, e} ->
          if id, do: send(me, {:http_response, id, {:error, Exception.message(e)}})
      end
    end)

    state
  end

  defp http_error(status, body) when body in [nil, ""], do: "mcp http #{status}"

  defp http_error(status, body) when is_binary(body),
    do: "mcp http #{status}: #{String.slice(body, 0, 300)}"

  defp http_error(status, body), do: "mcp http #{status}: #{inspect(body, limit: 20)}"

  @doc false
  # streamable HTTP responses: plain JSON map, or an SSE stream whose data
  # lines each carry a JSON-RPC message — pick the response matching id.
  def decode_http_body(body, id) when is_binary(body) do
    if String.contains?(body, "data:") do
      body
      |> String.split("\n")
      |> Enum.filter(&String.starts_with?(&1, "data:"))
      |> Enum.flat_map(fn "data:" <> data ->
        case Jason.decode(String.trim(data)) do
          {:ok, msg} -> [msg]
          _ -> []
        end
      end)
      |> Enum.find(&(&1["id"] == id))
    else
      case Jason.decode(body) do
        {:ok, msg} -> msg
        _ -> nil
      end
    end
  end

  def decode_http_body(body, _id) when is_map(body), do: body
  def decode_http_body(_, _), do: nil

  # --- misc -----------------------------------------------------------------

  defp reply_from({:reply, from}), do: {:ok, from}
  defp reply_from({:reply, from, _retry}), do: {:ok, from}
  defp reply_from(_), do: :error

  defp strip_pending_retry(state, id) do
    case Map.get(state.pending, id) do
      {:reply, from, _retry} -> %{state | pending: Map.put(state.pending, id, {:reply, from})}
      _ -> state
    end
  end

  defp store_session(%{transport: {:http, url, headers, nil}} = state, sid) when is_binary(sid),
    do: %{state | transport: {:http, url, headers, sid}}

  defp store_session(state, _), do: state

  defp resolve_headers(headers),
    do: for({k, v} <- headers, do: {k, to_string(v)})

  defp transport_type(%{transport: {:stdio, _}}), do: :stdio
  defp transport_type(%{transport: {:http, _, _, _}}), do: :http
  defp transport_type(_), do: :unknown

  defp log(state, dir, msg), do: Conn.log(state, dir, msg)
  defp fail_boot(state, msg), do: Conn.fail_boot(state, "mcp", msg)
end
