defmodule Compos.Core.Agent.Backend.RexClaude do
  @moduledoc """
  Claude Code, live: the real interactive `claude` running in a Rex block,
  driven the way a person drives it in a shell. No adapter and no protocol
  between compos and the program: a prompt is pasted into the block's
  terminal and Enter pressed; Esc cancels; a permission is answered with
  the key the dialog names.

  What the chat draws comes from the program's own records, never from the
  screen:

    * the session transcript Claude Code writes, `~/.claude/projects/...
      /SESSION.jsonl`, followed with `tail -F` from where this thread
      attached: text, thinking, tool calls and their results, usage
    * the hooks this backend installs with `--settings`: SessionStart says
      the program is up and where its transcript is, Stop ends the turn,
      PreToolUse and Notification make a permission prompt

  The block outlives compos. The thread keeps the Claude session id
  (`session` event, then `resume-session`), and this backend keeps which
  block runs it: a thread that comes back attaches to the same live
  program, or runs `claude --resume` in a new block when it is gone. The
  person can open the block's terminal at any time and type into the same
  session.
  """

  use Compos.Core.Agent.Backend
  use GenServer, restart: :temporary

  require Logger

  alias Compos.Core.Agent.Backend
  alias Compos.Core.Rex, as: RexConn

  @flavor "com.superlogical.terminal.shell"

  # --- behaviour --------------------------------------------------------------

  @impl Backend
  def capabilities, do: [:models]

  @impl Backend
  def set_model(pid, model_id), do: GenServer.call(pid, {:set_model, model_id})

  @doc "The Rex block this thread's program runs in: {server, session, block}, or nil."
  def block(pid), do: GenServer.call(pid, :block)

  # --- server -----------------------------------------------------------------

  @impl GenServer
  def init({config, owner}) do
    resume = present(Map.get(config, "resume-session"))
    sid = resume || uuid()

    state = %{
      config: config,
      owner: owner,
      server: present(Map.get(config, "rex-server")) || "local",
      sid: sid,
      rex_session: nil,
      block: nil,
      # the program has said SessionStart: typing now reaches its prompt
      up: false,
      # prompts that came before the program was up, oldest first
      waiting: [],
      turn: false,
      tool_started: %{},
      seen: MapSet.new(),
      usage: %{},
      transcript: nil,
      tails: %{},
      partial: %{},
      last_tool: nil,
      perm: 0
    }

    File.mkdir_p!(dir())
    RexConn.subscribe(state.server, self())

    state =
      case {resume, live_block(state.server, sid)} do
        {r, {rs, block}} when is_binary(r) ->
          # the program never stopped: attach to it, and its transcript is
          # where its SessionStart said it was
          state = %{state | rex_session: rs, block: block, up: true}
          state = follow_events(state)
          follow_transcript(state, read_transcript_path(sid))

        _ ->
          launch(state, resume)
      end

    emit(state, type: :session, id: sid, resumed: is_binary(resume), loadable: true)
    {:ok, emit(state, type: :ready)}
  end

  @impl GenServer
  def handle_call({:prompt, text, _context}, _from, %{up: false} = state),
    do: {:reply, :ok, %{state | waiting: state.waiting ++ [text], turn: true}}

  def handle_call({:prompt, text, _context}, _from, state),
    do: {:reply, :ok, type_prompt(%{state | turn: true}, text)}

  def handle_call(:cancel, _from, state) do
    write(state, "\e")
    {:reply, :ok, state}
  end

  def handle_call({:set_model, model}, _from, %{up: true} = state) do
    write(state, "/model " <> model <> "\r")
    {:reply, :ok, put_in(state.config["model"], model)}
  end

  def handle_call({:set_model, model}, _from, state),
    do: {:reply, :ok, put_in(state.config["model"], model)}

  # the dialog's own keys: 1 yes, 2 yes and do not ask again, Esc no
  def handle_call({:respond_permission, _id, option}, _from, state) do
    write(state, if(option in ["1", "2"], do: option, else: "\e"))
    {:reply, :ok, state}
  end

  def handle_call(:block, _from, state),
    do: {:reply, state.block && {state.server, state.rex_session, state.block}, state}

  @impl GenServer
  def handle_info({port, {:data, data}}, state) when is_port(port) do
    case Map.get(state.tails, port) do
      nil -> {:noreply, state}
      kind -> {:noreply, ingest(state, port, kind, data)}
    end
  end

  def handle_info({port, {:exit_status, _}}, state) when is_port(port),
    do: {:noreply, %{state | tails: Map.delete(state.tails, port)}}

  def handle_info({:rex_event, _name, json}, state), do: {:noreply, rex_event(state, json)}

  def handle_info({:launched, rs, block}, state) do
    remember_block(state.server, state.sid, rs, block)
    {:noreply, %{state | rex_session: rs, block: block}}
  end

  def handle_info({:launch_failed, why}, state) do
    state = emit(state, type: :error, text: "Rex could not start claude: " <> why)
    emit(state, type: :dead, exit: 1)
    {:noreply, state}
  end

  def handle_info(_msg, state), do: {:noreply, state}

  @impl GenServer
  def terminate(_reason, state) do
    # the program stays: it is the person's as much as the chat's
    Enum.each(Map.keys(state.tails), &stop_tail/1)
    :ok
  end

  # --- launch -----------------------------------------------------------------

  defp launch(state, resume) do
    state = follow_events(state)
    cfg = state.config
    words = command(cfg, state.sid, resume)
    cwd = Map.get(cfg, "cwd") || File.cwd!()
    label = session_label(cfg)
    server = state.server
    me = self()

    ensure_connection(server)

    spec = %{flavor: @flavor, options: %{cwd: Path.expand(cwd), command: words}}

    Task.start(fn ->
      result =
        with {:ok, rs} <- rex_session(server, label) do
          case rs do
            {:new, _} ->
              with {:ok, v} <-
                     RexConn.call(server, "session.create", %{
                       label: label,
                       initial_windows: [%{layout: %{block: spec}}]
                     }) do
                ids = get_in(v, ["initial_windows", Access.at(0), "block_ids"]) || []
                {:ok, v["session_id"], List.first(ids)}
              end

            {:old, id} ->
              with {:ok, v} <-
                     RexConn.call(server, "session.new_window", %{
                       session_id: id,
                       focus: false,
                       layout: %{block: spec}
                     }),
                   do: {:ok, id, List.first(v["block_ids"] || [])}
          end
        end

      case result do
        {:ok, rs, block} when is_binary(block) -> send(me, {:launched, rs, block})
        {:ok, _, _} -> send(me, {:launch_failed, "no block came back"})
        {:error, why} -> send(me, {:launch_failed, to_string(why)})
      end
    end)

    state
  end

  defp rex_session(server, label) do
    with {:ok, v} <- RexConn.call(server, "session.attach_all", %{event_scope: "all"}) do
      case Enum.find(v["sessions"] || [], &(&1["label"] == label)) do
        nil -> {:ok, {:new, label}}
        s -> {:ok, {:old, s["session_id"]}}
      end
    end
  end

  defp ensure_connection(server) do
    if is_nil(RexConn.whereis(server)) and server == "local" do
      RexConn.start(server, RexConn.default_socket())
      RexConn.subscribe(server, self())
    end
  end

  @doc false
  def command(cfg, sid, resume) do
    env =
      for [k, v] <- Map.get(cfg, "env") || [], do: "#{k}=#{v}"

    claude = present(Map.get(cfg, "claude")) || "claude"

    args =
      if(resume, do: ["--resume", sid], else: ["--session-id", sid]) ++
        ["--settings", settings_file(sid)] ++
        mcp_args(cfg, sid) ++
        opt("--model", present(Map.get(cfg, "model"))) ++
        opt("--append-system-prompt", present(Map.get(cfg, "system"))) ++
        (Map.get(cfg, "claude-args") || [])

    if env == [], do: [claude | args], else: ["env" | env] ++ [claude | args]
  end

  defp opt(_flag, nil), do: []
  defp opt(flag, v), do: [flag, v]

  defp mcp_args(cfg, sid) do
    servers = Map.get(cfg, "mcp-servers") || Map.get(cfg, "mcp_servers") || []
    slug = Map.get(cfg, "slug")

    entries =
      for flat <- servers, is_list(flat), into: %{} do
        m = flat |> Enum.chunk_every(2) |> Map.new(fn [k, v] -> {to_string(k), v} end)
        {to_string(m["name"]), mcp_entry(m, slug)}
      end

    if entries == %{} do
      []
    else
      path = Path.join(dir(), sid <> ".mcp.json")
      File.write!(path, Jason.encode!(%{"mcpServers" => entries}))
      ["--mcp-config", path]
    end
  end

  defp mcp_entry(%{"url" => url} = m, _slug) when is_binary(url),
    do: %{"type" => m["type"] || "http", "url" => url, "headers" => pairs(m["headers"])}

  defp mcp_entry(m, slug) do
    env = pairs(m["env"])
    env = if slug && !Map.has_key?(env, "COMPOS_AGENT"), do: Map.put(env, "COMPOS_AGENT", to_string(slug)), else: env
    %{"command" => m["command"], "args" => m["args"] || [], "env" => env}
  end

  defp pairs(list), do: Map.new(for [k, v] <- list || [], do: {to_string(k), to_string(v)})

  # the hooks append what Claude Code tells them, one JSON line each, to
  # this session's events file, which follow_events reads
  defp settings_file(sid) do
    events = events_file(sid)
    cmd = "{ cat; echo; } >> '" <> events <> "'"
    hook = [%{"hooks" => [%{"type" => "command", "command" => cmd}]}]
    all = [%{"matcher" => "*", "hooks" => [%{"type" => "command", "command" => cmd}]}]

    path = Path.join(dir(), sid <> ".settings.json")

    File.write!(
      path,
      Jason.encode!(%{
        "hooks" => %{
          "SessionStart" => hook,
          "Stop" => hook,
          "Notification" => hook,
          "PreToolUse" => all
        }
      })
    )

    path
  end

  defp session_label(cfg) do
    buf = Map.get(cfg, "buffer")

    with true <- is_binary(buf),
         {:ok, label} when is_binary(label) <-
           Backend.scheme("(lambda (b) (if (boundp 'rex-agent-session-label) (rex-agent-session-label b) #f))", [buf]) do
      label
    else
      _ -> "compos"
    end
  end

  # --- typing -----------------------------------------------------------------

  defp type_prompt(state, text) do
    # a paste, so newlines stay in the prompt; Enter goes once the paste is in
    me = {state.server, state.rex_session, state.block}

    method(me, "\e[200~" <> text <> "\e[201~", fn
      {:ok, _} -> method(me, "\r", fn _ -> :ok end)
      _ -> :ok
    end)

    state
  end

  defp write(%{block: nil}, _), do: :ok
  defp write(state, data), do: method({state.server, state.rex_session, state.block}, data, fn _ -> :ok end)

  defp method({server, rs, block}, data, k) do
    RexConn.request(
      server,
      "com.superlogical.terminal.write",
      %{session_id: rs, block_id: block, args: %{data: data}},
      k
    )
  end

  # --- following --------------------------------------------------------------

  defp follow_events(state) do
    path = events_file(state.sid)
    unless File.exists?(path), do: File.write!(path, "")
    # only what happens from now on: an old SessionStart says nothing new
    tail(state, path, :events, File.stat!(path).size)
  end

  defp follow_transcript(state, nil), do: state
  defp follow_transcript(%{transcript: path} = state, path), do: state

  defp follow_transcript(state, path) do
    size =
      case File.stat(path) do
        {:ok, %{size: s}} -> s
        _ -> 0
      end

    tail(%{state | transcript: path}, path, :transcript, size)
  end

  defp tail(state, path, kind, from) do
    exe = System.find_executable("tail") || "/usr/bin/tail"

    port =
      Port.open({:spawn_executable, exe}, [
        :binary,
        :exit_status,
        args: ["-c", "+#{from + 1}", "-F", path]
      ])

    %{state | tails: Map.put(state.tails, port, kind)}
  end

  defp stop_tail(port) do
    case Port.info(port, :os_pid) do
      {:os_pid, pid} -> System.cmd("kill", [to_string(pid)], stderr_to_stdout: true)
      _ -> :ok
    end

    Port.close(port)
  catch
    _, _ -> :ok
  end

  defp ingest(state, port, kind, data) do
    {lines, rest} = split(Map.get(state.partial, port, "") <> data)
    state = %{state | partial: Map.put(state.partial, port, rest)}

    Enum.reduce(lines, state, fn line, st ->
      case Jason.decode(line) do
        {:ok, json} when kind == :events -> hook(st, json)
        {:ok, json} -> record(st, json)
        _ -> st
      end
    end)
  end

  defp split(buf) do
    parts = String.split(buf, "\n")
    {Enum.reject(Enum.drop(parts, -1), &(&1 == "")), List.last(parts)}
  end

  # --- hooks ------------------------------------------------------------------

  defp hook(state, %{"hook_event_name" => "SessionStart"} = j) do
    if path = present(j["transcript_path"]), do: File.write!(transcript_note(state.sid), path)
    state = follow_transcript(state, present(j["transcript_path"]))
    waiting = state.waiting
    state = %{state | up: true, waiting: []}
    Enum.reduce(waiting, state, &type_prompt(&2, &1))
  end

  # Stop does not end the turn: Claude Code buffers its transcript, and the
  # turn's last lines land after the hook has run. The Stop hook is there
  # for what it writes to the transcript, a stop_hook_summary, which comes
  # after those lines (see entry/2).
  defp hook(state, %{"hook_event_name" => "Stop"}), do: state

  defp hook(state, %{"hook_event_name" => "PreToolUse"} = j),
    do: %{state | last_tool: j}

  defp hook(state, %{"hook_event_name" => "Notification"} = j) do
    msg = j["message"] || ""

    if j["notification_type"] == "permission_prompt" or msg =~ ~r/permission/i do
      tool = state.last_tool || %{}
      n = state.perm + 1

      %{state | perm: n}
      |> emit(
        type: :permission,
        "rpc-id": n,
        title: msg,
        kind: tool["tool_name"] || "",
        raw: Jason.encode!(%{"name" => tool["tool_name"], "input" => tool["tool_input"]}),
        options: [["1", "Yes", "allow_once"], ["2", "Yes, and don't ask again", "allow_always"], ["no", "No", "reject_once"]]
      )
    else
      state
    end
  end

  defp hook(state, _), do: state

  # --- transcript -------------------------------------------------------------

  defp record(state, %{"uuid" => uuid} = j) do
    if MapSet.member?(state.seen, uuid) or not state.turn do
      state
    else
      entry(%{state | seen: MapSet.put(state.seen, uuid)}, j)
    end
  end

  defp record(state, _), do: state

  defp entry(state, %{"type" => "assistant", "message" => m}) when is_map(m) do
    state = track_usage(state, m)

    Enum.reduce(List.wrap(m["content"]), state, fn
      %{"type" => "text", "text" => t}, st ->
        emit(st, type: :chunk, text: t)

      %{"type" => "thinking", "thinking" => t}, st ->
        emit(st, type: :thought, text: t)

      %{"type" => "tool_use", "id" => id, "name" => name} = c, st ->
        emit(st,
          type: :"tool-call",
          id: id,
          name: name,
          input: Jason.encode!(c["input"] || %{}),
          title: name,
          kind: "",
          status: "in_progress"
        )

      _, st ->
        st
    end)
  end

  defp entry(state, %{"type" => "user", "message" => %{"content" => content}}) when is_binary(content) do
    if String.starts_with?(content, "[Request interrupted"), do: end_turn(state, "cancelled"), else: state
  end

  defp entry(state, %{"type" => "user", "message" => %{"content" => content}}) when is_list(content) do
    if Enum.any?(content, &match?(%{"type" => "text", "text" => "[Request interrupted" <> _}, &1)) do
      end_turn(state, "cancelled")
    else
      entry_results(state, content)
    end
  end

  # the transcript's own end of a turn: after the reply, always
  defp entry(state, %{"type" => "system", "subtype" => sub}) when sub in ["stop_hook_summary", "turn_duration"],
    do: end_turn(state, "end_turn")

  defp entry(state, _), do: state

  defp entry_results(state, content) do
    Enum.reduce(content, state, fn
      %{"type" => "tool_result", "tool_use_id" => id} = c, st ->
        emit(st,
          type: :"tool-update",
          id: id,
          status: if(c["is_error"], do: "failed", else: "completed"),
          text: result_text(c["content"])
        )

      _, st ->
        st
    end)
  end

  defp end_turn(%{turn: false} = state, _), do: state

  defp end_turn(state, reason) do
    state = emit_usage(state)
    %{state | turn: false, usage: %{}} |> emit(type: :"turn-end", "stop-reason": reason)
  end

  defp result_text(s) when is_binary(s), do: s

  defp result_text(list) when is_list(list),
    do: Enum.map_join(list, "\n", fn %{"type" => "text", "text" => t} -> t; _ -> "" end)

  defp result_text(_), do: ""

  # one API message is written as many entries, each with the same usage
  defp track_usage(state, %{"id" => id, "usage" => u}) when is_map(u),
    do: %{state | usage: Map.put(state.usage, id, u)}

  defp track_usage(state, _), do: state

  defp emit_usage(%{usage: u} = state) when map_size(u) == 0, do: state

  defp emit_usage(state) do
    sum = fn key -> state.usage |> Map.values() |> Enum.map(&(&1[key] || 0)) |> Enum.sum() end

    emit(state,
      type: :usage,
      input: sum.("input_tokens"),
      output: sum.("output_tokens"),
      "cache-read": sum.("cache_read_input_tokens"),
      "cache-write": sum.("cache_creation_input_tokens")
    )
  end

  # --- Rex events -------------------------------------------------------------

  defp rex_event(state, %{"type" => "event", "payload" => %{"type" => "session_event", "payload" => p}}) do
    ev = p["event"] || %{}
    inner = ev["payload"] || %{}

    cond do
      inner["block_id"] != state.block or is_nil(state.block) -> state
      ev["type"] == "block_closed" -> gone(state, 0)
      ev["type"] == "block_event" and inner["name"] == "child_exited" -> gone(state, get_in(inner, ["payload", "exit_code"]) || 0)
      true -> state
    end
  end

  defp rex_event(state, _), do: state

  defp gone(state, code) do
    forget_block(state.sid)

    state =
      if state.turn,
        do: state |> emit(type: :error, text: "claude exited in its Rex block") |> emit(type: :"turn-failed"),
        else: state

    emit(state, type: :dead, exit: code)
    %{state | block: nil, turn: false}
  end

  # --- where things are ---------------------------------------------------------

  defp dir, do: Path.join(System.tmp_dir!(), "compos-rex-claude")
  defp events_file(sid), do: Path.join(dir(), sid <> ".events")
  defp transcript_note(sid), do: Path.join(dir(), sid <> ".transcript")
  defp block_note(sid), do: Path.join(dir(), sid <> ".block")

  defp read_transcript_path(sid) do
    case File.read(transcript_note(sid)) do
      {:ok, p} -> present(String.trim(p))
      _ -> nil
    end
  end

  defp remember_block(server, sid, rs, block),
    do: File.write!(block_note(sid), Jason.encode!(%{server: server, session: rs, block: block}))

  defp forget_block(sid), do: File.rm(block_note(sid))

  # the block a former thread left running, when Rex still lists it
  defp live_block(server, sid) do
    with {:ok, text} <- File.read(block_note(sid)),
         {:ok, %{"server" => ^server, "session" => rs, "block" => block}} <- Jason.decode(text),
         {:ok, v} <- RexConn.call(server, "session.list_blocks", %{session_id: rs}),
         true <- Enum.any?(v["blocks"] || [], &(&1["block_id"] == block)) do
      {rs, block}
    else
      _ -> nil
    end
  end

  # --- helpers ------------------------------------------------------------------

  defp emit(state, kvs) do
    {kvs, started} = Backend.time_tool(kvs, Map.get(state, :tool_started, %{}))
    send(state.owner, {:backend_event, Backend.plist(kvs)})
    Map.put(state, :tool_started, started)
  end

  defp present(v) when is_binary(v) and v != "", do: v
  defp present(_), do: nil

  defp uuid do
    <<a::32, b::16, c::16, d::16, e::48>> = :crypto.strong_rand_bytes(16)
    c = Bitwise.bor(Bitwise.band(c, 0x0FFF), 0x4000)
    d = Bitwise.bor(Bitwise.band(d, 0x3FFF), 0x8000)

    :io_lib.format("~8.16.0b-~4.16.0b-~4.16.0b-~4.16.0b-~12.16.0b", [a, b, c, d, e])
    |> IO.iodata_to_binary()
  end
end
