defmodule Compos.Ui.ClientProtocol do
  @moduledoc """
  JSON protocol for non-LiveView clients (mobile, native).

  Attaches a frame, subscribes to core events, and translates `render_state`
  and `phone.scm` answers into plain JSON maps. Scheme owns all policy; this
  module only marshals state out and dispatches client events in.
  """

  alias Compos.Core.{Buffer, Editor, Events, Input, Principal, Session}
  alias Compos.Ui.{EditorLive, FaceCSS, LiveShared}

  @window_events LiveShared.window_events()

  @type client_state :: %{
          frame: String.t() | nil,
          state: map() | nil,
          leaf: map() | nil,
          line_cache: map(),
          subscribed: MapSet.t(),
          view_key: term(),
          header_meta: map(),
          last_faces: map() | nil
        }

  @doc "Initial disconnected client state."
  def new do
    %{
      frame: nil,
      state: nil,
      leaf: nil,
      line_cache: %{},
      subscribed: MapSet.new(),
      view_key: nil,
      header_meta: %{group: "", chat: false, starred: false, llm: "", detail: ""},
      last_faces: nil
    }
  end

  @doc "Handle one decoded JSON client message. Returns `{outgoing_messages, next_state}`."
  def handle(%{"type" => "ping"} = msg, st) do
    {[reply(msg, %{type: "pong"})], st}
  end

  def handle(%{"type" => "hello"} = msg, st) do
    Principal.put(:user)
    requested = if is_binary(msg["frame"]) and msg["frame"] != "", do: msg["frame"], else: nil
    {:ok, fid} = Editor.attach_frame(requested)
    Events.subscribe_frame(fid)

    if is_integer(msg["rows"]) and msg["rows"] > 0 do
      Editor.set_total_rows(msg["rows"], fid)
    end

    Input.run(fid, fn -> Session.call_named("frame-attached!", []) end)
    Input.run(fid, fn -> Session.call_named("phone-attach!", []) end)

    if is_binary(msg["buffer"]) and msg["buffer"] != "" do
      Input.run(fid, fn -> Session.call_named("phone-show!", [msg["buffer"]]) end)
    end

    st = %{st | frame: fid, last_faces: nil, view_key: nil}
    refresh(st, true)
  end

  def handle(_msg, %{frame: nil} = st) do
    {[%{type: "error", message: "send hello first"}], st}
  end

  def handle(%{"type" => "compose", "text" => text} = msg, st) when is_binary(text) do
    call(st, "phone-send!", [shown(st) || false, text])
    {msgs, st} = st |> drain() |> refresh()
    {[reply(msg, %{type: "ack", ok: true}) | msgs], st}
  end

  def handle(%{"type" => "steer"} = msg, st) do
    call(st, "phone-steer!", [shown(st) || false])
    {msgs, st} = st |> drain() |> refresh()
    {[reply(msg, %{type: "ack", ok: true}) | msgs], st}
  end

  def handle(%{"type" => "star"}, st) do
    if st.header_meta.chat do
      call(st, "phone-star!", [shown(st) || false, !st.header_meta.starred])
      st |> Map.put(:view_key, nil) |> drain() |> refresh()
    else
      {[], st}
    end
  end

  def handle(%{"type" => "detail_close"}, st) do
    call(st, "phone-close-detail!", [shown(st) || false])
    st |> drain() |> refresh()
  end

  def handle(%{"type" => "back"} = msg, st) do
    target = if is_binary(msg["buf"]), do: msg["buf"], else: ""

    cond do
      is_map(st.state && st.state.minibuffer) or transient_open?(st.state) ->
        Input.dispatch(st.frame, "C-g")

      msg["forward"] == true and target != "" ->
        call(st, "phone-show!", [target])

      true ->
        call(st, "phone-back!", [shown(st) || false, target])
    end

    {msgs, st} = st |> drain() |> refresh()
    {[reply(msg, %{type: "ack", ok: true}) | msgs], st}
  end

  def handle(%{"type" => "chat_close", "id" => id} = msg, st) when is_binary(id) do
    call(st, "phone-close-chat!", [id])
    {msgs, st} = st |> drain() |> refresh()

    sheet_msg =
      if is_binary(msg["sheet"]) do
        [sheet_payload(st, msg["sheet"], msg["filter"] || "")]
      else
        []
      end

    {msgs ++ sheet_msg, st}
  end

  def handle(%{"type" => "nav", "to" => "new"}, st) do
    call(st, "phone-new-chat!", [])
    st |> drain() |> refresh()
  end

  def handle(%{"type" => "nav", "to" => "new-group"}, st) do
    call(st, "phone-new-group!", [])
    st |> drain() |> refresh()
  end

  def handle(%{"type" => "nav", "to" => "llm-configure"}, st) do
    call(st, "run-command", ["llm-configure"])
    st |> drain() |> refresh()
  end

  def handle(%{"type" => "nav", "to" => "mx"}, st) do
    call(st, "run-command", ["execute-extended-command"])
    st |> drain() |> refresh()
  end

  def handle(%{"type" => "sheet_open", "sheet" => sheet} = msg, st)
      when sheet in ["chats", "apps", "buffers", "groups"] do
    filter = if is_binary(msg["filter"]), do: msg["filter"], else: ""
    {[reply(msg, sheet_payload(st, sheet, filter))], st}
  end

  def handle(%{"type" => "sheet_pick", "sheet" => sheet, "id" => id}, st)
      when is_binary(id) do
    case sheet do
      "groups" -> call(st, "phone-group!", [id])
      "apps" -> call(st, "phone-app!", [id])
      s when s in ["chats", "buffers"] -> call(st, "phone-show!", [id])
      _ -> :ok
    end

    st |> drain() |> refresh()
  end

  def handle(%{"type" => "command", "name" => name} = msg, st) when is_binary(name) do
    call(st, "run-command", [name])
    {msgs, st} = st |> drain() |> refresh()
    {[reply(msg, %{type: "ack", ok: true}) | msgs], st}
  end

  def handle(%{"type" => "key", "k" => spec}, st) when is_binary(spec) do
    Input.dispatch(st.frame, spec)
    st |> drain() |> refresh()
  end

  def handle(%{"type" => "keys", "ks" => specs}, st) when is_list(specs) do
    Enum.each(specs, fn k -> if is_binary(k), do: Input.dispatch(st.frame, k) end)
    st |> drain() |> refresh()
  end

  def handle(%{"type" => "cand", "i" => i}, st) do
    with mb when is_map(mb) <- st.state && st.state.minibuffer,
         {idx, ""} <- Integer.parse(to_string(i)) do
      sel = Enum.find_index(mb.candidates, &Map.get(&1, :selected)) || 0
      key = if idx > sel, do: "C-n", else: "C-p"
      for _ <- 1..abs(idx - sel)//1, do: Input.dispatch(st.frame, key)
      Input.dispatch(st.frame, "RET")
    end

    st |> drain() |> refresh()
  end

  def handle(%{"type" => "mb_tab", "i" => i}, st) do
    with %{tabs: [_ | _] = tabs} <- st.state && st.state.minibuffer,
         {idx, ""} <- Integer.parse(to_string(i)),
         true <- idx in 0..(length(tabs) - 1) do
      cur = Enum.find_index(tabs, & &1.current) || 0
      key = if idx > cur, do: "<right>", else: "<left>"
      for _ <- 1..abs(idx - cur)//1, do: Input.dispatch(st.frame, key)
    end

    st |> drain() |> refresh()
  end

  def handle(%{"type" => "transient_pick", "i" => i}, st) do
    case LiveShared.transient_pick(st.frame, i) do
      :refresh -> st |> drain() |> refresh()
      :quiet -> {[], st}
    end
  end

  def handle(%{"type" => "viewport", "rows" => rows}, st) when is_integer(rows) and rows > 0 do
    Editor.set_total_rows(rows, st.frame)
    st |> drain() |> refresh()
  end

  def handle(%{"type" => "buffer_set_text", "text" => text} = msg, st) when is_binary(text) do
    buf = if is_binary(msg["buf"]) and msg["buf"] != "", do: msg["buf"], else: shown(st)

    if is_binary(buf) and Buffer.exists?(buf) do
      call(st, "buffer-set-text!", [buf, text, false])

      if is_binary(msg["save_cmd"]) and msg["save_cmd"] != "" do
        call(st, "run-command", [msg["save_cmd"]])
      end
    end

    {msgs, st} = st |> drain() |> refresh()
    {[reply(msg, %{type: "ack", ok: true}) | msgs], st}
  end

  def handle(%{"type" => event} = msg, st) when event in @window_events do
    params = Map.put_new(msg, "win", st.leaf && st.leaf.id)

    case LiveShared.window_event(event, params, st.frame) do
      :refresh -> st |> drain() |> refresh()
      :quiet -> {[], st}
    end
  end

  def handle(%{"type" => other}, st) do
    {[%{type: "error", message: "unknown message type: #{other}"}], st}
  end

  def handle(_other, st) do
    {[%{type: "error", message: "invalid message"}], st}
  end

  @doc "Refresh after a core PubSub event."
  def on_change(%{frame: nil} = st), do: {[], st}
  def on_change(st), do: st |> drain() |> refresh()

  @doc "Unsubscribe cleanly when the client disconnects."
  def cleanup(st) do
    if st.frame, do: Events.unsubscribe_frame(st.frame)
    LiveShared.resubscribe(st.subscribed, MapSet.new())
    :ok
  end

  @doc "Build the JSON-safe state payload and next state."
  def refresh(st, include_faces \\ false) do
    fid = st.frame
    {state, effects} = LiveShared.frame_state(fid)
    caret_owner = if state.minibuffer, do: nil, else: state.active
    raw_leaf = LiveShared.find_leaf(state.tree, state.active) || LiveShared.first_leaf(state.tree)

    {leaf, cache} =
      if raw_leaf,
        do: EditorLive.decorate_tree(raw_leaf, st.line_cache, state.faces, caret_owner),
        else: {nil, %{}}

    leaf_id = leaf && leaf.id

    cache =
      Map.filter(cache, fn
        {{_kind, id}, _} -> id == leaf_id
        {id, _} -> id == leaf_id
      end)

    visible = if leaf, do: MapSet.new([leaf.buffer]), else: MapSet.new()
    subscribed = LiveShared.resubscribe(st.subscribed, visible)

    st =
      %{st | state: state, leaf: leaf, line_cache: cache, subscribed: subscribed}
      |> refresh_header(state, leaf)

    faces_changed? = include_faces or st.last_faces != state.faces
    st = %{st | last_faces: state.faces}

    payload = build_state_payload(st, state, leaf, faces_changed?)

    nav =
      case fid && effects.navigation do
        url when is_binary(url) -> [%{type: "navigate", url: url}]
        _ -> []
      end

    {[payload | nav], st}
  end

  defp build_state_payload(st, state, leaf, include_faces?) do
    rm = (leaf && Map.get(leaf, :render_mode)) || "text"
    read_only = if leaf, do: Map.get(leaf, :read_only, false) == true, else: true

    base = %{
      type: "state",
      frame: st.frame,
      name: to_string(Application.get_env(:compos_core, :name, "compos")),
      boot_id: to_string(:persistent_term.get(:compos_boot_id, "dev")),
      win: leaf && leaf.id,
      render_mode: rm,
      root_class: root_class(leaf),
      header: %{
        group: st.header_meta.group,
        chat: st.header_meta.chat,
        starred: st.header_meta.starred,
        llm: st.header_meta.llm,
        detail: st.header_meta.detail,
        title: leaf_name(leaf),
        buffer: leaf && leaf.buffer,
        mode: leaf && str(Map.get(leaf, :mode_name)),
        read_only: read_only,
        verbosity:
          if(st.header_meta.chat && leaf && Buffer.exists?(leaf.buffer),
            do: falsy(Buffer.get_local(leaf.buffer, "agent-verbosity")) || "info",
            else: nil
          )
      },
      header_line: leaf && falsy(Map.get(leaf, :header_line)),
      header_blocks:
        encode_plist_blocks(
          leaf && Buffer.exists?(leaf.buffer) && Buffer.get_local(leaf.buffer, "header-line-blocks")
        ),
      footer_line: leaf && falsy(Map.get(leaf, :footer_line)),
      footer_blocks: encode_plist_blocks(leaf && Map.get(leaf, :footer_line_blocks)),
      echo: echo(state),
      minibuffer: encode_minibuffer(state.minibuffer),
      transient: encode_transient(state.transient)
    }

    base =
      case rm do
        "blocks" ->
          blk_line = Map.get(leaf, :blk_line, 0)
          Map.put(base, :blocks, Enum.map(Map.get(leaf, :blk, []), &encode_block(&1, blk_line)))

        mode when mode in ["html", "markdown"] ->
          Map.put(base, :preview, Map.get(leaf, :preview, ""))

        "file" ->
          Map.put(base, :file_url, Map.get(leaf, :file_url, ""))

        _ ->
          lines =
            Enum.map(Map.get(leaf || %{}, :lines, []), fn ln ->
              %{
                num: ln.num,
                segs: Enum.map(ln.segs, fn {txt, cls} -> [txt, cls] end)
              }
            end)

          editable_text =
            if leaf && not read_only && Buffer.exists?(leaf.buffer) do
              Buffer.text(leaf.buffer)
            else
              nil
            end

          base
          |> Map.put(:lines, lines)
          |> maybe_put(:text, editable_text)
      end

    if include_faces? do
      Map.put(base, :faces, encode_faces(state.faces))
    else
      base
    end
  end

  @doc "Encode a normalized EditorLive block map into a lean JSON-safe map."
  def encode_block(b, current_line \\ -1) when is_map(b) do
    if Map.get(b, :empty) == true do
      nil
    else
      segs =
        case Map.get(b, :segs) do
          list when is_list(list) and list != [] ->
            Enum.map(list, fn
              {c, t} -> [str(c), str(t)]
              [c, t | _] -> [str(c), str(t)]
              other -> ["", str(other)]
            end)

          _ ->
            nil
        end

      children =
        case Map.get(b, :children) do
          list when is_list(list) and list != [] ->
            list
            |> Enum.map(&encode_block(&1, current_line))
            |> Enum.reject(&is_nil/1)

          _ ->
            nil
        end

      attrs = encode_attrs(Map.get(b, :attrs))

      %{tag: str(Map.get(b, :tag) || "div")}
      |> maybe_put(:class, non_empty(Map.get(b, :class)))
      |> maybe_put(:text, Map.get(b, :text))
      |> maybe_put(:segs, segs)
      |> maybe_put(:click, Map.get(b, :click))
      |> maybe_put(:anchor, Map.get(b, :anchor))
      |> maybe_put(:current, block_current?(b, current_line))
      |> maybe_put(:open, if(Map.get(b, :open) == true, do: true, else: nil))
      |> maybe_put(:input, if(Map.get(b, :input) == true, do: true, else: nil))
      |> maybe_put(:hint, Map.get(b, :hint))
      |> maybe_put(:html, Map.get(b, :html))
      |> maybe_put(:file, Map.get(b, :file))
      |> maybe_put(:attrs, if(attrs == %{}, do: nil, else: attrs))
      |> maybe_put(:children, if(children in [nil, []], do: nil, else: children))
    end
  end

  defp encode_plist_blocks(list) when is_list(list) do
    list
    |> Enum.map(fn pl -> pl |> EditorLive.block_view() |> encode_block(-1) end)
    |> Enum.reject(&is_nil/1)
  end

  defp encode_plist_blocks(_), do: []

  defp encode_attrs(attrs) when is_map(attrs) do
    Map.new(attrs, fn {k, v} -> {str(k), str(v)} end)
  end

  defp encode_attrs(attrs) when is_list(attrs) do
    Enum.reduce(attrs, %{}, fn
      {k, v}, acc -> Map.put(acc, str(k), str(v))
      [k, v | _], acc -> Map.put(acc, str(k), str(v))
      _, acc -> acc
    end)
  end

  defp encode_attrs(_), do: %{}

  defp block_current?(%{lines: [a, b | _], mark: m}, line)
       when is_binary(m) and is_integer(a) and is_integer(b) and is_integer(line) and line > 0 do
    if line >= a and line <= b, do: true, else: nil
  end

  defp block_current?(_, _), do: nil

  defp encode_minibuffer(mb) when is_map(mb) do
    %{
      prompt: str(Map.get(mb, :prompt)),
      input: str(Map.get(mb, :input)),
      tabs:
        Enum.map(Map.get(mb, :tabs, []), fn t ->
          %{label: str(Map.get(t, :label)), current: Map.get(t, :current) == true}
        end),
      candidates:
        Enum.map(Map.get(mb, :candidates, []), fn c ->
          %{
            label: str(Map.get(c, :label)),
            hint: str(Map.get(c, :hint)),
            kind: str(Map.get(c, :kind)),
            selected: Map.get(c, :selected) == true
          }
        end)
    }
  end

  defp encode_minibuffer(_), do: nil

  defp encode_transient(%{groups: groups} = t) when is_list(groups) and groups != [] do
    %{
      title: str(Map.get(t, :title)),
      groups:
        Enum.map(groups, fn g ->
          %{
            title: str(Map.get(g, :title)),
            items:
              Enum.map(Map.get(g, :items, []), fn item ->
                behavior = str(Map.get(item, :behavior))

                %{
                  index: item[:index],
                  key: str(Map.get(item, :key)),
                  description: str(Map.get(item, :description)),
                  value: str(Map.get(item, :value)),
                  selected: Map.get(item, :selected) == true,
                  active: "active" in String.split(behavior)
                }
              end)
          }
        end)
    }
  end

  defp encode_transient(_), do: nil

  @doc "Resolve theme faces into a flat JSON-safe map."
  def encode_faces(faces) when is_map(faces) do
    str_faces =
      Map.new(faces, fn {name, attrs} ->
        a =
          Map.new(attrs, fn
            {k, v} when is_list(v) -> {to_string(k), Enum.map(v, &to_string/1)}
            {k, v} -> {to_string(k), to_string(v)}
          end)

        {to_string(name), a}
      end)

    Map.new(str_faces, fn {name, _} ->
      resolved =
        FaceCSS.sources(str_faces, name)
        |> Enum.reduce(%{}, fn
          {k, {_, v}}, acc when k in ["fg", "bg", "weight", "style", "decoration", "box"] ->
            Map.put(acc, k, v)

          _, acc ->
            acc
        end)

      {name, resolved}
    end)
  end

  def encode_faces(_), do: %{}

  defp sheet_payload(st, sheet, filter) do
    sections =
      case sheet do
        "chats" -> sections(call(st, "phone-chats", [filter, shown(st) || false]))
        "groups" -> [%{title: "", rows: rows(call(st, "phone-groups", [filter]))}]
        "apps" -> sections(call(st, "phone-apps", [filter]))
        "buffers" -> sections(call(st, "phone-buffers", [filter, shown(st) || false]))
        _ -> []
      end

    %{type: "sheet", sheet: sheet, filter: filter, sections: sections}
  end

  defp refresh_header(st, state, leaf) do
    key = {leaf && leaf.buffer, state.frame_group, leaf && Map.get(leaf, :dashboard_line)}

    if key == st.view_key do
      st
    else
      meta =
        case call(st, "phone-view", [(leaf && leaf.buffer) || false]) do
          {:ok, [group, chat, starred | rest]} ->
            %{
              group: str(group),
              chat: chat == true,
              starred: starred == true,
              llm: str(Enum.at(rest, 0)),
              detail: str(Enum.at(rest, 1))
            }

          _ ->
            %{group: "", chat: false, starred: false, llm: "", detail: ""}
        end

      %{st | header_meta: meta, view_key: key}
    end
  rescue
    _ -> %{st | header_meta: %{group: "", chat: false, starred: false, llm: "", detail: ""}}
  end

  defp sections(answer) do
    for [title, rs] <- ok_list(answer), do: %{title: str(title), rows: rows({:ok, rs})}
  end

  defp rows(answer) do
    for [id, label, sub, cur | more] <- ok_list(answer) do
      {state, activity} =
        case more do
          [s, a | _] -> {str(s), str(a)}
          _ -> {"", ""}
        end

      {sub, state} =
        if activity != "" and state != "" and String.ends_with?(str(sub), state),
          do: {String.replace_suffix(str(sub), state, ""), state},
          else: {str(sub), ""}

      %{
        id: str(id),
        label: str(label),
        sub: sub,
        current: cur == true,
        state: state,
        activity: activity
      }
    end
  end

  defp call(st, name, args) do
    Input.run(st.frame, fn -> Session.call_named(name, args) end)
  end

  defp shown(st), do: st.leaf && st.leaf.buffer
  defp drain(st), do: LiveShared.drain(st)

  defp transient_open?(%{transient: %{groups: g}}) when is_list(g) and g != [], do: true
  defp transient_open?(_), do: false

  defp reply(%{"id" => id}, payload) when not is_nil(id), do: Map.put(payload, :id, id)
  defp reply(_, payload), do: payload

  defp ok_list({:ok, x}) when is_list(x), do: x
  defp ok_list(_), do: []

  defp leaf_name(nil), do: ""
  defp leaf_name(%{modeline_name: n}) when is_binary(n) and n != "", do: n
  defp leaf_name(leaf), do: leaf.buffer

  defp echo(%{echo: e}) when is_binary(e), do: e
  defp echo(_), do: ""

  defp root_class(%{blk_root: %{class: c}}) when is_binary(c), do: c
  defp root_class(_), do: ""

  defp falsy(v) when v in [nil, false, ""], do: nil
  defp falsy(v), do: str(v)

  defp non_empty(s) when is_binary(s) and s != "", do: s
  defp non_empty(_), do: nil

  defp maybe_put(map, _k, nil), do: map
  defp maybe_put(map, k, v), do: Map.put(map, k, v)

  defp str(x) when is_binary(x), do: x
  defp str({:sym, s}), do: to_string(s)
  defp str(x) when x in [false, nil], do: ""
  defp str(x), do: to_string(x)
end
