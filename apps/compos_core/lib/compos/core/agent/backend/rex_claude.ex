defmodule Compos.Core.Agent.Backend.RexClaude do
  @moduledoc """
  Claude Code, live: the real interactive `claude` in a Rex block, driven
  through its terminal and read from its screen. Nothing but Rex:

    * a prompt is keystrokes, pasted into the terminal with Enter after
      it; Esc cancels; a permission is answered with the key its dialog
      names (1, 2, Esc)
    * the turn's state is the record Claude Code keeps on the block, which
      Rex sends as program_status_changed: working, blocked, done
    * the turn's text is the screen: when the record says done, the text
      the block's scrollback gained since the turn began, as Rex formats
      it (`format` "text"), without the input box at its foot

  A turn typed in the terminal itself shows in the chat the same way. The
  block outlives compos: a thread that comes back drives the same block
  (`rex-block` and `rex-session` in its config name one started by hand).
  """

  use Compos.Core.Agent.Backend
  use GenServer, restart: :temporary

  require Logger

  alias Compos.Core.Agent.Backend
  alias Compos.Core.Rex, as: RexConn

  @flavor "com.superlogical.terminal.shell"
  @chunk 262_144

  # The programs a rex chat can drive. Each one: its executable, the mark
  # that opens its input line, and the mark that opens each part of its
  # reply (agy has none: its reply is the paragraphs under the prompt).
  # What Rex says of their state (working, blocked, done) is the same for
  # all of them.
  @programs %{
    "claude" => %{exe: "claude", prompt: "❯", reply: "⏺"},
    "codex" => %{exe: "codex", prompt: "›", reply: "•"},
    "gemini" => %{exe: "gemini", prompt: ">", reply: "✦"},
    "agy" => %{exe: "agy", prompt: ">", reply: nil}
  }

  @doc "The program CFG names ('rex-program), as {NAME, PROFILE}; claude when none."
  def profile(cfg) do
    name = present(Map.get(cfg, "rex-program")) || "claude"
    {name, Map.get(@programs, name, @programs["claude"])}
  end

  defp prof(state), do: state.config |> profile() |> elem(1)

  # --- behaviour --------------------------------------------------------------

  @impl Backend
  def capabilities, do: [:models]

  @impl Backend
  def set_model(pid, model_id), do: GenServer.call(pid, {:set_model, model_id})

  @doc "The Rex block this thread drives: {server, session, block}, or nil."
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
      # Claude Code has put its record on the block: it reads keys now
      up: false,
      # prompts that came before it was up, oldest first
      waiting: [],
      # a turn is open: ours (we typed), or one typed in the terminal
      turn: nil,
      # where the turn's text starts in the screen text
      mark: 0,
      program: nil,
      perm: 0,
      # the reply text this turn has already put in the chat, and whether a
      # prompt typed in the terminal has been shown
      sent: "",
      asked: false,
      # the reply is the terminal's own layout: it goes in a preformatted
      # block, opened with its first text and closed with the turn
      fenced: false
    }

    File.mkdir_p!(dir())
    RexConn.subscribe(state.server, self())

    attach = present(Map.get(config, "rex-block"))

    state =
      case {attach && present(Map.get(config, "rex-session")), live_block(state.server, sid)} do
        # a block named by the chat, or the one this thread left running:
        # drive it as it is
        {rs, _} when is_binary(rs) -> attached(state, rs, attach)
        {_, {rs, block}} when is_binary(resume) -> attached(state, rs, block)
        _ -> launch(state, resume)
      end

    emit(state, type: :session, id: sid, resumed: is_binary(resume), loadable: true)
    {:ok, emit(state, type: :ready)}
  end

  defp attached(state, rs, block) do
    remember_block(state.server, state.sid, rs, block)
    tell_chat(state.config, block)
    state = %{state | rex_session: rs, block: block, up: true}
    screen(state, :mark)
    watch(state)
    state
  end

  # the block's terminal buffer, as the Rex list opens it, tells this
  # process every screen it settles on: the turn streams from those
  defp watch(%{block: nil}), do: :ok

  defp watch(state) do
    me = self()
    block = state.block

    Task.start(fn ->
      with {:ok, buf} when is_binary(buf) <-
             Backend.scheme("(lambda (id) (let ((b (rex-block id))) (if b (rex-visit-block! b) #f)))", [block]),
           [{pid, _} | _] <- Registry.lookup(Compos.Core.TerminalRegistry, buf) do
        GenServer.call(pid, {:watch, me})
      end
    end)

    :ok
  end

  @impl GenServer
  def handle_call({:prompt, text, _context}, _from, %{waiting: [_ | _]} = state),
    do: {:reply, :ok, %{state | waiting: state.waiting ++ [text], turn: :ours}}

  def handle_call({:prompt, text, _context}, _from, %{up: false} = state),
    do: {:reply, :ok, %{state | waiting: state.waiting ++ [text], turn: :ours}}

  def handle_call({:prompt, text, _context}, _from, state),
    do: {:reply, :ok, type_prompt(%{state | turn: :ours}, text)}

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
  def handle_info({:rex_event, _name, json}, state), do: {:noreply, rex_event(state, json)}

  def handle_info({:launched, rs, block}, state) do
    remember_block(state.server, state.sid, rs, block)
    tell_chat(state.config, block)
    {:noreply, %{state | rex_session: rs, block: block}}
  end

  def handle_info({:launch_failed, why}, state) do
    state = emit(state, type: :error, text: "Rex could not start claude: " <> why)
    emit(state, type: :dead, exit: 1)
    {:noreply, state}
  end

  # the screen, read for a purpose: where a turn starts, what it said, what
  # a dialog asks
  def handle_info({:screen, why, {:ok, text}}, state), do: {:noreply, screen_read(state, why, text)}

  def handle_info({:screen, why, {:error, msg}}, state) do
    Logger.debug("rex-claude screen #{inspect(why)}: #{msg}")
    {:noreply, if(why == :done, do: end_turn(state, "end_turn"), else: state)}
  end

  # a prompt that waits for the input box goes in when a screen shows it
  def handle_info({:rex_screen, block, text}, %{block: block, up: true, waiting: [_ | _]} = state) do
    {:noreply, if(ready?(text, prof(state)), do: flush(state), else: state)}
  end

  def handle_info({:rex_screen, block, text}, %{block: block, turn: turn} = state) when not is_nil(turn),
    do: {:noreply, stream(state, text)}

  def handle_info(_msg, state), do: {:noreply, state}

  # --- launch -----------------------------------------------------------------

  defp launch(state, resume) do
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
    env = for [k, v] <- Map.get(cfg, "env") || [], do: "#{k}=#{v}"
    {name, p} = profile(cfg)
    # the block's shell has no login PATH: name the program by its path
    exe = present(Map.get(cfg, "rex-exe")) || System.find_executable(p.exe) || p.exe
    model = present(Map.get(cfg, "model"))

    args =
      case name do
        "claude" ->
          if(resume, do: ["--resume", sid], else: ["--session-id", sid]) ++
            mcp_args(cfg, sid, "--mcp-config") ++
            opt("--model", model) ++
            opt("--append-system-prompt", present(Map.get(cfg, "system")))

        # agy takes no MCP servers for one session (--settings refuses
        # mcpServers): it reads its own config, where `agy mcp add` puts them
        "agy" ->
          []

        _ ->
          opt("-m", model)
      end ++ (Map.get(cfg, "rex-args") || [])

    if env == [], do: [exe | args], else: ["env" | env] ++ [exe | args]
  end

  defp opt(_flag, nil), do: []
  defp opt(flag, v), do: [flag, v]

  defp mcp_args(cfg, sid, flag) do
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
      [flag, path]
    end
  end

  defp mcp_entry(%{"url" => url} = m, _slug) when is_binary(url),
    do: %{"type" => m["type"] || "http", "url" => url, "headers" => pairs(m["headers"])}

  defp mcp_entry(m, slug) do
    env = pairs(m["env"])

    env =
      if slug && !Map.has_key?(env, "COMPOS_AGENT"),
        do: Map.put(env, "COMPOS_AGENT", to_string(slug)),
        else: env

    %{"command" => m["command"], "args" => m["args"] || [], "env" => env}
  end

  defp pairs(list), do: Map.new(for [k, v] <- list || [], do: {to_string(k), to_string(v)})

  # the chat learns its block, so the Rex list can name the block after it
  defp tell_chat(cfg, block) do
    case Map.get(cfg, "buffer") do
      buf when is_binary(buf) ->
        Backend.scheme("(lambda (b id) (if (boundp 'rex-agent-block!) (rex-agent-block! b id) #f))", [buf, block])

      _ ->
        :ok
    end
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

  # --- keys -------------------------------------------------------------------

  # where the turn starts is read first, then the prompt goes in: a paste,
  # so its newlines stay in it, and Enter once the paste is in
  defp type_prompt(state, text) do
    # the Rex list may not have known the block when it came up
    watch(state)
    screen(state, {:type, text})
    state |> Map.put(:typed, text) |> Map.put(:prompt_text, text) |> Map.put(:worked, false)
  end

  defp type_prompt_again(state, text) do
    screen(state, {:type, text})
    state
  end

  defp paste(state, text) do
    me = {state.server, state.rex_session, state.block}

    method(me, "\e[200~" <> text <> "\e[201~", fn
      {:ok, _} -> method(me, "\r", fn _ -> :ok end)
      _ -> :ok
    end)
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

  # --- Rex events -------------------------------------------------------------

  defp rex_event(state, %{"type" => "event", "payload" => %{"type" => "session_event", "payload" => p}}) do
    ev = p["event"] || %{}
    inner = ev["payload"] || %{}

    cond do
      is_nil(state.block) or inner["block_id"] != state.block -> state
      ev["type"] == "block_closed" -> gone(state, 0)
      ev["type"] != "block_event" -> state
      inner["name"] == "child_exited" -> gone(state, get_in(inner, ["payload", "exit_code"]) || 0)
      inner["name"] == "program_status_changed" -> program(state, get_in(inner, ["payload", "record"]) || %{})
      # Claude Code titles its terminal as it starts: it reads keys now
      inner["name"] == "title_changed" and not state.up -> up(state)
      true -> state
    end
  end

  defp rex_event(state, _), do: state

  # Claude Code's own record of what it is doing
  defp program(state, record) do
    was = state.program
    now = record["state"]
    state = %{state | program: now}

    cond do
      # the first record: Claude Code is up and reads keys
      not state.up ->
        up(state)

      now == was ->
        state

      # a turn nobody here typed: it was typed in the terminal
      now == "working" and is_nil(state.turn) ->
        state |> Map.put(:turn, :theirs) |> Map.put(:worked, true)

      now == "working" ->
        Map.put(state, :worked, true)

      now == "blocked" ->
        screen(state, :blocked)
        state

      # the program worked on the turn and stopped: it is over
      now in ["done", "idle"] and not is_nil(state.turn) and Map.get(state, :worked, false) ->
        screen(state, :done)
        state

      # it stopped without working on our prompt: the keys came before it
      # read them (a program still starting, a notice that took them). Once,
      # type the prompt again
      now in ["done", "idle"] and state.turn == :ours and is_binary(Map.get(state, :typed)) ->
        text = state.typed
        state |> Map.put(:typed, nil) |> type_prompt_again(text)

      true ->
        state
    end
  end

  # Rex has heard from the program. The prompts that wait go in once its
  # input box is on the screen: a program still starting (or updating
  # itself) drops what is typed before then
  defp up(state) do
    state = %{state | up: true}
    watch(state)
    screen(state, :mark)
    screen(state, :ready)
    state
  end

  defp flush(%{waiting: []} = state), do: state

  defp flush(state) do
    waiting = state.waiting
    Enum.reduce(waiting, %{state | waiting: []}, &type_prompt(&2, &1))
  end

  # the input box is drawn: a line opening with the prompt mark at the foot
  # of the screen, under which only the box's rule and status lines come
  @doc false
  def ready?(text, p) do
    lines = text |> String.trim_trailing() |> String.split("\n")

    case Enum.find_index(Enum.reverse(lines), &String.starts_with?(&1, p.prompt)) do
      nil -> false
      from_end -> from_end <= 6
    end
  end

  defp gone(state, code) do
    forget_block(state.sid)

    state =
      if state.turn,
        do: state |> emit(type: :error, text: "claude exited in its Rex block") |> emit(type: :"turn-failed"),
        else: state

    emit(state, type: :dead, exit: code)
    %{state | block: nil, turn: nil}
  end

  # --- the screen -------------------------------------------------------------

  # the block's whole text, scrollback and screen, as Rex formats it; the
  # answer comes back as {:screen, WHY, result}
  defp screen(%{block: nil}, _why), do: :ok

  defp screen(state, why) do
    me = self()
    where = %{session_id: state.rex_session, block_id: state.block}
    server = state.server

    Task.start(fn ->
      result =
        with {:ok, v} <-
               RexConn.call(
                 server,
                 "com.superlogical.terminal.format",
                 Map.put(where, :args, %{format: "text", trim: true, unwrap: true, max_bytes: @chunk})
               ) do
          rest(server, where, v["id"], v["content"] || "", v["total"] || 0)
        end

      send(me, {:screen, why, result})
    end)
  end

  defp rest(_server, _where, _id, got, total) when byte_size(got) >= total, do: {:ok, got}
  defp rest(_server, _where, nil, got, _total), do: {:ok, got}

  defp rest(server, where, id, got, total) do
    args = %{id: id, offset: byte_size(got), max_bytes: @chunk}

    case RexConn.call(server, "com.superlogical.terminal.blob_read", Map.put(where, :args, args)) do
      {:ok, %{"content" => more}} when is_binary(more) and more != "" -> rest(server, where, id, got <> more, total)
      {:ok, %{"data" => more}} when is_binary(more) and more != "" -> rest(server, where, id, got <> more, total)
      _ -> {:ok, got}
    end
  end

  defp screen_read(state, :mark, text), do: %{state | mark: byte_size(body(text, prof(state).prompt))}

  defp screen_read(state, :ready, text) do
    if ready?(text, prof(state)), do: flush(state), else: state
  end

  defp screen_read(state, {:type, prompt}, text) do
    state = %{state | mark: byte_size(body(text, prof(state).prompt))}
    paste(state, prompt)
    state
  end

  defp screen_read(state, :done, text) do
    {b, {asked, said}} = turn_text(state, text)
    state =
      if said != "",
        do: state |> show_asked(asked) |> gain_final(String.trim_trailing(said)),
        else: state

    end_turn(%{state | mark: byte_size(b)}, "end_turn")
  end

  defp screen_read(state, :blocked, text) do
    n = state.perm + 1
    # the dialog is at the foot of the screen
    ask = text |> String.trim_trailing() |> String.split("\n") |> Enum.take(-14) |> Enum.join("\n")

    %{state | perm: n}
    |> emit(
      type: :permission,
      "rpc-id": n,
      title: ask,
      kind: "",
      raw: ask,
      options: [["1", "Yes", "allow_once"], ["2", "Yes, and don't ask again", "allow_always"], ["no", "No", "reject_once"]]
    )
  end

  # the turn so far, as the screen shows it: what was asked, what is said
  defp turn_text(state, text) do
    p = prof(state)
    b = body(text, p.prompt)
    new = if byte_size(b) > state.mark, do: binary_part(b, state.mark, byte_size(b) - state.mark), else: ""
    {b, split_prompt(new, p, Map.get(state, :prompt_text))}
  end

  # a prompt typed in the terminal shows once, before its reply
  defp show_asked(%{turn: :theirs, asked: false} = state, asked) when asked != "",
    do: state |> Map.put(:asked, true) |> emit(type: :"user-msg", text: asked)

  defp show_asked(state, _asked), do: state

  # the reply grows at its end: what it gained since the last screen goes
  # to the chat. A line still being written waits for its newline; a screen
  # that redrew what was sent (a folded tool output) sends nothing until it
  # grows past it again
  defp stream(state, text) do
    {_b, {asked, said}} = turn_text(state, text)

    # until the reply has begun, all of it is the prompt
    if said != "", do: stream_said(show_asked(state, asked), said), else: state
  end

  # only the reply's finished parts: every ⏺ item but the last, which may
  # still change (a tool waiting for its output, text still coming)
  defp stream_said(state, said) do
    mark = case prof(state).reply do
      nil -> "\n\n"
      g -> "\n" <> g
    end

    case :binary.matches(said, mark) do
      [] -> state
      ms -> gain(state, binary_part(said, 0, elem(List.last(ms), 0) + 1))
    end
  end

  defp gain(state, now) do
    sent = Map.get(state, :sent, "")

    if byte_size(now) > byte_size(sent) and String.starts_with?(now, sent) do
      more = binary_part(now, byte_size(sent), byte_size(now) - byte_size(sent))
      state |> Map.put(:sent, now) |> emit_more(more)
    else
      state
    end
  end

  # the turn's last word: when the screen redrew part of what was sent (a
  # status line that gained its numbers), the reply goes on from the first
  # line that differs, so nothing of it is lost
  defp gain_final(state, now) do
    sent = Map.get(state, :sent, "")

    cond do
      String.starts_with?(now, sent) ->
        gain(state, now)

      true ->
        at = common_lines(sent, now)
        rest = binary_part(now, at, byte_size(now) - at)
        if String.trim(rest) == "", do: state, else: state |> Map.put(:sent, now) |> emit_more("\n" <> rest)
    end
  end

  # the bytes of the lines A and B open with alike
  defp common_lines(a, b) do
    String.split(a, "\n")
    |> Enum.zip(String.split(b, "\n"))
    |> Enum.take_while(fn {x, y} -> x == y end)
    |> Enum.reduce(0, fn {x, _}, n -> n + byte_size(x) + 1 end)
    |> min(byte_size(b))
  end

  defp emit_more(state, more) do
    if Map.get(state, :fenced),
      do: emit(state, type: :chunk, text: more),
      else: state |> Map.put(:fenced, true) |> emit(type: :chunk, text: "```text\n" <> String.trim_leading(more, "\n"))
  end

  defp end_turn(%{turn: nil} = state, _), do: state
  defp end_turn(state, reason) do
    state = if Map.get(state, :fenced), do: emit(state, type: :chunk, text: "\n```\n"), else: state
    state |> Map.merge(%{turn: nil, sent: "", asked: false, fenced: false, worked: false, typed: nil, prompt_text: nil}) |> emit(type: :"turn-end", "stop-reason": reason)
  end

  # the text above Claude Code's input box: the box is a rule, the ❯ line,
  # a rule, and the status lines under it
  @doc false
  def body(text, glyph \\ "❯") do
    lines = String.split(text, "\n")
    rule? = &String.starts_with?(String.trim_leading(&1), "────")

    case Enum.find_index(Enum.reverse(lines), &String.starts_with?(&1, glyph)) do
      nil ->
        text

      from_end ->
        at = length(lines) - 1 - from_end
        top = if at > 0 and rule?.(Enum.at(lines, at - 1)), do: at - 1, else: at
        lines |> Enum.take(top) |> Enum.join("\n")
    end
  end

  # a turn's text is the prompt as the screen echoes it, then the reply,
  # whose every part Claude Code opens with ⏺; a spinner may still trail it
  @doc false
  # The reply is "" until it has begun on the screen.
  def split_prompt(text, p \\ %{prompt: "❯", reply: "⏺"}, typed \\ nil) do
    lines = text |> String.split("\n") |> drop_spinner()

    {asked, said} =
      case p.reply do
        # no mark, and the prompt is known: the echo is the lines that hold
        # its words, however the program wrapped them
        nil when is_binary(typed) ->
          lines = Enum.drop_while(lines, &(String.trim(&1) == ""))
          n = echo_lines(lines, length(String.split(typed)), p.prompt)
          {Enum.take(lines, n), lines |> Enum.drop(n) |> Enum.drop_while(&(String.trim(&1) == ""))}

        # no mark: the echoed prompt is the first paragraph, the reply the rest
        nil ->
          lines = Enum.drop_while(lines, &(String.trim(&1) == ""))
          echo = Enum.take_while(lines, &(String.trim(&1) != ""))
          {echo, lines |> Enum.drop(length(echo)) |> Enum.drop_while(&(String.trim(&1) == ""))}

        g ->
          Enum.split_while(lines, &(not String.starts_with?(&1, g)))
      end

    asked =
      asked
      |> Enum.map(&(&1 |> String.replace_prefix(p.prompt, "") |> String.trim()))
      |> Enum.join("\n")
      |> String.trim()

    {asked, Enum.join(said, "\n")}
  end

  # the spinner and what hangs under it (a tip, a hint) are the live foot of
  # a turn, never its text
  # how many screen lines the echo of a prompt of WORDS words takes; all of
  # them when the echo is not complete yet
  defp echo_lines(lines, words, glyph) do
    Enum.reduce_while(Enum.with_index(lines, 1), 0, fn {line, i}, seen ->
      seen = seen + length(String.split(String.replace_prefix(line, glyph, "")))
      if seen >= words, do: {:halt, {:at, i}}, else: {:cont, seen}
    end)
    |> case do
      {:at, i} -> i
      _ -> length(lines)
    end
  end

  defp drop_spinner(lines) do
    lines =
      case Enum.find_index(Enum.reverse(lines), &spinner?/1) do
        nil -> lines
        from_end -> Enum.take(lines, length(lines) - 1 - from_end)
      end

    lines
    |> Enum.reverse()
    |> Enum.drop_while(&(String.trim(&1) == ""))
    |> Enum.reverse()
  end

  # ✢ Working… (running Stop hook · 1s)
  # live (Working… 2s) or the turn's closing line (Worked for 5s · done)
  defp spinner?(line), do: Regex.match?(~r/^[✢✳✶✻✽·*] \S.*(…| for \d)/u, line)

  # --- where things are ---------------------------------------------------------

  defp dir, do: Path.join(System.tmp_dir!(), "compos-rex-claude")
  defp block_note(sid), do: Path.join(dir(), sid <> ".block")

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
    send(state.owner, {:backend_event, Backend.plist(kvs)})
    state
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
