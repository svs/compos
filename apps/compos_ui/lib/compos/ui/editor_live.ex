defmodule Compos.Ui.EditorLive do
  @moduledoc """
  The window: renders the tiling window tree per line (numbers, hl-line,
  cursor/region spans), modelines, which-key, the vertico-style minibuffer and
  echo area; forwards every keystroke to `Compos.Core.KeyDispatch`.

  Pure view — no editor logic here. Re-renders on editor-state events and on
  change events of any visible buffer (so RPC/agent edits appear live).
  """

  use Phoenix.LiveView
  import Compos.Ui.ComposML, only: [sigil_M: 2]

  alias Compos.Core.{Events, Input}
  alias Compos.Scheme.Text
  alias Compos.Ui.{AppServer, LiveShared, LocalFile, LocalImage}

  @window_events LiveShared.window_events()

  # the frame tab rail before Scheme has answered, and when it cannot
  @no_tabs %{tabs: [], more: 0}

  @impl true
  def mount(params, _session, socket) do
    identity = instance_identity()

    # each browser TAB is a frame (S5): the client sends its remembered
    # frame id (sessionStorage, per tab) in the connect params; unknown
    # ids are honored so the frame survives a wiped desktop.etf, absent
    # ids get a fresh frame. The id rides the payload as data-frame —
    # there is no separate frame event (S13).
    if connected?(socket) do
      # a connected frame is the human at the keyboard: everything this
      # process asks the editor for acts for the user
      Compos.Core.Principal.put(:user)
      requested = get_connect_params(socket)["frame"]
      {:ok, fid} = Compos.Core.Editor.attach_frame(requested)
      Events.subscribe_frame(fid)

      # the frame is new to Elixir even when Scheme has known it all along
      # (a reattach after a restart): let Scheme push back whatever this
      # frame displays — the group it stands in, for one.
      Input.run(fid, fn -> Compos.Core.Session.call_named("frame-attached!", []) end)

      # the desktop shell draws a live web page as a native web view, which
      # no site can refuse: browse need not ask the site whether it frames
      if get_connect_params(socket)["native_web"] do
        Input.run(fid, fn ->
          Compos.Core.Session.eval("(when (boundp 'web-native-frame!) (web-native-frame! (selected-frame)))")
        end)
      end

      # ?layout=single: this frame keeps one window whatever its group's
      # layout holds, as the extension's side panel does. Before the link,
      # so the buffer opens into that one window.
      if params["layout"] == "single" do
        Input.run(fid, fn ->
          Compos.Core.Session.eval("(panes-frame-layout-set! 'single)")
        end)
      end

      # a buffer link (/b/NAME?line=N) shows that buffer in this frame.
      # What "show" means — an open buffer, a file to visit, a line to go
      # to — is Scheme's open-buffer-link!, not this view's.
      if buffer = params["buffer"] do
        Input.run(fid, fn ->
          Compos.Core.Session.call_named("open-buffer-link!", [buffer, line_param(params)])
        end)
      end

      if params["daemon-switch"] == "1" do
        Input.run(fid, fn ->
          Compos.Core.Session.eval("(when (boundp 'daemon-arrived!) (daemon-arrived!))")
        end)
      end

      socket =
        assign(socket,
          frame: fid,
          client_origin: client_origin(socket),
          subscribed: MapSet.new(),
          line_cache: %{},
          tabs: @no_tabs,
          tabs_key: nil,
          app_menu: nil,
          native_shell: get_connect_params(socket)["native_web"] == true,
          wk_timer: nil,
          wk_shown: false,
          wk_pending: [],
          wk_token: 0,
          boot_id: :persistent_term.get(:compos_boot_id, "dev"),
          page_title: identity.name,
          instance_name: identity.name,
          instance_accent: identity.accent
        )

      {:ok, refresh(socket)}
    else
      # no frame, no editor state: the static mount is a splash (S14)
      {:ok,
       assign(socket,
         frame: nil,
         client_origin: nil,
         state: nil,
         subscribed: MapSet.new(),
         line_cache: %{},
         tabs: @no_tabs,
         tabs_key: nil,
         app_menu: nil,
         boot_id: :persistent_term.get(:compos_boot_id, "dev"),
         instance_name: identity.name,
         instance_accent: identity.accent
       )}
    end
  end

  # drain before refresh: the dispatch above already broadcast its change
  # notifications to this process (Events sends before the GenServer replies),
  # so without the drain every keystroke rendered twice — once here, once in
  # handle_info
  @impl true
  def handle_event("key", %{"k" => spec} = p, socket) do
    if spec in ["Escape", "C-g"] and is_list(Map.get(socket.assigns, :app_menu)) do
      {:noreply, socket |> assign(app_menu: nil) |> ack(p)}
    else
      socket = if Map.get(socket.assigns, :app_menu), do: assign(socket, app_menu: nil), else: socket

    socket =
      own_input(socket, fn ->
        # text highlighted in the browser travels with the key: a rich
        # chat or a preview has no region for it
        case p["sel"] do
          sel when is_binary(sel) and sel != "" ->
            Compos.Core.Session.call_named("client-selection-set!", [sel], nil, 30_000, :ui, priority: :high)

          _ ->
            :ok
        end

        Compos.Core.KeyDispatch.handle_key(spec)
      end)

      {:noreply, socket |> ack(p) |> drain() |> refresh()}
    end
  end

  # an intent from the browser's text pipeline (beforeinput): what the user
  # meant, as an inputType, a byte range, and text. KeyDispatch decides
  # whether it is a key; Scheme decides what a range means.
  def handle_event("intent", %{"type" => type, "from" => from, "to" => to} = p, socket)
      when is_binary(type) and is_integer(from) and is_integer(to) do
    text = if is_binary(p["text"]), do: p["text"], else: ""
    # The caret's own byte, and the buffer version it was measured against.
    # Both are only about the window the reader is in: a caret measured in
    # some other window names a byte in some other buffer, and the edit
    # lands in the active one. Anything else keeps the old rule.
    own? = safe_int(p["win"]) == Compos.Core.Editor.active_window(socket.assigns.frame)
    at = if own? and is_integer(p["at"]), do: p["at"], else: -1
    v = if own? and is_integer(p["v"]), do: p["v"], else: -1

    socket =
      own_input(socket, fn ->
        Compos.Core.KeyDispatch.handle_intent(type, from, to, text, at, v)
      end)

    {:noreply, socket |> ack(p) |> drain() |> refresh()}
  end

  # Cross the DOM slice boundary against the versioned buffer, then recenter.
  def handle_event("edge_motion", %{"win" => win, "point" => point, "v" => version,
                                    "dir" => dir, "count" => count} = p, socket)
      when is_integer(point) and point >= 0 and dir in [-1, 1] and
             is_integer(count) and count > 0 and count <= 1000 do
    Input.run(socket.assigns.frame, fn ->
      buf = Compos.Core.Editor.current_buffer()
      if safe_int(win) == Compos.Core.Editor.active_window() and
           version == Compos.Core.Buffer.version(buf) do
        Compos.Core.Buffer.goto(buf, point)
        if p["extend"] == true and is_integer(p["mark"]) and p["mark"] >= 0 do
          Compos.Core.Buffer.set_mark(buf, p["mark"])
        end
        Compos.Core.Session.call_named("visual-edge-move!", [dir, p["extend"] == true, count], nil, 30_000, :ui, priority: :high)
      end
    end)
    {:noreply, socket |> drain() |> refresh()}
  end

  # what the browser measured: round trips, patches, paints, long tasks.
  # The rows go to the collector and nothing renders: this is a report,
  # not an edit.
  def handle_event("telemetry", %{"rows" => rows}, socket) when is_list(rows) do
    Compos.Core.Telemetry.browser(rows, socket.assigns[:frame])
    {:noreply, socket}
  end

  # the native selection of an editable surface, as bytes: a click, a drag,
  # a double-click, or the answer to a select request. Point is the focus
  # end; the mark is the anchor when the selection is not collapsed.
  # A selection report is a caret motion in the selected window. A click
  # selects a window through "mouse" before its caret is reported, so a
  # report for any other window is stray: the browser's selection lives
  # in the last editable buffer, and a patch that nudges it - a popup
  # opening, a scroll beside it - reported a move nobody made, and the
  # server followed it there. Dropped.
  def handle_event("sel", %{"win" => win, "point" => point} = p, socket)
      when is_integer(point) and point >= 0 do
    with id when is_integer(id) <- safe_int(win),
         true <- id == Compos.Core.Editor.active_window(socket.assigns.frame) do
      own = Map.get(socket.assigns, :own_input, %{})

      Input.run(socket.assigns.frame, fn ->
        buf = Compos.Core.Editor.current_buffer()

        # The caret was measured against the text the page had. A chat
        # writing above it since moved that text: the report is carried
        # through those edits, so it still names the place the reader chose.
        # A report measured before this page's own last key predates that
        # key, and the key's point stands.
        with true <- Compos.Core.Buffer.exists?(buf),
             false <- is_integer(p["v"]) and p["v"] < Map.get(own, buf, 0),
             {:ok, point} <- reported_byte(buf, p["v"], point),
             {:ok, mark} <- reported_byte(buf, p["v"], p["mark"]) do
          min_byte = input_min_byte(buf)
          point = max(point, min_byte)
          mark = if is_integer(mark), do: max(mark, min_byte), else: nil
          mark = if mark != point, do: mark, else: nil
          detail = if is_integer(p["detail"]), do: p["detail"], else: 1

          {target_point, handled?} =
            cond do
              detail == 2 and mark == nil and p["extend"] != true ->
                {ws, we} = word_bounds_at(Compos.Core.Buffer.text(buf), point)
                ws = max(ws, min_byte)
                if ws < we do
                  Compos.Core.Buffer.set_mark(buf, ws)
                  Compos.Core.Buffer.set_local(buf, "cua-transient-mark", true)
                  {we, true}
                else
                  {point, false}
                end

              detail >= 3 and mark == nil and p["extend"] != true ->
                {ls, le} = line_bounds_at(Compos.Core.Buffer.text(buf), point)
                ls = max(ls, min_byte)
                if ls < le do
                  Compos.Core.Buffer.set_mark(buf, ls)
                  Compos.Core.Buffer.set_local(buf, "cua-transient-mark", true)
                  {le, true}
                else
                  {point, false}
                end

              true ->
                {point, false}
            end

          unless handled? do
            cond do
              p["extend"] == true and mark == nil ->
                if Compos.Core.Buffer.mark(buf) == nil do
                  Compos.Core.Buffer.set_mark(buf, Compos.Core.Buffer.point(buf))
                end
                Compos.Core.Buffer.set_local(buf, "cua-transient-mark", true)

              mark != nil ->
                Compos.Core.Buffer.set_mark(buf, mark)
                if p["transient"] == true do
                  Compos.Core.Buffer.set_local(buf, "cua-transient-mark", true)
                end

              p["keep"] == true ->
                :ok

              true ->
                Compos.Core.Buffer.set_mark(buf, nil)
                if Compos.Core.Buffer.get_local(buf, "cua-transient-mark") == true do
                  Compos.Core.Buffer.set_local(buf, "cua-transient-mark", false)
                end
            end
          end

          Compos.Core.Buffer.goto(buf, target_point)

          # the caret moved with no command: point-motion-hook (editor.scm)
          # lets a package follow point here as post-command-hook does
          Compos.Core.Session.call_named("client-point-moved!", [buf])
        end
      end)
    end

    {:noreply, socket |> drain() |> refresh()}
  end

  # one handler for every click that runs a command: a transcript button
  # sends a command name, the modeline-info segment sends its buffer.
  # The Scheme gate ui-command! holds the whitelist — no policy here.
  # the release of the modifiers takes the chat card off a cycled window
  def handle_event("window_flash_end", _params, socket) do
    Input.run(socket.assigns.frame, fn ->
      Compos.Core.Session.call_named("run-command", ["window-flash-end"])
    end)

    {:noreply, socket |> drain() |> refresh()}
  end

  # the release of the modifiers ends a walk of the group tabs
  def handle_event("group_tab_walk_end", _params, socket) do
    Input.run(socket.assigns.frame, fn ->
      Compos.Core.Session.call_named("run-command", ["group-tab-walk-end"])
    end)

    {:noreply, socket |> drain() |> refresh()}
  end

  # a window's own events, shared with the handheld (LiveShared)
  def handle_event(event, params, socket) when event in @window_events do
    case LiveShared.window_event(event, params, socket.assigns.frame) do
      :refresh -> {:noreply, socket |> drain() |> refresh()}
      :quiet -> {:noreply, socket}
    end
  end

  # a click on a prompt's row, or on an element of the prompt's own HTML
  # that names one: minibuffer.scm picks that row as RET would
  def handle_event("mb_pick", %{"label" => label}, socket) when is_binary(label) do
    Input.run(socket.assigns.frame, fn ->
      Compos.Core.Session.call_named("minibuffer-pick!", [label])
    end)

    {:noreply, socket |> drain() |> refresh()}
  end

  # a click on a prompt's tab: minibuffer.scm goes there
  def handle_event("mb_tab", %{"label" => label}, socket) when is_binary(label) do
    Input.run(socket.assigns.frame, fn ->
      Compos.Core.Session.call_named("minibuffer-tab-pick!", [label])
    end)

    {:noreply, socket |> drain() |> refresh()}
  end

  # a click or tap on a transient menu row: transient.scm selects and runs it
  def handle_event("transient_pick", %{"i" => i}, socket) do
    case LiveShared.transient_pick(socket.assigns.frame, i) do
      :refresh -> {:noreply, socket |> drain() |> refresh()}
      :quiet -> {:noreply, socket}
    end
  end

  # a click on the frame tab rail: stand in that group. The chip that
  # counts the groups the rail left out opens the board instead.
  def handle_event("frame_tab", %{"id" => id}, socket) when is_binary(id) and id != "" do
    Input.run(socket.assigns.frame, fn ->
      Compos.Core.Session.call_named("frame-tab!", [id])
    end)

    {:noreply, socket |> drain() |> refresh()}
  end

  def handle_event("frame_tab", _params, socket) do
    Input.run(socket.assigns.frame, fn ->
      Compos.Core.Session.call_named("run-command", ["groups"])
    end)

    {:noreply, socket |> drain() |> refresh()}
  end

  # a block page scrolled the part point is in out of view: point follows to
  # the first part still on screen, and focus stays where it is
  # a click on a corner notice: notifications.scm takes it away and goes
  # where it points
  def handle_event("notifications_bell", _params, socket) do
    Input.run(socket.assigns.frame, fn ->
      Compos.Core.Session.call_named("run-command", ["notifications"])
    end)

    {:noreply, socket |> drain() |> refresh()}
  end

  # top-left compos icon menu: Scheme builds the tree on open and handles clicks
  def handle_event("app_menu_toggle", _params, socket) do
    if Map.get(socket.assigns, :app_menu) do
      {:noreply, assign(socket, app_menu: nil, menu_open: nil)}
    else
      {:noreply, assign(socket, app_menu: fetch_app_menu(socket.assigns[:frame]), menu_open: nil)}
    end
  end

  # a menu-bar title (menu-bar-mode): the same dropdown, under the title.
  # A second click on the open title closes it.
  def handle_event("menu_bar_open", %{"id" => id}, socket) when is_binary(id) do
    if Map.get(socket.assigns, :app_menu) && Map.get(socket.assigns, :menu_open) == id do
      {:noreply, assign(socket, app_menu: nil, menu_open: nil)}
    else
      menu = fetch_menu_bar_menu(socket.assigns[:frame], id, active_buffer(socket.assigns[:state]))
      {:noreply, assign(socket, app_menu: menu, menu_open: id)}
    end
  end

  def handle_event("app_menu_close", _params, socket) do
    {:noreply, assign(socket, app_menu: nil, menu_open: nil)}
  end

  def handle_event("app_menu_act", %{"id" => id}, socket) when is_binary(id) do
    Input.run(socket.assigns.frame, fn ->
      Compos.Core.Session.call_named("compos-menu-act!", [id])
    end)

    # a native menu item can change what the menus hold: send them again
    {:noreply, socket |> assign(app_menu: nil, menu_open: nil, native_menu_key: nil) |> drain() |> refresh()}
  end

  def handle_event("notice_click", %{"seq" => seq}, socket) when is_binary(seq) do
    Input.run(socket.assigns.frame, fn ->
      Compos.Core.Session.call_named("notifications-click!", [seq])
    end)

    {:noreply, socket |> drain() |> refresh()}
  end

  # a button on a corner notice: notifications.scm knows what it does
  def handle_event("notice_act", %{"seq" => seq, "n" => n}, socket) when is_binary(seq) and is_binary(n) do
    Input.run(socket.assigns.frame, fn ->
      Compos.Core.Session.call_named("notifications-act!", [seq, n])
    end)

    {:noreply, socket |> drain() |> refresh()}
  end

  # a plain single click, sent after the event that put point: what it
  # means is the buffer's (mouse-click-hook; a list opens the row)
  def handle_event("mouse_click", %{"win" => win}, socket) do
    with id when is_integer(id) <- safe_int(win) do
      Input.run(socket.assigns.frame, fn ->
        Compos.Core.Editor.set_active(id)
        Compos.Core.Session.call_named("mouse-clicked!", [])
      end)
    end

    {:noreply, socket |> drain() |> refresh()}
  end

  def handle_event("block_point", %{"win" => win, "line" => line}, socket) when is_integer(line) do
    with id when is_integer(id) <- safe_int(win) do
      Input.run(socket.assigns.frame, fn ->
        Compos.Core.Session.call_named("anchor-follow-scroll!", [id, line])
      end)
    end

    {:noreply, socket |> drain() |> refresh()}
  end

  # a client-scrolled window reporting its pixel offset (S1) — a passive
  # mirror into the leaf, so refresh and restart give the place back
  # a native view loaded a page on its own: its buffer follows it
  def handle_event("native_web_loaded", %{"buffer" => buf, "url" => url} = p, socket)
      when is_binary(buf) and is_binary(url) do
    title = if is_binary(p["title"]), do: p["title"], else: ""

    if fid = socket.assigns[:frame] do
      Input.run(fid, fn ->
        Compos.Core.Session.call_named("web-native--loaded!", [buf, url, title])
      end)
    end

    {:noreply, socket}
  end

  # the desktop shell answered a browser-use op (native-browser-* in
  # web.scm): hand the answer to the Scheme that asked
  def handle_event("native_web_reply", %{"req" => req, "ok" => ok, "value" => value}, socket)
      when is_binary(value) do
    if fid = socket.assigns[:frame] do
      Input.run(fid, fn ->
        Compos.Core.Session.call_named("web-native--reply!", [req, ok == true, value])
      end)
    end

    {:noreply, socket}
  end

  def handle_event("cscroll", %{"win" => win, "top" => top}, socket) when is_integer(top) do
    with id when is_integer(id) <- safe_int(win) do
      Compos.Core.Editor.set_client_top(id, top, socket.assigns.frame)
    end

    {:noreply, socket}
  end

  # a client's JS failure, reported by the root hook: one line in *Messages*
  # appearance.js: the system's light or dark appearance, on connect and on change
  def handle_event("appearance", %{"dark" => dark}, socket) when is_boolean(dark) do
    Input.run(socket.assigns.frame, fn ->
      Compos.Core.Session.call_named("system-appearance!", [dark])
    end)

    {:noreply, socket}
  end

  def handle_event("client_error", %{"m" => m}, socket) when is_binary(m) do
    Compos.Core.Session.call_named("message", ["browser: " <> String.slice(m, 0, 500)])
    {:noreply, socket}
  end

  def handle_event("viewport", %{"rows" => rows}, socket) when is_integer(rows) do
    Compos.Core.Editor.set_total_rows(rows, socket.assigns.frame)
    {:noreply, socket |> drain() |> refresh()}
  end

  # per-window row counts: line height varies per buffer (per-buffer styles),
  # so the client measures each window against its own lines
  def handle_event("win_rows", %{"rows" => rows}, socket) when is_map(rows) do
    parsed =
      for {id, n} <- rows, is_integer(n), id_int = safe_int(id), into: %{}, do: {id_int, n}

    Compos.Core.Editor.set_window_rows(parsed, socket.assigns.frame)
    {:noreply, socket |> drain() |> refresh()}
  end

  # per-window column counts: the table views lay out in characters, so
  # the client measures its own font and says how many fit
  def handle_event("win_cols", %{"cols" => cols}, socket) when is_map(cols) do
    parsed =
      for {id, n} <- cols, is_integer(n), id_int = safe_int(id), into: %{}, do: {id_int, n}

    if Compos.Core.Editor.set_window_cols(parsed, socket.assigns.frame) do
      # a window that changed width is a window configuration change: the
      # editor says so, and Scheme decides what has to be drawn again
      Compos.Core.Session.eval("(when (boundp 'window-config-changed!) (window-config-changed!))")

      {:noreply, socket |> drain() |> refresh()}
    else
      {:noreply, socket}
    end
  end

  # Mouse drag of a horizontal split divider: validate the [win, share] pairs
  # and hand the resize policy to Scheme (panes-resize-columns!).
  def handle_event("window_resize_drag", %{"columns" => cols} = p, socket) when is_list(cols) do
    pairs =
      for [win, share] <- cols,
          id = safe_int(win),
          is_integer(id),
          is_number(share) and share > 0 and share <= 1.0,
          do: [id, share / 1]

    if pairs != [] do
      left = safe_int(p["left"]) || false
      right = safe_int(p["right"]) || false

      Input.run(socket.assigns.frame, fn ->
        Compos.Core.Session.call_named("panes-resize-columns!", [pairs, left, right])
      end)

      {:noreply, socket |> drain() |> refresh()}
    else
      {:noreply, socket}
    end
  end

  # per-window wrap maps: where the client saw each visual row begin, as
  # source byte offsets, with the buffer version the page showed. Kept for
  # the next key; it draws nothing, so nothing is refreshed
  def handle_event("wrap_map", %{"maps" => maps}, socket) when is_map(maps) do
    parsed =
      for {id, %{"v" => v, "r" => rows}} <- maps,
          is_integer(v),
          is_list(rows),
          Enum.all?(rows, &is_integer/1),
          id_int = safe_int(id),
          is_integer(id_int),
          into: %{},
          do: {id_int, {v, rows}}

    Compos.Core.Editor.set_wrap_maps(parsed, socket.assigns.frame)
    {:noreply, socket}
  end

  # wheel scrolls the hovered window when the client identified one,
  # falling back to this frame's active window
  def handle_event("scroll", %{"lines" => lines} = params, socket) when is_integer(lines) do
    case safe_int(params["win"]) do
      win when is_integer(win) -> Compos.Core.Editor.scroll_window(win, lines)
      _ -> Compos.Core.Editor.scroll_active(lines, socket.assigns.frame)
    end

    {:noreply, socket |> drain() |> refresh()}
  end

  # mouse click: select the window (policy in scheme — a chat snaps point to
  # its input region), then place point when the click hit a text line.
  # A win-only event is a window selection, not a click on text: the blur
  # relay sends one for ANY click in a preview iframe, right clicks
  # included, so it must keep the region.
  def handle_event("mouse", %{"win" => win} = params, socket) do
    with id when is_integer(id) <- safe_int(win) do
      Input.run(socket.assigns.frame, fn ->
        case params do
          %{"line" => line, "col" => col} when is_integer(line) and is_integer(col) ->
            # A click and a visual-row move take this same path, and they
            # differ only in what becomes of the mark. Clearing it here
            # unconditionally made every move a click, so the visual-line
            # handler could not extend a selection at all and had to refuse
            # the key. Where the caret goes is geometry; whether the region
            # grows is the editor's business, so it rides as a parameter.
            #
            # Extending starts a region at point when there is none — the
            # same rule `preview-goto-src!` follows for the preview.
            mark =
              if params["extend"] == true,
                do: "(unless (mark) (set-mark! (point)))",
                else: "(set-mark! #f)"

            Compos.Core.Session.eval("(begin (mouse-select-window! #{id}) #{mark})")
            Compos.Core.Editor.mouse_goto(id, line, col)

          _ ->
            Compos.Core.Session.eval("(mouse-select-window! #{id})")
        end
      end)
    end

    {:noreply, socket |> drain() |> refresh()}
  end

  # A click inside a rendered document can name a source fragment when the
  # renderer does not provide exact source offsets. HTML uses this path.
  def handle_event("preview_goto", %{"win" => win} = p, socket) do
    with id when is_integer(id) <- safe_int(win) do
      Input.run(socket.assigns.frame, fn ->
        command = if p["extend"] == true, do: "preview-select!", else: "preview-goto!"

        Compos.Core.Session.call_named(command, [
          id,
          p["before"] || "",
          p["after"] || "",
          p["wb"] || "",
          p["wa"] || "",
          count_arg(p["nth"]),
          count_arg(p["wn"]),
          dir_arg(p["dir"])
        ])
      end)
    end

    {:noreply, socket |> drain() |> refresh()}
  end

  # a click or a visual-line key inside a markdown preview's iframe: the
  # hook sends the text node split at the caret, how many times that text
  # comes before it on the page, and which way the key moves. Scheme finds
  # the spot in the source.
  def handle_event("preview_goto_pos", %{"win" => win, "pos" => pos} = p, socket)
      when is_integer(pos) do
    with id when is_integer(id) <- safe_int(win) do
      Input.run(socket.assigns.frame, fn ->
        Compos.Core.Session.call_named("preview-goto-pos!", [id, pos, p["extend"] == true])
      end)
    end

    {:noreply, socket |> drain() |> refresh()}
  end

  # drag: the native selection, mirrored into mark + point
  def handle_event(
        "mouse_sel",
        %{"win" => win, "al" => al, "ac" => ac, "fl" => fl, "fc" => fc},
        socket
      )
      when is_integer(al) and is_integer(ac) and is_integer(fl) and is_integer(fc) do
    with id when is_integer(id) <- safe_int(win) do
      Input.run(socket.assigns.frame, fn ->
        Compos.Core.Session.eval("(mouse-select-window! #{id})")
        Compos.Core.Editor.mouse_region(id, al, ac, fl, fc)
      end)
    end

    {:noreply, socket |> drain() |> refresh()}
  end

  # system clipboard: Cmd-V arrives as a browser paste event
  def handle_event("paste", %{"text" => text} = p, socket) when is_binary(text) do
    frame = socket.assigns.frame

    Input.run(frame, fn ->
      case client_range(p, frame) do
        # no editable selection to speak of (a prompt, a list): the old rule
        {-1, -1} ->
          Compos.Core.Session.eval("(clipboard-paste! #{scheme_string(text)})")

        {from, to} ->
          Compos.Core.Session.call_named("clipboard-paste-range!", [text, from, to])
      end
    end)

    {:noreply, socket |> ack(p) |> drain() |> refresh()}
  end

  # the page drew this daemon's logo as a PNG (the Logo hook in app.js): it
  # becomes the installed app's icon, the one the Dock and the app switcher show
  def handle_event("logo_icon", %{"v" => v, "data" => data}, socket)
      when is_binary(v) and is_binary(data) do
    with {:ok, png} <- Base.decode64(data), do: Compos.Ui.Logo.store_icon(v, png)
    {:noreply, socket}
  end

  # Browsers expose pasted files as clipboard items. Keep the bytes base64
  # encoded across the LiveView event; Scheme chooses the destination and
  # inserts the document markup.
  def handle_event("paste_image", %{"data" => data, "mime" => mime}, socket)
      when is_binary(data) and is_binary(mime) do
    result =
      Input.run(socket.assigns.frame, fn ->
        Compos.Core.Session.call_named("clipboard-image-paste!", [data, mime])
      end)

    case result do
      {:ok, _} ->
        :ok

      {:error, reason} ->
        require Logger
        Logger.error("image paste failed: #{inspect(reason)}")
    end

    {:noreply, socket |> drain() |> refresh()}
  end

  # Cmd-C with no native selection: reply with the region (or kill top)
  # for the client to put on the OS clipboard — what "copy" MEANS is
  # Scheme's (clipboard-copy), like paste (S12, dup #26)
  #
  # Cmd-C and Cmd-X with a selection on an editable surface: the browser
  # sends the selection as bytes and takes the text from here. The rows it
  # draws are not the source (a fold hides lines, a marker adds
  # characters), so the text it would copy itself is not the text.
  def handle_event("copy", params, socket) do
    frame = socket.assigns.frame

    text =
      Input.run(frame, fn ->
        result =
          case client_range(params, frame) do
            {from, to} when from >= 0 and to > from ->
              Compos.Core.Session.call_named("clipboard-copy-range", [from, to])

            _ ->
              Compos.Core.Session.call_named("clipboard-copy", [])
          end

        case result do
          {:ok, text} when is_binary(text) -> text
          _ -> ""
        end
      end)

    {:noreply,
     socket
     |> push_event("clipboard", %{text: text})
     |> drain()
     |> refresh()}
  end

  def handle_event("cut", params, socket) do
    frame = socket.assigns.frame

    text =
      Input.run(frame, fn ->
        {from, to} = client_range(params, frame)
        buffer = Compos.Core.Editor.current_buffer()
        if Compos.Core.Buffer.exists?(buffer), do: Compos.Core.Buffer.break_undo_chain(buffer)
        result = Compos.Core.Session.call_named("clipboard-cut-range", [from, to])
        Compos.Core.Editor.finish_command("clipboard-cut", false)

        case result do
          {:ok, text} when is_binary(text) -> text
          _ -> ""
        end
      end)

    socket = if text == "", do: socket, else: push_event(socket, "clipboard", %{text: text})
    {:noreply, socket |> ack(params) |> drain() |> refresh()}
  end

  # The byte range the browser measured in its selection, {from, to}, when
  # it is about the selected window and the text version that window
  # holds; {-1, -1} when there is none to trust. It runs inside Input.run.
  defp client_range(p, frame) do
    buffer = Compos.Core.Editor.current_buffer()

    with true <- is_integer(p["from"]) and is_integer(p["to"]),
         true <- p["from"] >= 0 and p["to"] >= p["from"],
         true <- safe_int(p["win"]) == Compos.Core.Editor.active_window(frame),
         true <- Compos.Core.Buffer.exists?(buffer),
         true <- p["v"] == Compos.Core.Buffer.version(buffer) do
      {p["from"], p["to"]}
    else
      _ -> {-1, -1}
    end
  end

  defp scheme_string(text) do
    escaped =
      text
      |> String.replace("\\", "\\\\")
      |> String.replace("\"", "\\\"")
      |> String.replace("\n", "\\n")

    ~s{"#{escaped}"}
  end

  @impl true
  def handle_info({:frame_change, _}, socket), do: {:noreply, socket |> drain() |> refresh()}

  # A token travels with the timer message, because the message carries no
  # other identity: a chord that finished and a new one that started
  # between arming the timer and it firing both look like "some refresh
  # happened" to this process. A stale timer -- one `arm_which_key` already
  # tried to cancel, but the message had already queued -- sets wk_shown for
  # whatever chord is pending NOW, not the one the delay was timed for, and
  # wk_shown then never comes back down: every later prefix key skips the
  # debounce and shows the panel at once.
  #
  # The token is not the pending keys. The keys repeat: C-x, a command, then
  # C-x again is the most common chord pair there is, and the stale timer of
  # the first C-x carries the same keys as the second one. Every arm takes a
  # number of its own, so no message can ever answer for a later timer.
  def handle_info({:which_key_show, token}, socket) do
    if token == socket.assigns[:wk_token] do
      {:noreply, socket |> assign(wk_timer: nil, wk_shown: true) |> refresh()}
    else
      {:noreply, socket}
    end
  end

  # Scheme sent this client an event (client-push!): pass it to the page
  def handle_info({:client_push, event, json}, socket),
    do: {:noreply, push_event(socket, event, %{json: json})}

  def handle_info({:editor_change, _}, socket), do: {:noreply, socket |> drain() |> refresh()}
  def handle_info({:buffer_display, _}, socket), do: {:noreply, socket |> drain() |> refresh()}
  def handle_info({:buffer_change, _, _}, socket), do: {:noreply, socket |> drain() |> refresh()}

  # see compact_heap/0: by now the render that followed the refresh is
  # done, and only the current socket is live
  def handle_info(:compact_heap, socket) do
    Process.delete(:compos_compact_heap)
    :erlang.garbage_collect()
    {:noreply, socket}
  end

  # coalesce bursts: drain all queued change notifications, render once
  defp drain(socket), do: LiveShared.drain(socket)

  # timed as two halves: the editor state read (a call into the Editor
  # server, which waits when a command holds it) and the decoration of
  # the window tree (this process's own work)
  defp refresh(socket) do
    t0 = System.monotonic_time(:millisecond)
    # the boot id rides every render: a hot-swapped page module bumps it,
    # and the client's boot check reloads the page when it moves
    socket = assign(socket, boot_id: :persistent_term.get(:compos_boot_id, "dev"))
    {socket, state_ms} = refresh_state(socket)
    total = System.monotonic_time(:millisecond) - t0

    :telemetry.execute(
      [:compos, :ui, :refresh],
      %{duration: total, state: state_ms, decorate: total - state_ms},
      %{frame: socket.assigns[:frame]}
    )

    compact_heap()
    socket
  end

  # Every refresh builds a new window tree of a few MiB, and the old one
  # becomes garbage. The generational collector promotes that garbage to
  # the old heap and sweeps it only every 65535 minor collections, so a
  # busy tab's heap grew to 36 MiB on a live set of a few. Phoenix spawns
  # this process, so fullsweep_after cannot be set on it; instead, once
  # the heap passes @heap_limit, a full sweep runs as the next message,
  # after the render, when the old tree is no longer referenced. It costs
  # about a millisecond and runs only when the heap has grown.
  @heap_limit 8 * 1024 * 1024

  defp compact_heap do
    {:total_heap_size, words} = Process.info(self(), :total_heap_size)

    if words * :erlang.system_info(:wordsize) > @heap_limit and
         Process.get(:compos_compact_heap) == nil do
      Process.put(:compos_compact_heap, true)
      send(self(), :compact_heap)
    end

    :ok
  end

  # A real debounce. The CSS animation only made the panel INVISIBLE for the
  # idle delay; the browser still built its 219 nodes on the first key of
  # every chord, so C-x b rendered the whole C-x panel and threw it away.
  # Holding the render back means a fast chord costs nothing and draws
  # nothing. The delay is Scheme's which-key-idle-delay, which appearance.scm
  # publishes as the chrome value which-key-delay-ms.
  defp hold_which_key(%{which_key: nil} = state, socket),
    do: {state, cancel_which_key(socket)}

  defp hold_which_key(state, socket) do
    pending = Map.get(state, :pending, [])

    cond do
      # up already: it follows the pending keys without flickering. The
      # rows come from Scheme now, not with every key: a fast chord never
      # pays for them (which-key-rows walks the buffer's whole ladder)
      socket.assigns[:wk_shown] ->
        # no rows (a buffer with which-key off) draws no panel
        {%{state | which_key: which_key_groups(pending, socket.assigns[:frame])}, socket}

      # the delay is idle time, not time since the chord began: while the
      # panel is still held back, every further prefix key restarts it. A
      # chord typed steadily but not fast — C-x, then r — used to spend the
      # first key's leftover delay and pop the panel a breath after the
      # second key, which reads as the key having summoned it.
      socket.assigns[:wk_pending] == pending and socket.assigns[:wk_timer] ->
        {%{state | which_key: nil}, socket}

      true ->
        {%{state | which_key: nil}, arm_which_key(state, socket, pending)}
    end
  end

  # (KEY COMMAND MODIFIERS LABEL) rows from Scheme, as the panel draws them
  defp which_key_groups(pending, fid) do
    case Compos.Core.Session.call_named("which-key-groups", [pending], fid, 5_000, :ui) do
      {:ok, [count, groups]} -> {count, groups}
      _ -> nil
    end
  end

  defp arm_which_key(state, socket, pending) do
    if t = socket.assigns[:wk_timer], do: Process.cancel_timer(t)
    token = socket.assigns[:wk_token] + 1
    timer = Process.send_after(self(), {:which_key_show, token}, trunc(chrome(state, "which-key-delay-ms", 500)))
    assign(socket, wk_timer: timer, wk_shown: false, wk_pending: pending, wk_token: token)
  end

  # The token moves here too: a chord that ends retires its timer, so the
  # message that timer already queued answers for nothing.
  defp cancel_which_key(socket) do
    token = socket.assigns[:wk_token]

    token =
      case socket.assigns[:wk_timer] do
        nil ->
          token

        t ->
          Process.cancel_timer(t)
          token + 1
      end

    assign(socket, wk_timer: nil, wk_shown: false, wk_pending: [], wk_token: token)
  end

  defp refresh_state(socket) do
    fid = socket.assigns[:frame]
    t0 = System.monotonic_time(:millisecond)
    # a frame deleted under us comes back under the same id (LiveShared)
    {state, effects} = LiveShared.frame_state(fid)

    state_ms = System.monotonic_time(:millisecond) - t0

    # While a prompt owns the keyboard the browser stops syncing the caret
    # (layouts.ex syncEditable), so a preview that moves point — imenu,
    # ripgrep, load-theme — would land invisibly in the window it came
    # from. Nothing is the native-caret surface while a prompt is up: the
    # server draws the cursor and marks the current row again, and the
    # client scrolls that row into view.
    caret_owner = if state.minibuffer, do: nil, else: state.active
    socket = sync_ropes(socket, state, caret_owner)

    {tree, line_cache} =
      decorate_display(
        state.tree,
        previous_leaves(socket.assigns[:state] && socket.assigns.state.tree),
        socket.assigns.line_cache,
        state.faces,
        caret_owner,
        Map.get(socket.assigns, :client_origin)
      )

    state = %{state | tree: with_mode_line(tree, chrome(state, "mode-line-format"))}

    {state, socket} = hold_which_key(state, socket)

    # cache entries for windows that left the tree die with them (S15)
    ids = state.tree |> leaf_ids() |> MapSet.new()

    line_cache =
      Map.filter(line_cache, fn
        {{_kind, id}, _} -> MapSet.member?(ids, id)
        {id, _} -> MapSet.member?(ids, id)
      end)

    subscribed =
      if connected?(socket) do
        visible = state.tree |> event_buffers() |> MapSet.new()

        # a buffer that left the window set stops feeding this client (S15)
        LiveShared.resubscribe(socket.assigns.subscribed, visible)
      else
        socket.assigns.subscribed
      end

    {tabs, tabs_key} = frame_tabs(socket, state)
    {menu_titles, menu_titles_key} = frame_menu_titles(socket, state)

    socket =
      assign(socket,
        state: state,
        subscribed: subscribed,
        line_cache: line_cache,
        tabs: tabs,
        tabs_key: tabs_key,
        menu_titles: menu_titles,
        menu_titles_key: menu_titles_key
      )
      |> menu_bar_request(state)
      |> menu_bar_leading(state)
      |> native_menu(state)

    # a command left text for this client's OS clipboard (copy-buffer-link)
    socket =
      case fid && effects.clipboard do
        text when is_binary(text) -> push_event(socket, "clipboard", %{text: text})
        _ -> socket
      end

    socket =
      case fid && effects.navigation do
        url when is_binary(url) -> push_event(socket, "navigate", %{url: url})
        _ -> socket
      end

    # a strip scroll asked the client to slide the panes. The token
    # changes on each request, so the client sees a new one on the
    # element before the patch replaces the panes (strip-slide.js).
    socket =
      case fid && effects.slide do
        dir when is_binary(dir) ->
          assign(socket, slide: "#{dir}:#{System.unique_integer([:positive])}")

        _ ->
          socket
      end

    # a motion command asked the browser's layout to move the selection
    socket =
      case fid && effects.select do
        {alter, dir, gran, count} ->
          push_event(socket, "select", %{
            alter: alter,
            dir: dir,
            granularity: gran,
            count: count
          })

        {alter, dir, gran} ->
          push_event(socket, "select", %{alter: alter, dir: dir, granularity: gran, count: 1})

        _ ->
          socket
      end

    {socket, state_ms}
  end

  # Input runs an event before it returns, so the next render holds the
  # effect of the input numbered SEQ. The client's rope drops its
  # prediction up to that number (Compos.Ui.RopeSync).
  defp ack(socket, %{"seq" => seq}) when is_integer(seq), do: assign(socket, intent_ack: seq)
  defp ack(socket, _params), do: socket

  # The client holds a rope of the text in the window that owns the caret,
  # when Scheme turns predict-mode on there (Compos.Ui.RopeSync). Only that
  # window takes typed text, so only that window keeps an entry.
  defp sync_ropes(socket, state, owner) do
    sent = socket.assigns[:rope_sent] || %{}
    ack = socket.assigns[:intent_ack] || 0

    leaf =
      state.tree
      |> leaves()
      |> Enum.find(&(&1.id == owner and Compos.Ui.RopeSync.predict?(&1)))

    case leaf do
      nil ->
        assign(socket, rope_sent: %{})

      leaf ->
        registry = Map.get(state.chrome || %{}, "predict-skip")
        skip = Compos.Ui.RopeSync.skip_keys(leaf, registry)
        hold = Map.get(state, :key_hold, false)
        {payload, entry} = Compos.Ui.RopeSync.payload(leaf, Map.get(sent, leaf.id), ack, skip, hold)
        socket = assign(socket, rope_sent: %{leaf.id => entry})
        if payload, do: push_event(socket, "rope", payload), else: socket
    end
  end

  defp leaves(%{type: :leaf} = leaf), do: [leaf]
  defp leaves(%{type: :split, children: children}), do: Enum.flat_map(children, &leaves/1)
  defp leaves(_), do: []

  # A window draws its buffer's mode-line format, else the frame default.
  defp with_mode_line(%{type: :split, children: children} = split, default),
    do: %{split | children: Enum.map(children, &with_mode_line(&1, default))}

  defp with_mode_line(%{type: :leaf} = leaf, default),
    do: Map.put(leaf, :mode_line_format, Map.get(leaf, :mode_line_format) || default)

  defp with_mode_line(node, _default), do: node

  # The scheme and host the browser used to reach the editor. App iframes
  # load from this host on the app port instead of hardcoding 127.0.0.1.
  defp client_origin(socket) do
    from_connect_params(socket) || from_connect_info(socket)
  end

  defp from_connect_params(socket) do
    with %{"origin" => raw} when is_binary(raw) <- get_connect_params(socket),
         %URI{scheme: scheme, host: host} when scheme in ["http", "https"] and is_binary(host) <-
           URI.parse(raw),
         normalized = %URI{scheme: scheme, host: String.downcase(host)},
         true <- Compos.Ui.Reach.local_origin?(normalized) do
      normalized
    else
      _ -> nil
    end
  end

  defp from_connect_info(socket) do
    uri = get_connect_info(socket, :uri)
    x_headers = get_connect_info(socket, :x_headers) || []

    forwarded_host = header_first(x_headers, "x-forwarded-host")
    forwarded_proto = header_first(x_headers, "x-forwarded-proto")

    host =
      case forwarded_host do
        h when is_binary(h) -> parse_forwarded_host(h)
        _ -> uri && uri.host
      end

    scheme =
      case forwarded_proto do
        s when s in ["http", "https"] -> s
        _ -> (uri && uri.scheme) || "http"
      end

    with true <- is_binary(host) and host != "",
         normalized = %URI{scheme: scheme, host: String.downcase(host)},
         true <- Compos.Ui.Reach.local_origin?(normalized) do
      normalized
    else
      _ -> nil
    end
  end

  defp header_first(headers, name) do
    Enum.find_value(headers, fn
      {k, v} when is_binary(k) and is_binary(v) ->
        if String.downcase(k) == name do
          v |> String.split(",") |> hd() |> String.trim()
        end

      _ ->
        nil
    end)
  end

  defp parse_forwarded_host(raw) do
    case URI.parse("http://" <> raw) do
      %URI{host: host} when is_binary(host) and host != "" -> host
      _ -> nil
    end
  end

  defp line_param(params) do
    case Integer.parse(to_string(params["line"] || "")) do
      {n, ""} when n > 0 -> n
      _ -> false
    end
  end

  defp leaf_ids(%{type: :leaf, id: id}), do: [id]
  defp leaf_ids(%{type: :split, children: children}), do: Enum.flat_map(children, &leaf_ids/1)
  defp leaf_ids(_), do: []

  defp frame_file_path(%{tree: tree, active: active}), do: active_file_path(tree, active)

  defp active_file_path(%{type: :leaf, id: id, path: path}, id)
       when is_binary(path) and path != "",
       do: path

  defp active_file_path(%{type: :split, children: children}, id),
    do: Enum.find_value(children, &active_file_path(&1, id))

  defp active_file_path(_, _), do: nil

  # The raw PTY channel owns terminal painting. Its transcript still changes
  # as a normal buffer, but those changes must not refresh the LiveView tree.
  defp event_buffers(%{type: :leaf, render_mode: "terminal"}), do: []
  defp event_buffers(%{type: :leaf, buffer: buffer}), do: [buffer]

  defp event_buffers(%{type: :split, children: children}),
    do: Enum.flat_map(children, &event_buffers/1)

  defp event_buffers(_), do: []

  @doc """
  The display list for a window tree, for another client of the same
  payload (the handheld view). ACTIVE is the window that owns the caret,
  nil while a prompt is up. Returns the decorated tree and the cache.
  """
  def decorate_tree(tree, cache, faces, active, origin \\ nil),
    do: decorate(tree, cache, faces, active, origin)

  # two-level cache: the raw line split is keyed by buffer VERSION only, so
  # cursor motion never re-splits the buffer; span decoration (cursor/region/
  # hl-line) is recomputed per render but only for lines it actually touches
  defp previous_leaves(%{type: :leaf, id: id} = leaf), do: %{id => leaf}

  defp previous_leaves(%{type: :split, children: children}) do
    Enum.reduce(children, %{}, fn child, leaves -> Map.merge(leaves, previous_leaves(child)) end)
  end

  defp previous_leaves(_), do: %{}

  defp decorate_display(%{type: :split} = split, previous, cache, faces, active, origin) do
    {children, cache} =
      Enum.map_reduce(split.children, cache, &decorate_display(&1, previous, &2, faces, active, origin))

    {%{split | children: children}, cache}
  end

  defp decorate_display(%{type: :leaf} = leaf, previous, cache, faces, active, origin) do
    old = previous[leaf.id]

    if old && old.buffer == leaf.buffer &&
         (Map.get(leaf, :display_updating, false) || Events.display_updating?(leaf.buffer)) do
      {old, cache}
    else
      decorate(leaf, cache, faces, active, origin)
    end
  end

  defp decorate(%{type: :split} = split, cache, faces, active, origin) do
    {children, cache} =
      Enum.map_reduce(split.children, cache, &decorate(&1, &2, faces, active, origin))

    {%{split | children: children}, cache}
  end

  defp decorate(%{type: :leaf, render_mode: "terminal"} = leaf, cache, _faces, _active, _origin) do
    {Map.put(leaf, :lines, []), cache}
  end

  # preview buffers skip the line machinery entirely; the theme is baked into
  # the srcdoc (the sandboxed iframe can't see the parent's CSS vars).
  # markdown keys on point too: the preview is editable, so the reader must
  # see where the next keystroke lands. html does not — an authored
  # document gets no marker injected into it.
  defp decorate(%{type: :leaf, render_mode: rm} = leaf, cache, faces, _active, _origin)
       when rm in ["html", "markdown"] do
    pt = if rm == "markdown", do: leaf.point, else: 0
    mark = if rm == "markdown", do: leaf.mark, else: nil

    # the oembed generation moves when a tweet fetch lands, so the cached
    # placeholder misses and the card renders
    key =
      {leaf.buffer, leaf.version, rm, leaf.preview_authored, :erlang.phash2(faces), pt, mark,
       leaf.hidden_lines, Map.get(leaf, :narrow_lines),
       Map.get(leaf, :overlay_gen) || :erlang.phash2(leaf.overlays),
       Compos.Ui.Oembed.generation(),
       Map.get(leaf, :whitespace_mode),
       csv_preview_file_key(leaf, rm)}

    {html, cache} =
      case cache[{:preview, leaf.id}] do
        {^key, html} -> {html, cache}
        _ -> render_preview(rm, leaf, pt, mark, faces, cache)
      end

    shown_html =
      if Map.get(leaf, :cursor_visible, true),
        do: html,
        else: html <> "<style>.pt{visibility:hidden!important}</style>"

    {Map.merge(leaf, %{lines: [], preview: shown_html}),
     Map.put(cache, {:preview, leaf.id}, {key, html})}
  end

  # an app is not rendered here at all: the app origin serves it, and the
  # window holds only the frame that points at it
  defp decorate(%{type: :leaf, render_mode: "app"} = leaf, cache, _faces, _active, origin) do
    {Map.merge(leaf, %{lines: [], app_url: AppServer.app_url(leaf.buffer, leaf.app_gen, origin)}), cache}
  end

  # a live web page: the site's own origin serves it, so the window holds
  # only the frame that points at it
  defp decorate(%{type: :leaf, render_mode: "web"} = leaf, cache, _faces, _active, _origin) do
    {Map.put(leaf, :lines, []), cache}
  end

  # Scheme selects browser-file-mode. The view only signs its local path and
  # gives the browser an inert frame in which to use its native media viewer.
  defp decorate(%{type: :leaf, render_mode: "file", path: path} = leaf, cache, _faces, _active, _origin)
       when is_binary(path) do
    {Map.merge(leaf, %{lines: [], file_url: LocalFile.url(path)}), cache}
  end

  # rich diff: the buffer text IS the unified diff, so the cards are parsed
  # out of the same bytes the plain view shows. Only the controlled state —
  # which cards are open, git's status letters — rides the payload.
  # a generic block tree the mode composed. This clause converts plists to
  # maps and finds the buffer line point is on; it does not know what any
  # block means.
  #
  # The tree can hold byte ranges of the buffer (`range`), so the key is the
  # tree and the text up to the last range end: a key typed after that end
  # reuses the whole converted tree. The children of an isolated list keep
  # their views by their own plist and bytes, so a changed tree gives each
  # unchanged child the same term, and the list component skips it.
  defp decorate(%{type: :leaf, render_mode: "blocks"} = leaf, cache, _faces, _active, _origin) do
    # a large tree arrives as the read model's stand-in: equal stand-ins
    # name the same tree, so a hit costs no copy and no deep compare
    ref = Map.get(leaf, :blocks) || []
    source = Map.get(leaf, :rope) || leaf.text
    size = Map.get(leaf, :size) || source_size(source)
    entry = cache[{:blocks, leaf.id}]
    dirty_from = blocks_dirty_from(entry, leaf)

    entry =
      case entry do
        %{raw: ^ref, buf: buf, span: span} = e
        when buf == leaf.buffer and span <= size and
               (dirty_from == :none or dirty_from >= span) ->
          %{e | version: leaf.version}

        _ ->
          raw = Compos.Core.BufferView.big_value(ref) || []
          memo = if is_map(entry) and Map.get(entry, :buf) == leaf.buffer, do: Map.get(entry, :memo, %{}), else: %{}
          {blocks, {span, memo}} = blocks_build(raw, source, memo, leaf.id, dirty_from)
          inputs = Enum.map(blocks, &block_input?/1)

          %{raw: ref, buf: leaf.buffer, version: leaf.version, span: span,
            blocks: blocks, memo: memo, marks: Enum.any?(blocks, &block_marks?/1),
            # point's line also steers the scroll: a page whose parts name
            # their lines scrolls the part holding it into view, and a page
            # with no caret input and no followed tail scrolls in proportion.
            # A chat has an input, so it pays for neither.
            follows: Enum.any?(blocks, &block_lines?/1) or
              not (Enum.any?(inputs) or Enum.any?(blocks, &block_follow?/1)),
            inputs: inputs}
      end

    # only a tree with point marks, or one that follows point, needs point's line
    # (an entry cached before :follows existed reads as false)
    follows = Map.get(entry, :follows, false)
    line =
      if entry.marks or follows,
        do: Map.get(leaf, :line) || Compos.Core.Text.line_index(source_text(source), leaf.point) + 1,
        else: 0

    nlines =
      if follows and line > 0,
        do: Map.get(leaf, :total_lines) || length(:binary.matches(source_text(source), "\n")) + 1,
        else: 0

    {Map.merge(leaf, %{
       lines: [],
       blk: entry.blocks,
       blk_inputs: entry.inputs,
       blk_line: line,
       blk_nlines: nlines,
       blk_root: block_root(Map.get(leaf, :blocks_root)),
       blk_input: caret_input(leaf, Map.get(leaf, :blocks_input))
     }), Map.put(cache, {:blocks, leaf.id}, entry)}
  end

  # A text window: the rows of its viewport, from the core display model.
  defp decorate(%{type: :leaf} = leaf, cache, _faces, active, _origin) do
    {leaf, entry} =
      Compos.Core.Display.window(leaf, cache[leaf.id],
        caret_owner: active,
        embed_generation: Compos.Ui.Oembed.generation()
      )

    {lines, html_cache} = decorate_line_html(leaf.lines, leaf.id, leaf.buffer, Map.get(cache, {:html, leaf.id}, %{}))
    leaf = %{leaf | lines: lines}
    cache = cache |> Map.put(leaf.id, entry) |> Map.put({:html, leaf.id}, html_cache)
    {leaf, cache}
  end

  defp decorate_line_html(lines, win_id, buf_name, prev) do
    Enum.map_reduce(lines, %{}, fn ln, next ->
      key = {ln.num, ln.segs}
      sg_prefix = "sg-#{win_id}-#{ln.num}"

      html =
        case Map.fetch(prev, key) do
          {:ok, cached} ->
            cached

          :error ->
            if plain_segs?(ln.segs), do: render_plain_segs_html(sg_prefix, ln.segs), else: nil
        end

      ln =
        Map.merge(ln, %{
          dom_id: "ln-#{win_id}-#{ln.num}",
          sg_prefix: sg_prefix,
          html: html,
          buf: buf_name,
          win_id: win_id
        })

      {ln, Map.put(next, key, html)}
    end)
  end


  # preview.scm keeps the csv files a Markdown page reads; a changed file
  # changes the key, so the page draws again.
  defp csv_preview_file_key(_leaf, rm) when rm != "markdown", do: nil

  defp csv_preview_file_key(leaf, "markdown") do
    case Map.get(leaf, :preview_csv_files) do
      files when is_list(files) and files != [] ->
        for path <- files do
          case File.stat(path) do
            {:ok, stat} -> {path, stat.size, stat.mtime}
            _ -> {path, nil}
          end
        end

      _ ->
        []
    end
  end

  defp safe_int(v) when is_integer(v), do: v

  defp safe_int(v) when is_binary(v) do
    case Integer.parse(v) do
      {n, ""} -> n
      _ -> nil
    end
  end

  # a client that cannot name its window sends null: no window, no crash
  defp safe_int(_), do: nil

  # a reported byte at the version the page measured it against, carried
  # to the buffer's text now; no version means now, no byte means none
  defp reported_byte(_buf, _v, nil), do: {:ok, nil}
  defp reported_byte(_buf, nil, byte) when is_integer(byte), do: {:ok, byte}

  defp reported_byte(buf, v, byte) when is_integer(v) and is_integer(byte),
    do: Compos.Core.Buffer.map_since(buf, v, byte)

  defp reported_byte(_buf, _v, _byte), do: :error

  defp word_bounds_at(text, byte) when is_binary(text) and is_integer(byte) do
    len = byte_size(text)
    at = byte |> max(0) |> min(len)
    at = Compos.Scheme.Text.floor_utf8(text, at)
    if len == 0 do
      {0, 0}
    else
      probe = if at == len, do: prev_grapheme_start(text, at), else: at
      cls = char_class_at(text, probe)
      ws = scan_left(text, probe, cls)
      we = scan_right(text, probe, cls)
      {ws, we}
    end
  end

  defp line_bounds_at(text, byte) when is_binary(text) and is_integer(byte) do
    len = byte_size(text)
    at = byte |> max(0) |> min(len)
    ls = find_line_start(text, at)
    le = find_line_end(text, at, len)
    {ls, le}
  end

  defp find_line_start(_text, at) when at <= 0, do: 0
  defp find_line_start(text, at) do
    if :binary.at(text, at - 1) == ?\n, do: at, else: find_line_start(text, at - 1)
  end

  defp find_line_end(_text, at, len) when at >= len, do: len
  defp find_line_end(text, at, len) do
    if :binary.at(text, at) == ?\n, do: min(at + 1, len), else: find_line_end(text, at + 1, len)
  end

  defp prev_grapheme_start(_text, 0), do: 0
  defp prev_grapheme_start(text, at) do
    Compos.Scheme.Text.floor_utf8(text, at - 1)
  end

  defp char_class_at(text, at) do
    case String.next_grapheme(binary_part(text, at, byte_size(text) - at)) do
      {g, _} ->
        cond do
          g == "\n" -> :nl
          Regex.match?(~r/^[\p{L}\p{N}_]$/u, g) -> :word
          Regex.match?(~r/^[ \t]$/u, g) -> :space
          true -> :punct
        end
      nil -> :nl
    end
  end

  defp scan_left(_text, 0, _cls), do: 0
  defp scan_left(text, at, cls) do
    prev = prev_grapheme_start(text, at)
    if char_class_at(text, prev) == cls, do: scan_left(text, prev, cls), else: at
  end

  defp scan_right(text, at, cls) do
    len = byte_size(text)
    if at >= len do
      len
    else
      case String.next_grapheme(binary_part(text, at, len - at)) do
        {g, _} ->
          if char_class_at(text, at) == cls,
            do: scan_right(text, at + byte_size(g), cls),
            else: at
        nil -> len
      end
    end
  end

  # Run one key or intent of this page, and remember the version it left
  # its buffer at: a caret report the page measured before it is stale.
  defp own_input(socket, fun) do
    {buf, v} =
      Input.run(socket.assigns.frame, fn ->
        fun.()
        buf = Compos.Core.Editor.current_buffer()
        {buf, Compos.Core.Buffer.exists?(buf) && Compos.Core.Buffer.version(buf)}
      end)

    if is_integer(v),
      do: assign(socket, :own_input, Map.put(Map.get(socket.assigns, :own_input, %{}), buf, v)),
      else: socket
  end

  defp count_arg(n) when is_integer(n) and n >= 0, do: n
  defp count_arg(_), do: 0
  defp dir_arg(d) when d in [-1, 0, 1], do: d
  defp dir_arg(_), do: 0

  # --- rendering -------------------------------------------------------------


  # the disconnected mount is not a client: it attaches no frame and
  # renders a neutral splash — the connected mount replaces it (S14)
  def composml(%{state: nil} = assigns) do
    ~M"""
    <c-frame
      id="editor"
      class={instance_class("editor-root splash", @instance_accent)}
      style={instance_style(@instance_accent)}
      phx-hook="Keys"
      data-boot={@boot_id}
      data-instance={@instance_name}
    >
      <c-status style="display:flex;align-items:center;justify-content:center;height:100vh;opacity:.5;font-family:monospace">
        compos — connecting…
      </c-status>
    </c-frame>
    """
  end

  def composml(assigns) do
    assigns = assign(assigns, :anchored_win, mb_anchor_window(assigns.state))

    ~M"""
    <c-frame
      id="editor"
      role="application"
      aria-label="compos editor"
      class={instance_class("editor-root", @instance_accent)}
      style={root_style(@state, @instance_accent)}
      phx-hook="Keys"
      data-boot={@boot_id}
      data-frame={@frame}
      data-instance={@instance_name}
      data-cmd-keys={cmd_keys(@state)}
      data-fullscreen={fullscreen_request(@state)}
    >
      <style :if={@state.faces != %{}}><%= Phoenix.HTML.raw(Compos.Ui.FaceCSS.css(@state.faces)) %></style>
    <style :if={@state.styles != %{}}><%= Phoenix.HTML.raw(Enum.join(Map.values(@state.styles), "\n")) %></style>
      <c-workspace-bar :if={@state.workspace} class="workspace-bar" role="banner">
        <c-label class="workspace-bar-kind">WORKTREE</c-label>
        <strong :if={@state.workspace.project && @state.workspace.name}>
          {@state.workspace.project} / {@state.workspace.name}
        </strong>
        <strong :if={!(@state.workspace.project && @state.workspace.name)}>
          {@state.workspace.daemon}
        </strong>
        <c-field name="port" class="workspace-bar-port">PORT {workspace_port(@state.workspace.url)}</c-field>
        <c-field name="root" class="workspace-bar-root">{@state.workspace.root}</c-field>
        <c-hint class="workspace-bar-help">{chrome(@state, "workspace-help", "")}</c-hint>
      </c-workspace-bar>
      <.frame_header_line state={@state} tabs={@tabs} app_menu={assigns[:app_menu]} menu_leading={assigns[:menu_leading] || false} menu_armed={assigns[:menu_armed] || false} menu_titles={assigns[:menu_titles] || []} menu_open={assigns[:menu_open]} />
      <.frame_echo state={@state} />
      <.frame_notices state={@state} />
      <.frame_keycast state={@state} />
      <%!-- The id keys the windows for the patch: a notice, the keycast or
           any bar that comes and goes before them is inserted beside
           them, and never rebuilds them, which put every scroller back at
           its top. --%>
      <c-windows id="windows" class="windows" role="main" data-slide={assigns[:slide]}
        data-panes={motion_panes(@state)} data-pending={Enum.join(@state.pending, " ")}>
        <.tree node={@state.tree} active={@state.active} completion={@state.completion} window_mb={@anchored_win && {@anchored_win, @state.minibuffer}} />
      </c-windows>
      <c-which-key :if={@state.which_key && @state.minibuffer == nil && @state.transient == nil}
        id="which-key" phx-hook="WhichKey" data-pending={Enum.join(@state.pending, " ")}
        class="which-key mb-geom-panel">
        <c-which-key-title class="wk-title">
          <c-label>
            {Enum.join(@state.pending, " ")} —
            <c-metric class="wk-count" data-total={elem(@state.which_key, 0)}>
              {elem(@state.which_key, 0)} bindings
            </c-metric>
          </c-label>
          <c-hint class="wk-filter" aria-live="polite">Hold a modifier · / filters commands</c-hint>
        </c-which-key-title>
        <c-which-key-groups class="wk-groups">
          <%= for [label, modifiers, bindings] <- elem(@state.which_key, 1) do %>
            <section class="wk-group" data-modifiers={Enum.join(modifiers, " ")}>
              <h3 class="wk-group-title">{label}<c-metric>{length(bindings)}</c-metric></h3>
              <c-which-key-grid class="wk-grid">
                <c-which-key-item :for={[key, command] <- bindings} class="wk-item" data-command={String.downcase(command)}>
                  <c-action-key class="wk-key">{key}</c-action-key>
                  <c-label class="wk-cmd">{command}</c-label>
                </c-which-key-item>
              </c-which-key-grid>
            </section>
          <% end %>
          <c-empty class="wk-empty" hidden>No matching commands</c-empty>
        </c-which-key-groups>
      </c-which-key>
      <%= if @state.minibuffer do %>
        <c-modal :if={is_nil(@anchored_win)} class="mb-modal-layer">
          <.minibuffer_panel mb={@state.minibuffer} geom={mb_frame_geom(@state.minibuffer)} frame_path={frame_file_path(@state)} />
        </c-modal>
      <% else %>
        <%= if @state.transient && @state.transient[:groups] do %>
          <c-transient class={"mb-panel palette mb-geom-modal transient-panel #{if @state.transient[:detail], do: "with-rail"} #{if @state.transient[:layout] not in [nil, ""], do: "transient-layout-#{@state.transient.layout}"}"}>
            <c-header class="transient-head">
              <c-headline class="transient-title">{@state.transient.title}</c-headline>
              <c-hint :if={@state.transient[:subtitle] not in [nil, ""]} class="transient-subtitle">{@state.transient.subtitle}</c-hint>
              <c-text class="transient-head-spacer"></c-text>
              <c-chips :if={@state.transient[:chips] not in [nil, []]} class="transient-chips">
                <c-badge :for={chip <- @state.transient.chips} class={"transient-chip #{if chip.active, do: "active"}"}>{chip.label}</c-badge>
              </c-chips>
              <c-hint :if={@state.transient[:context] not in [nil, ""]} class="transient-context">{@state.transient.context}</c-hint>
            </c-header>
            <c-minibuffer-body class="transient-body">
              <c-list id="transient-groups" class="transient-groups" phx-hook="SelectionScroll">
                <c-group :for={column <- transient_columns(@state.transient)} class="transient-column">
                  <section :for={group <- Enum.filter(@state.transient.groups, &(&1.title in column))} class="transient-group">
                    <c-headline class="transient-group-title">{group.title}</c-headline>
                    <.dynamic_tag
                      :for={item <- group.items}
                      tag_name={if "action-button" in String.split(item.behavior), do: "button", else: "c-item"}
                      phx-click="transient_pick"
                      phx-value-i={item[:index]}
                      class={"transient-item #{if item.selected, do: "selected"} #{item.behavior}"}
                    >
                      <c-action-key class="transient-key">{item.key}</c-action-key>
                      <c-label class="transient-description">{item.description}</c-label>
                      <c-value :if={item.value != ""} class="transient-value">{item.value}</c-value>
                    </.dynamic_tag>
                  </section>
                </c-group>
              </c-list>
              <aside :if={@state.transient[:detail]} class="transient-rail">
                <c-headline class="transient-rail-title">{@state.transient.detail.title}</c-headline>
                <c-field :for={row <- @state.transient.detail.rows} class={"transient-rail-row #{row.tone}"}>
                  <c-label class="transient-rail-k">{row.k}</c-label>
                  <c-value class="transient-rail-v">{row.v}</c-value>
                </c-field>
                <c-hint :if={@state.transient.detail.note != ""} class="transient-rail-note">{@state.transient.detail.note}</c-hint>
              </aside>
            </c-minibuffer-body>
            <c-key-hints class="transient-help">
              <c-text
                :for={row <- @state.transient[:legend] || []}
                class="transient-legend"
                phx-click={if transient_legend_key(row.key), do: "key"}
                phx-value-k={transient_legend_key(row.key)}
              ><c-action-key class="transient-legend-key">{row.key}</c-action-key> {row.label}</c-text>
            </c-key-hints>
          </c-transient>
        <% else %>
        <% end %>
      <% end %>
      <.frame_app_menu menu={assigns[:app_menu]} />
    </c-frame>
    """
  end

  # The frame's header line. It carries only what stays: the wordmark, the
  # groups as tabs, and the frame's facts (global-mode-string). The frame
  # names its current group here, once; a window in that group does not
  # repeat it. A hairline holds the two halves apart. The message and the
  # key hints live in the echo area, so a message never moves a tab.
  defp frame_header_line(assigns) do
    ~M"""
    <c-framebar class="echo-bar">
      <c-action
        class={"ml-wordmark #{if assigns[:app_menu] && !assigns[:menu_open], do: "open"}"}
        title="compos menu"
        role="button"
        aria-haspopup="menu"
        aria-expanded={to_string(assigns[:app_menu] != nil)}
        phx-click="app_menu_toggle"
      >
        <img id="compos-logo" phx-hook="Logo" src={Compos.Ui.Logo.url(Map.get(@state, :chrome))} width="15" height="15" alt="" />compos
        <svg class="ml-wordmark-caret" viewBox="0 0 10 10" width="9" height="9" aria-hidden="true"><path d="M2 3.5L5 6.5L8 3.5" fill="none" stroke="currentColor" stroke-width="1.4" stroke-linecap="square" /></svg>
      </c-action>
      <c-action
        :if={@tabs.tabs != []}
        class={"ml-menu-title ml-group-name #{if @app_menu && @menu_open == "groups", do: "open"}"}
        title="the current group: every group, and a new one"
        role="button"
        aria-haspopup="menu"
        phx-click="menu_bar_open"
        phx-value-id="groups"
      >{(Enum.find(@tabs.tabs, & &1.current) || %{label: ""}).label}<svg class="ml-wordmark-caret" viewBox="0 0 10 10" width="9" height="9" aria-hidden="true"><path d="M2 3.5L5 6.5L8 3.5" fill="none" stroke="currentColor" stroke-width="1.4" stroke-linecap="square" /></svg></c-action>
      <c-text class="ml-divider"></c-text>
      <c-menubar :if={@menu_titles != []} class={"ml-menubar #{if @menu_armed, do: "armed"} #{if @menu_leading, do: "leading"}"} role="menubar">
        <c-action-key class="ml-menu-leader" title="SPC and a highlighted letter open that menu">SPC</c-action-key>
        <c-action
          :for={{id, label, key} <- @menu_titles}
          :if={id != "groups"}
          class={"ml-menu-title #{if @app_menu && @menu_open == id, do: "open"}"}
          role="menuitem"
          aria-haspopup="menu"
          phx-click="menu_bar_open"
          phx-value-id={id}
        ><%= case menu_title_split(label, key) do %><% {k, rest} -> %><c-action-key class="ml-menu-key">{k}</c-action-key>{rest}<% nil -> %><c-action-key :if={key != ""} class="ml-menu-key ml-menu-key-apart">{key}</c-action-key>{String.downcase(label)}<% end %></c-action>
      </c-menubar>
      <%!-- the groups as tabs show only while a walk steps through them --%>
      <c-tabs :if={@tabs.tabs != [] and chrome(@state, "tabs-walk", "") != ""} class="ml-tabs" data-walk={chrome(@state, "tabs-walk", "") != ""}>
        <c-tab
          :for={t <- @tabs.tabs}
          class={"ml-tab #{if t.current, do: "ml-tab-on"}"}
          title={"switch to #{t.label}"}
          phx-click="frame_tab"
          phx-value-id={t.id}
        ><%= if t.segs != [] do %><c-text :for={{c, x} <- t.segs} class={c}>{x}</c-text><% else %>{t.label}<% end %></c-tab>
        <c-tab
          :if={@tabs.more > 0}
          class="ml-tab ml-tab-more"
          title={chrome(@state, "tabs-more-title", "")}
          phx-click="frame_tab"
        >{@tabs.more} more</c-tab>
      </c-tabs>
      <c-text class="ml-rule"></c-text>
      <c-text :if={@state.modeline_extra not in ["", []]} class="ml-extra"><%= if is_binary(@state.modeline_extra) do %><c-text class="ml-attention">{@state.modeline_extra}</c-text><% else %><c-text :for={{c, t} <- @state.modeline_extra} class={c}>{t}</c-text><% end %></c-text>
      <c-action
        class={"ml-bell #{if chrome(@state, "notifications-unread", "") != "", do: "ml-bell-unread"}"}
        title="notifications (M-x notifications)"
        phx-click="notifications_bell"
      ><svg viewBox="0 0 16 16" width="13" height="13" aria-hidden="true"><path d="M8 1.5a4.5 4.5 0 0 0-4.5 4.5v3L2 11.5v.5h12v-.5L12.5 9V6A4.5 4.5 0 0 0 8 1.5zM6.5 13a1.5 1.5 0 0 0 3 0z" fill="currentColor"/></svg><c-metric :if={chrome(@state, "notifications-unread", "") != ""} class="ml-bell-count">{chrome(@state, "notifications-unread", "")}</c-metric></c-action>
    </c-framebar>
    """
  end

  # The dropdown menu anchored under the compos wordmark. Scheme decides the
  # sections, labels, checkmarks and actions (compos-menu.scm).
  defp frame_app_menu(%{menu: nil} = assigns), do: ~M""
  defp frame_app_menu(%{menu: []} = assigns), do: ~M""

  defp frame_app_menu(assigns) do
    ~M"""
    <c-menu-backdrop class="app-menu-backdrop" phx-click="app_menu_close"></c-menu-backdrop>
    <nav id="compos-app-menu" class="app-menu" role="menu" aria-label="compos menu" phx-hook="AppMenu">
      <.app_menu_list items={@menu} />
    </nav>
    """
  end

  defp app_menu_list(assigns) do
    ~M"""
    <%= for entry <- @items do %>
      <%= case entry do %>
        <% %{kind: :sep} -> %>
          <c-menu-sep class="app-menu-sep" role="separator"></c-menu-sep>
        <% %{kind: :note, label: label} -> %>
          <c-hint class="app-menu-note">{label}</c-hint>
        <% %{kind: :submenu, id: id, label: label, hint: hint, children: children} -> %>
          <c-menu-branch class="app-menu-branch" data-menu-id={id}>
            <button type="button" class="app-menu-parent" role="menuitem" aria-haspopup="menu">
              <c-text class="app-menu-check" aria-hidden="true"></c-text>
              <c-label class="app-menu-label">{label}</c-label>
              <c-hint :if={hint != ""} class="app-menu-hint">{hint}</c-hint>
              <svg class="app-menu-arrow" viewBox="0 0 10 10" width="9" height="9" aria-hidden="true"><path d="M3.5 2L6.5 5L3.5 8" fill="none" stroke="currentColor" stroke-width="1.4" stroke-linecap="square" /></svg>
            </button>
            <c-menu class="app-submenu" role="menu" aria-label={label}>
              <.app_menu_list items={children} />
            </c-menu>
          </c-menu-branch>
        <% %{kind: :item, id: id, label: label, key: key, checked: checked, hint: hint} -> %>
          <button
            type="button"
            class={"app-menu-item #{if checked, do: "checked"}"}
            role="menuitem"
            phx-click="app_menu_act"
            phx-value-id={id}
          >
            <c-text class="app-menu-check" aria-hidden="true">
              <svg :if={checked} viewBox="0 0 10 10" width="10" height="10"><path d="M1.8 5.2L4.1 7.5L8.2 2.5" fill="none" stroke="currentColor" stroke-width="1.6" stroke-linecap="square" /></svg>
            </c-text>
            <c-label class="app-menu-label">{label}</c-label>
            <c-hint :if={hint != ""} class="app-menu-hint">{hint}</c-hint>
            <c-action-key :if={key != ""} class="app-menu-key">{key}</c-action-key>
          </button>
      <% end %>
    <% end %>
    """
  end

  # The echo area is the frame's own bar: the message, what Scheme keeps
  # there (echo-status), a rule, then the keys that matter where you are
  # standing. It
  # sits under every window unless echo-area-position says top.
  defp frame_echo(assigns) do
    ~M"""
    <c-statusbar class="echo-area" role="status">
      <c-echo class="echo">{@state.echo}</c-echo>
      <c-text :for={{c, t} <- echo_status(@state)} class={c}>{t}</c-text>
      <c-text class="ml-rule"></c-text>
      <c-key-hints class="echo-hint">
        <%= for {k, v, cmd} <- echo_hints(@state) do %><%= if cmd do %><c-text class="ml-hint ml-link" role="link" title={cmd} phx-click="ui_cmd" phx-value-win={@state.active} phx-value-cmd={"echo:" <> cmd}><%= if v != "" do %><c-action-key>{k}</c-action-key><c-text class="ml-do">{v}</c-text><% else %>{k}<% end %></c-text><% else %><c-text class="ml-hint"><c-action-key>{k}</c-action-key><%= if v != "" do %><c-text class="ml-do">{v}</c-text><% end %></c-text><% end %><% end %>
      </c-key-hints>
    </c-statusbar>
    """
  end

  # The notices that pass in the corner, newest on top, as Scheme publishes
  # them (notifications.scm): (SEQ SOURCE TITLE BODY). They take no focus;
  # a click goes where the notice points. M-x notifications keeps the history.
  defp frame_notices(assigns) do
    ~M"""
    <%!-- Always drawn, empty when no notice shows: a box that comes and
         goes before the windows makes the patch move them, and a moved
         window loses every scroll in it. --%>
    <c-notices id="notices" class="notices" role="status" aria-live="polite"
      style={if notices(@state) == [], do: "display: none"}>
      <c-notice :for={{seq, source, title, body} <- notices(@state)} id={"notice-" <> seq}
        class={if notice_folded?(@state, seq), do: "notice folded", else: "notice"}
        phx-click={if notice_folded?(@state, seq), do: "notice_act", else: "notice_click"} phx-value-seq={seq} phx-value-n="fold">
        <c-label class="notice-source">{source}</c-label>
        <c-notice-controls class="notice-controls">
          <button type="button" class="notice-control notice-fold" phx-click="notice_act" phx-value-seq={seq} phx-value-n="fold"
            title={if notice_folded?(@state, seq), do: "Unfold", else: "Fold to one line"}
            aria-label={if notice_folded?(@state, seq), do: "Unfold", else: "Fold to one line"}
            aria-expanded={to_string(not notice_folded?(@state, seq))}>{if notice_folded?(@state, seq), do: "+", else: "−"}</button>
          <button type="button" class="notice-control notice-hide" phx-click="notice_act" phx-value-seq={seq} phx-value-n="hide"
            title="Hide; the bell keeps it" aria-label="Hide; the bell keeps it">×</button>
        </c-notice-controls>
        <c-headline class="notice-title">{title}</c-headline>
        <c-message-body :if={body != ""} class="notice-body">{body}</c-message-body>
        <c-notice-actions :if={notice_actions(@state, seq) != []} class="notice-actions">
          <button :for={{label, n} <- Enum.with_index(notice_actions(@state, seq))} type="button" class="notice-action"
            phx-click="notice_act" phx-value-seq={seq} phx-value-n={n}>{label}</button>
        </c-notice-actions>
      </c-notice>
    </c-notices>
    """
  end

  # folded to its title line; CSS hides the rest
  defp notice_folded?(state, seq), do: seq in chrome(state, "notice-folded")

  # the buttons of the notice SEQ: its row of the (SEQ LABEL ...) rows
  defp notice_actions(state, seq) do
    Enum.find_value(chrome(state, "notice-actions"), [], fn
      [^seq | labels] -> Enum.filter(labels, &is_binary/1)
      _ -> nil
    end)
  end

  defp notices(state) do
    for [seq, source, title, body] <- chrome(state, "notifications"),
        Enum.all?([seq, source, title, body], &is_binary/1),
        do: {seq, source, title, body}
  end

  # The keys show-keys-mode casts for people who watch (show-keys.scm):
  # (TEXT COUNT) rows Scheme labelled, newest last, then the prefix still
  # pending, which runs no command yet. show-keys.scm ships the CSS.
  defp frame_keycast(assigns) do
    ~M"""
    <%!-- Always drawn, hidden when empty, for the reason the notices are. --%>
    <c-keycast id="keycast" class="keycast" aria-hidden="true"
      style={if chrome(@state, "show-keys") == [] and !keycast_pending(@state), do: "display: none"}>
      <c-keycast-entry :for={[keys, count] <- chrome(@state, "show-keys")} class="keycast-entry">
        <c-action-key class="keycast-keys">{keys}</c-action-key>
        <c-metric :if={count != ""} class="keycast-count">{count}</c-metric>
      </c-keycast-entry>
      <c-keycast-entry :if={keycast_pending(@state)} class="keycast-entry keycast-pending">
        <c-action-key class="keycast-keys">{keycast_pending(@state)}</c-action-key>
      </c-keycast-entry>
    </c-keycast>
    """
  end

  # The label show-keys.scm made for this frame's pending prefix, or nil:
  # the chrome value is (SEQ LABEL), drawn only while the prefix is still SEQ.
  defp keycast_pending(%{pending: [_ | _] = pending} = state) do
    case chrome(state, "show-keys-pending") do
      [seq, label] -> if seq == Enum.join(pending, " "), do: label
      _ -> nil
    end
  end

  defp keycast_pending(_state), do: nil

  # The echo area's key hints, as Scheme publishes them (echo-key-hints in
  # appearance.scm): (KEY VERB [COMMAND]). An empty verb draws the key alone;
  # a hint with a COMMAND is a link that runs it.
  defp echo_hints(state) do
    for h <- chrome(state, "echo-hints"), hint <- [echo_hint(h)], hint != nil, do: hint
  end

  defp echo_hint([k, v]) when is_binary(k) and is_binary(v), do: {k, v, nil}
  defp echo_hint([k, v, c]) when is_binary(k) and is_binary(v) and is_binary(c), do: {k, v, c}
  defp echo_hint(_), do: nil

  # What Scheme keeps on the echo area while it is true, such as the chats
  # that need you: (CLASS TEXT) pairs, between the message and the keys.
  defp echo_status(state) do
    for [c, t] <- chrome(state, "echo-status"), is_binary(c), is_binary(t), do: {c, t}
  end

  # The Cmd keys a keymap binds (cmd-keys in editor.scm): app.js sends
  # these chords to the editor, and leaves every other Cmd chord to the browser.
  defp cmd_keys(state) do
    state |> chrome("cmd-keys") |> Enum.filter(&is_binary/1) |> Enum.join(" ")
  end

  # The last fullscreen request (toggle-frame-fullscreen in vscode.scm):
  # fullscreen.js toggles fullscreen when it changes.
  defp fullscreen_request(state) do
    case chrome(state, "fullscreen", "") do
      request when is_binary(request) -> request
      _ -> ""
    end
  end

  # a title reads in lower case, its first letter the key that opens it
  # after SPC: {"f", "ile"}. nil when the label does not start with KEY.
  defp menu_title_split(label, key) do
    low = String.downcase(label)

    if key != "" and String.starts_with?(low, key),
      do: {key, String.slice(low, String.length(key)..-1//1)},
      else: nil
  end

  defp chrome(state, key, default \\ []),
    do: Map.get(Map.get(state, :chrome) || %{}, key, default)

  # The groups the frame modeline offers as tabs. Scheme decides which
  # ones and how many, and this asks again only when the frame's group,
  # the buffer order or a walk of the tabs moved: nothing per keystroke.
  defp frame_tabs(socket, state) do
    walk = chrome(state, "tabs-walk", "")
    key = {state.frame_group, Compos.Core.Recent.groups(), walk, chrome(state, "groups-gen", 0)}

    if walk == "" and key == socket.assigns[:tabs_key] do
      {socket.assigns[:tabs] || @no_tabs, key}
    else
      {fetch_tabs(socket.assigns[:frame]), key}
    end
  end

  defp fetch_tabs(nil), do: @no_tabs

  defp fetch_tabs(fid) do
    case Input.run(fid, fn -> Compos.Core.Session.call_named("frame-tabs", []) end) do
      {:ok, [rows, more]} when is_list(rows) ->
        %{
          tabs:
            for [id, label, current | rest] <- rows do
              %{
                id: to_string(id),
                label: to_string(label),
                current: current == true,
                # the rendered name, from the same grammar the modeline uses
                segs: ml_segs(%{modeline_name_segments: List.first(rest)})
              }
            end,
          more: if(is_number(more), do: trunc(more), else: 0)
        }

      _ ->
        @no_tabs
    end
  rescue
    _ -> @no_tabs
  end

  # The buffer of the selected window: the menu bar's last menu is its mode's.
  defp active_buffer(%{tree: tree, active: active}) do
    case Enum.find(leaves(tree), &(&1.id == active)) do
      %{buffer: buf} when is_binary(buf) -> buf
      _ -> nil
    end
  end

  defp active_buffer(_), do: nil

  # The menu bar's titles, asked again only when the selected buffer or the
  # menu-bar setting changed: nothing per keystroke.
  defp frame_menu_titles(socket, state) do
    on = chrome(state, "menu-bar", "")
    buf = active_buffer(state)
    key = {on, buf}

    cond do
      on == "" -> {[], key}
      key == socket.assigns[:menu_titles_key] -> {socket.assigns[:menu_titles] || [], key}
      true -> {fetch_menu_titles(socket.assigns[:frame], buf), key}
    end
  end

  defp fetch_menu_titles(nil, _buf), do: []

  defp fetch_menu_titles(fid, buf) do
    case Input.run(fid, fn -> Compos.Core.Session.call_named("menu-bar-titles", [buf]) end) do
      {:ok, rows} when is_list(rows) ->
        for [id, label, key] <- rows, do: {to_string(id), to_string(label), to_string(key)}

      _ ->
        []
    end
  rescue
    _ -> []
  end

  # A command (menu-bar-open!, SPC f) asks for a menu through the frame's
  # chrome: "ID STAMP". A new stamp opens the menu ID. The first draw only
  # notes the stamp, so a reloaded page does not open an old request.
  defp menu_bar_request(socket, state) do
    req = chrome(state, "menu-bar-open", "")
    seen = Map.get(socket.assigns, :menu_bar_req, :unset)

    cond do
      seen == :unset or req == seen or req == "" ->
        assign(socket, menu_bar_req: req)

      true ->
        id = req |> String.split(" ") |> hd()
        menu = fetch_menu_bar_menu(socket.assigns[:frame], id, active_buffer(state))
        assign(socket, menu_bar_req: req, app_menu: menu, menu_open: menu && id)
    end
  end

  # Where SPC leads the menu bar (a list, a chat in its window state) the
  # bar is armed: lit, its keys in the action style. Elsewhere it is muted.
  # Scheme answers once per active buffer and per menu-bar-state stamp, so
  # a typed key costs nothing. SPC pending lights the leader key itself.
  defp menu_bar_leading(socket, state) do
    buf = active_buffer(state)
    key = {buf, chrome(state, "menu-bar-state", "")}

    armed =
      if key == socket.assigns[:menu_armed_key] do
        socket.assigns[:menu_armed] || false
      else
        socket.assigns[:frame] != nil and
          match?(
            {:ok, true},
            Input.run(socket.assigns[:frame], fn ->
              Compos.Core.Session.call_named("menu-bar-leader?", [buf])
            end)
          )
      end

    assign(socket,
      menu_armed: armed,
      menu_armed_key: key,
      menu_leading: armed and Map.get(state, :pending, []) == ["SPC"]
    )
  rescue
    _ -> assign(socket, menu_armed: false, menu_leading: false)
  end

  # In the desktop shell the menu bar is the system menu bar. The system
  # menu cannot ask for its items when it opens, so the page gets the whole
  # tree again when the selected buffer or the groups change.
  defp native_menu(socket, state) do
    key = {active_buffer(state), socket.assigns[:tabs_key]}

    cond do
      not Map.get(socket.assigns, :native_shell, false) -> socket
      key == Map.get(socket.assigns, :native_menu_key) -> socket
      true ->
        socket
        |> assign(native_menu_key: key)
        |> push_event("native-menu", %{menus: fetch_menu_tree(socket.assigns[:frame], elem(key, 0))})
    end
  end

  defp fetch_menu_tree(nil, _buf), do: []

  defp fetch_menu_tree(fid, buf) do
    case Input.run(fid, fn -> Compos.Core.Session.call_named("menu-bar-tree", [buf]) end) do
      {:ok, rows} when is_list(rows) ->
        for [id, label, items] <- rows,
            do: %{id: to_string(id), label: to_string(label), items: parse_menu_items(items)}

      _ ->
        []
    end
  rescue
    _ -> []
  end

  defp fetch_menu_bar_menu(nil, _id, _buf), do: nil

  defp fetch_menu_bar_menu(fid, id, buf) do
    case Input.run(fid, fn -> Compos.Core.Session.call_named("menu-bar-menu", [id, buf]) end) do
      {:ok, rows} when is_list(rows) -> parse_menu_items(rows)
      _ -> nil
    end
  rescue
    _ -> nil
  end

  defp fetch_app_menu(nil), do: nil

  defp fetch_app_menu(fid) do
    case Input.run(fid, fn -> Compos.Core.Session.call_named("compos-menu-items", []) end) do
      {:ok, rows} when is_list(rows) -> parse_menu_items(rows)
      _ -> nil
    end
  rescue
    _ -> nil
  end

  defp parse_menu_items(rows) when is_list(rows) do
    Enum.flat_map(rows, fn
      ["sep"] ->
        [%{kind: :sep}]

      ["note", label] ->
        [%{kind: :note, label: to_string(label)}]

      ["submenu", id, label, hint, children] when is_list(children) ->
        [%{
          kind: :submenu,
          id: to_string(id),
          label: to_string(label),
          hint: to_string(hint || ""),
          children: parse_menu_items(children)
        }]

      ["item", id, label, key, checked, hint] ->
        [%{
          kind: :item,
          id: to_string(id),
          label: to_string(label),
          key: to_string(key || ""),
          checked: checked == true,
          hint: to_string(hint || "")
        }]

      _ ->
        []
    end)
  end

  defp parse_menu_items(_), do: []

  defp workspace_port(url) do
    case URI.parse(url) do
      %URI{port: port} when is_integer(port) -> port
      _ -> "?"
    end
  end

  defp frame_group_style(state),
    do: if(c = valid_accent(Map.get(state, :frame_group_color)), do: "--frame-group-color: #{c}")

  defp instance_identity do
    %{
      name: Application.get_env(:compos_core, :name, "compos"),
      accent: valid_accent(Application.get_env(:compos_core, :accent))
    }
  end

  # a CSS color only as #RRGGBB: anything else never enters a style
  defp valid_accent(color) when is_binary(color) do
    if Regex.match?(~r/^#[0-9a-fA-F]{6}$/, color), do: color, else: nil
  end

  defp valid_accent(_color), do: nil

  defp instance_style(nil), do: nil
  defp instance_style(color), do: "--instance-accent: #{color}"

  defp instance_class(base, nil), do: base
  defp instance_class(base, _color), do: base <> " instance-identified"

  defp root_style(state, accent) do
    [frame_group_style(state), instance_style(accent)]
    |> Enum.reject(&is_nil/1)
    |> Enum.join("; ")
  end

  defp window_style(node) do
    group_style =
      if c = valid_accent(Map.get(node, :group_color)), do: "--buffer-group-color: #{c}"

    # the window's buffer count, for the header line to show beside the
    # title (modeline.scm reads it); a lone buffer says nothing
    stack_style =
      case Map.get(node, :stack) do
        n when is_integer(n) and n > 1 -> "--win-stack: \"#{n}\""
        _ -> nil
      end

    [Map.get(node, :window_style), group_style, stack_style]
    |> Enum.filter(&(is_binary(&1) and &1 != ""))
    |> Enum.join("; ")
  end

  defp symbol_fact(candidate, key), do: Map.get(Map.new(Map.get(candidate, :facts, [])), key, "")

  defp symbol_attrs(candidate), do: Enum.filter(Map.get(candidate, :facts, []), fn {key, _} -> key in ~w(name kind source line) end)

  defp candidate_face_class(%{face: face}) when is_binary(face) do
    if Regex.match?(~r/^[a-zA-Z0-9_-]+$/, face), do: "f-#{face}", else: ""
  end

  defp candidate_face_class(_candidate), do: ""

  # cursor sits at the minibuffer's point (it's a real buffer): split the
  # input into before-point, the grapheme under the cursor, and the rest
  defp mb_split(mb), do: LiveShared.mb_split(mb, "\u00A0")

  # Keep the DOM geometry in lockstep with Editor.render_minibuffer/2.  The
  # renderer includes `geometry` so a LiveView patch does not have to infer a
  # panel shape from a presentation style; the style fallback keeps an older
  # daemon and a freshly recompiled UI compatible during development.
  # The three shapes are minibuffer, panel and modal. "popup" is the name
  # panel used to wear; it is still accepted here so an older daemon and a
  # freshly recompiled UI agree during development. A popup buffer
  # (popper.scm) is an ordinary window and shares no name with it.
  defp mb_geom(%{geometry: geometry}) when geometry in ["minibuffer", "panel", "modal", "window"],
    do: geometry

  defp mb_geom(%{geometry: "popup"}), do: "panel"

  defp mb_geom(mb) do
    case Map.get(mb, :style) do
      style when style in ["palette", "modal"] -> "modal"
      style when style in ["panel", "popup"] -> "panel"
      "minibuffer" -> "minibuffer"
      _ -> if is_integer(Map.get(mb, :anchor)), do: "window", else: "minibuffer"
    end
  end

  defp mb_frame_geom(mb) do
    case mb_geom(mb) do
      "window" -> "minibuffer"
      other -> other
    end
  end

  defp mb_panel_class_for("modal"), do: "mb-panel palette mb-geom-modal"
  defp mb_panel_class_for("panel"), do: "mb-panel mb-geom-panel"
  defp mb_panel_class_for("window"), do: "mb-panel mb-geom-window"
  defp mb_panel_class_for(_), do: "mb-panel mb-geom-minibuffer"

  defp mb_anchor_window(%{minibuffer: %{anchor: win} = mb, tree: tree}) when is_integer(win) do
    if mb_geom(mb) == "window" and tree_has_window?(tree, win), do: win, else: nil
  end

  defp mb_anchor_window(_), do: nil

  defp tree_has_window?(%{type: :leaf, id: id}, win), do: id == win

  defp tree_has_window?(%{type: :split, children: [a, b]}, win),
    do: tree_has_window?(a, win) or tree_has_window?(b, win)

  defp tree_has_window?(_, _), do: false

  defp window_minibuffer({id, mb}, id), do: mb
  defp window_minibuffer(_, _), do: nil

  defp minibuffer_panel(assigns) do
    mb = assigns.mb
    geom = assigns.geom
    tabs = Map.get(mb, :tabs, [])
    legend = Map.get(mb, :legend, [])
    cands = Map.get(mb, :candidates, [])
    style = Map.get(mb, :style)
    completing = Map.get(mb, :completing, false)

    show_label_row? =
      geom != "modal" and
        (geom != "window" or tabs != [] or legend != [] or cands != [] or completing or
           style == "question")

    show_body? =
      cands != [] or (geom == "modal" and (mb_rail(mb) != nil or mb_preview(mb) != nil)) or
        geom != "window"

    assigns =
      assign(assigns,
        tabs: tabs,
        legend: legend,
        cands: cands,
        show_label_row?: show_label_row?,
        show_body?: show_body?,
        panel_class: mb_panel_class_for(geom)
      )

    ~M"""
    <c-minibuffer
      class={@panel_class}
      role="dialog"
      aria-modal="true"
      aria-label={String.trim_trailing(@mb.prompt, ": ")}
    >
      <%= if @geom == "modal" do %>
        <c-minibuffer-head id="mb-head" class="mb-head" phx-hook="MbHtml" data-event="mb_tab">
          <c-headline :if={@tabs == []} class="mb-head-title">{String.trim_trailing(@mb.prompt, ": ")}</c-headline>
          <%= if @tabs != [] do %>{Phoenix.HTML.raw(Map.get(@mb, :tabs_html) || "")}<% end %>
          <c-text class="mb-head-spacer"></c-text>
          <c-key-hints class="mb-head-legend">
            <c-text :if={@tabs != []} class="transient-legend"><c-action-key class="transient-legend-key">← →</c-action-key> tab</c-text>
            <c-text :for={row <- palette_legend(@mb)} class="transient-legend"><c-action-key class="transient-legend-key">{row.key}</c-action-key> {row.label}</c-text>
          </c-key-hints>
        </c-minibuffer-head>
      <% else %>
        <c-minibuffer-head :if={@show_label_row?} id="mb-label-row" class="mb-label-row" phx-hook="MbHtml" data-event="mb_tab">
          <%= case {@tabs, @legend} do %>
            <% {[_ | _], _} -> %>
              {Phoenix.HTML.raw(Map.get(@mb, :tabs_html) || "")}
              <c-key-hints class="mb-tabs-hint"><c-action-key class="transient-legend-key">← →</c-action-key> tab</c-key-hints>
            <% {_, [_ | _]} -> %>
              <c-text :for={row <- @legend} class="transient-legend"><c-action-key class="transient-legend-key">{row.key}</c-action-key> {row.label}</c-text>
            <% _ -> %>
              {label_row(@mb)}
          <% end %>
        </c-minibuffer-head>
      <% end %>
      <c-preview
        :if={Map.get(@mb, :html)}
        id="mb-html"
        class="mb-html"
        phx-hook="MbHtml"
        data-selected={mb_selected_label(@mb)}
      >{Phoenix.HTML.raw(@mb.html)}</c-preview>
      <c-minibuffer-body :if={@show_body?} class={"mb-body #{if mb_rail_focused?(@mb), do: "rail-focus"}"}>
        <.dynamic_tag tag_name={if Enum.any?(@cands, &(Map.get(&1, :kind) == "symbol")), do: "symbol-list", else: "c-completions"} aria-label={@mb.prompt} id="mb-cands" class="mb-cands" phx-hook="SelectionScroll" style={"--mb-label-w: #{@mb.label_width}ch"}>
          <%= for c <- @cands do %>
            <%= if Map.get(c, :kind) == "separator" do %>
              <c-minibuffer-sep class="mb-sep"><c-label class="mb-sep-label">{c.label}</c-label></c-minibuffer-sep>
            <% else %>
              <.dynamic_tag tag_name={if Map.get(c, :kind) == "symbol", do: "symbol-entry", else: "c-completion"}
                {[{"selected", to_string(c.selected)}]} class={"mb-cand #{if c.selected, do: "selected"}"}
                phx-click="mb_pick" phx-value-label={c.label}
                {if Map.get(c, :kind) == "symbol", do: symbol_attrs(c), else: []}>
                <%= if Map.get(c, :kind) == "symbol" do %>
                  <symbol-name class={"mb-label #{candidate_face_class(c)}"}>{c.label}</symbol-name>
                  <c-hint class="mb-hint"><symbol-kind>{symbol_fact(c, "kind")}</symbol-kind> · <symbol-location source={symbol_fact(c, "source")} line={symbol_fact(c, "line")}>L{symbol_fact(c, "line")}</symbol-location><%= if symbol_fact(c, "doc") != "" do %> — {symbol_fact(c, "doc")}<% end %></c-hint>
                <% else %>
                  <c-label class={"mb-label #{candidate_face_class(c)}"}>{c.label}</c-label>
                  <c-hint class="mb-hint">{c.hint}</c-hint>
                <% end %>
              </.dynamic_tag>
            <% end %>
          <% end %>
        </.dynamic_tag>
        <c-minibuffer-rail
          :if={@geom == "modal" && mb_rail(@mb)}
          id="mb-rail"
          class={"mb-preview mb-rail #{if mb_rail_focused?(@mb), do: "focused"}"}
          phx-hook="SelectionScroll"
        >
          <%= with rail <- mb_rail(@mb) do %>
            <c-headline class="mb-preview-title">{Map.get(rail, :title) || "buffers"}</c-headline>
            <c-item :for={row <- rail.rows} class={"mb-rail-row #{if row.selected, do: "selected"}"}>
              <c-label class="mb-rail-name">{row.label}</c-label>
              <c-hint class="mb-rail-hint">{row.hint}</c-hint>
            </c-item>
          <% end %>
        </c-minibuffer-rail>
        <c-minibuffer-preview
          :if={@geom == "modal" && !mb_rail(@mb) && mb_preview(@mb)}
          class="mb-preview"
        >
          <%= with p <- mb_preview(@mb) do %>
            <c-headline class="mb-preview-title">{p.title}</c-headline>
            <c-field :for={{k, v} <- p.facts} class="mb-preview-fact">
              <c-label class="mb-preview-k">{k}</c-label>
              <c-value class="mb-preview-v">{v}</c-value>
            </c-field>
            <c-hint :if={p.note != ""} class="mb-preview-note">{p.note}</c-hint>
          <% end %>
        </c-minibuffer-preview>
      </c-minibuffer-body>
      <c-minibuffer-input class={"mb-input-row #{if Map.get(@mb, :prompt_sel), do: "selected"}"}>
        <c-prompt class="prompt">{@mb.prompt}</c-prompt>
        <c-input class="mb-input"><%= with {pre, cur, post} <- mb_split(@mb) do %>{pre}<c-cursor class="cursor">{cur}</c-cursor>{post}<% end %></c-input>
        <c-text class="mb-spacer"></c-text>
        <c-field :if={@frame_path} name="path" class="ml-frame-path" title={@frame_path}>{@frame_path}</c-field>
        <c-metric class="mb-count">{count_text(@mb)}</c-metric>
      </c-minibuffer-input>
    </c-minibuffer>
    """
  end

  # A question is not a completion prompt. It takes one key, so it says
  # which keys answer it, and it counts nothing.
  defp label_row(%{style: "question"} = mb),
    do: "#{String.trim_trailing(mb.prompt, " ")} · y answers yes · n answers no · C-g quits"

  # a filter narrows the list behind it; the list itself shows the count,
  # so the prompt says what the keys do and nothing more. A prompt that
  # wrote its own legend says that instead — see the label row.
  defp label_row(%{style: "filter"} = mb),
    do:
      "#{String.trim_trailing(mb.prompt, ": ")} · type to narrow · DEL widens · " <>
        "empty removes it · RET / C-g close · \\ removes filter"

  defp label_row(mb),
    do:
      "#{String.trim_trailing(mb.prompt, ": ")} · TAB completes · RET accepts · " <>
        "C-n/C-p selects · C-c C-o collects · C-g quits"

  defp count_text(%{style: "question"}), do: ""
  defp count_text(%{style: "filter", geometry: "window"}), do: "RET · \\ clear · C-g"
  defp count_text(%{style: "filter"}), do: ""

  defp count_text(%{total: total, sel: sel, completing: completing} = mb) do
    cond do
      # the prompt holds the selection: RET opens this directory
      total > 0 and Map.get(mb, :prompt_sel) -> "#{total} · RET opens dir"
      total > 0 -> "#{sel + 1}/#{total}"
      completing -> "TAB completes"
      mb_geom(mb) == "window" -> "RET · C-g"
      true -> "no match"
    end
  end

  # the columns Scheme decided for a transient; an older menu has none, so
  # every group stands alone
  defp transient_columns(%{columns: [_ | _] = cols}), do: cols
  defp transient_columns(%{groups: groups}), do: Enum.map(groups, &[&1.title])

  # first dispatchable key token in a legend entry ("ESC C-g" -> "ESC");
  # nil for directional hints such as "↑↓"
  defp transient_legend_key(key) when is_binary(key) do
    case String.split(key, " ", trim: true) do
      [first | _] ->
        if String.contains?(first, ["↑", "↓", "←", "→"]), do: nil, else: first

      _ ->
        nil
    end
  end

  defp transient_legend_key(_), do: nil

  # the palette's head row legend: the prompt's own, else the completion keys
  defp palette_legend(%{legend: [_ | _] = rows}), do: rows

  defp palette_legend(_mb) do
    [
      %{key: "TAB", label: "complete"},
      %{key: "RET", label: "accept"},
      %{key: "C-c C-o", label: "collect"},
      %{key: "C-g", label: "quit"}
    ]
  end

  # the label of the row the highlight is on, so the prompt's own HTML can
  # mark the element that stands for it
  defp mb_selected_label(mb) do
    Enum.find_value(mb.candidates, "", fn c -> if c.selected, do: c.label end)
  end

  # The rail as a list: the prompt wrote the rows, so the view only says
  # which one is on. A prompt without a rail gets the facts panel instead.
  defp mb_rail(mb), do: Map.get(mb, :rail)

  defp mb_rail_focused?(mb) do
    case Map.get(mb, :rail) do
      %{focused: true} -> true
      _ -> false
    end
  end

  # The palette's right-hand rail: facts about the highlighted row. A row
  # brings its own facts (the prompt wrote them); a row without any shows
  # its hint. The note under the facts is the prompt's, or nothing.
  defp mb_preview(mb) do
    note = Map.get(mb, :note) || ""

    case Enum.find(mb.candidates, &Map.get(&1, :selected)) do
      nil ->
        nil

      # a row that wrote its own facts says them as they are: a group
      # card writes the whole group, and the rail is where it fits
      %{facts: [_ | _] = facts} = c ->
        %{title: c.label, facts: facts, note: note}

      %{kind: "container"} = c ->
        chips = Map.get(c, :chips, [])

        %{
          title: c.label,
          facts:
            [{"kind", "group"}, {"holds", c.hint |> String.split("·") |> hd() |> String.trim()}] ++
              if(chips == [], do: [], else: [{"members", Enum.join(chips, " · ")}]),
          note: note
        }

      %{facts: [_ | _] = facts} = c ->
        %{title: c.label, facts: facts, note: note}

      c ->
        fields = String.split(c.hint, ~r/\s{2,}/, trim: true)

        %{
          title: c.label,
          facts:
            case fields do
              [] -> []
              [one] -> [{"about", one}]
              many -> Enum.with_index(many, fn f, i -> {if(i == 0, do: "about", else: ""), f} end)
            end,
          note: note
        }
    end
  end

  # The panes as window-motion.js sees them: the shape of the tree and
  # the buffer of each window. A change in this string is a change the
  # user sees move. A float (a preview card, a popup) is not a pane. A prompt
  # previews its rows in a window, and a preview does not move: the
  # attribute is absent while a minibuffer is open, and a window that a
  # list previews in (highlighted) has no buffer here.
  defp motion_panes(%{minibuffer: mb}) when mb != nil, do: nil

  defp motion_panes(%{tree: tree}) do
    {shape, panes} = motion_shape(tree)
    Jason.encode!(%{shape: shape, panes: panes})
  end

  defp motion_panes(_), do: nil

  defp motion_shape(%{type: :split, children: [a, b]} = node) do
    cond do
      motion_float?(a) ->
        motion_shape(b)

      motion_float?(b) ->
        motion_shape(a)

      true ->
        {sa, pa} = motion_shape(a)
        {sb, pb} = motion_shape(b)
        ratio = round((Map.get(node, :ratio) || 0.5) * 1000)
        {"#{node.dir}#{ratio}(#{sa},#{sb})", pa ++ pb}
    end
  end

  defp motion_shape(%{type: :leaf} = node) do
    buffer = if Map.get(node, :highlighted, false), do: "", else: node.buffer
    {to_string(node.id), [[to_string(node.id), buffer]]}
  end

  defp motion_shape(_), do: {"", []}

  defp motion_float?(%{type: :leaf} = node) do
    class = Map.get(node, :window_class) || ""
    String.contains?(class, "popup")
  end

  defp motion_float?(_), do: false

  defp tree(%{node: %{type: :split}} = assigns) do
    [first, second] = assigns.node.children

    assigns =
      assign(assigns,
        ratio: Map.get(assigns.node, :ratio, 0.5),
        first: first,
        second: second,
        can_resize: assigns.node.dir == :h and not motion_float?(first) and not motion_float?(second)
      )

    ~M"""
    <c-split class={"split #{@node.dir}"}>
      <c-pane class="split-child" style={"flex: #{@ratio} 1 0%"}>
        <.tree node={@first} active={@active} completion={@completion} window_mb={@window_mb} />
      </c-pane>
      <c-pane class="split-child" style={"flex: #{1.0 - @ratio} 1 0%"}>
        <c-split-handle :if={@can_resize} class="split-handle" data-split-handle="h" aria-hidden="true"></c-split-handle>
        <.tree node={@second} active={@active} completion={@completion} window_mb={@window_mb} />
      </c-pane>
    </c-split>
    """
  end

  # A window is a stateful component so that a window nobody touched
  # costs nothing: the component's assign skips a value equal to the one
  # it holds, and a component with no changed assign renders nothing and
  # ships a skip placeholder. Without this, one keystroke in one window
  # re-sent every line of every other window, because the parent handed
  # each window a new node map on every render. The component id is the
  # id of the window's own div.
  defp tree(%{node: %{type: :leaf}} = assigns) do
    ~M"""
    <.live_component
      module={Compos.Ui.Window}
      id={"win-#{@node.id}"}
      node={@node}
      active={@active}
      completion={window_completion(@node, @active, @completion)}
      minibuffer={window_minibuffer(@window_mb, @node.id)}
    />
    """
  end

  def window_dom_id(id), do: "win-#{id}"

  @doc """
  One window: its header, dashboard, body, and modeline.

  `Compos.Ui.Window` renders this. It stays here because the helpers it
  calls (`blk`, `seg`, the modeline pieces) live here.
  """
  def window(assigns) do
    assigns =
      assign(assigns,
        lines: assigns.node.lines,
        line: assigns.node.line,
        col: assigns.node.col,
        # the file the window shows, and whether it refuses typing. The
        # client renders neither yet; /raw previews and the modeline will.
        path: assigns.node.path,
        read_only: assigns.node.read_only,
        dismissible?: Map.get(assigns.node, :dismissible, false),
        # the state the mode line draws, normalised: (KEY VALUE TONE RANK)
        facts: ml_facts(assigns.node),
        active?: assigns.node.id == assigns.active,
        plain_buf?: plain_text_buf?(assigns.node)
      )

    ~M"""
    <c-window
      id={window_dom_id(@node.id)}
      class={"window #{if Map.get(@node, :highlighted, false), do: "preview-highlight"} #{if @active?, do: "active", else: "inactive"} #{if @dismissible?, do: "dismissible"} #{if @node.selected, do: "buffer-selected"} #{if !@node.line_numbers, do: "no-nums"} #{@node.window_class}"}
      style={window_style(@node)}
      active={to_string(@active?)}
      buffer={@node.buffer}
      data-win-id={@node.id}
      data-buffer={@node.buffer}
      data-path={@path}
      data-read-only={to_string(@read_only)}
      data-editing={to_string(Map.get(@node, :editing, false))}
      data-arrow-keys={to_string(Map.get(@node, :arrow_keys, false))}
    >
      <c-window-flash :if={Map.get(@node, :flash)} id={"window-flash-#{@node.id}-#{@node.flash.nonce}"}
        class="window-flash" aria-hidden="true">
        <c-card class="window-flash-card">
          <c-headline class="window-flash-title">{@node.flash.title}</c-headline>
          <c-hint :if={@node.flash.summary != ""} class="window-flash-summary">{@node.flash.summary}</c-hint>
          <c-status class={"window-flash-state #{@node.flash.state |> String.split(" ") |> hd()}"}>{String.replace(@node.flash.state, "-", " ")}</c-status>
        </c-card>
      </c-window-flash>
      <%!-- Dismissal is one key and it costs no row. The q rides the top
             right corner of the window, on the empty end of whatever headline
             the buffer draws for itself. Nobody needs the word Back. --%>
      <button :if={@dismissible?} type="button" class="dismiss-action" phx-click="ui_cmd"
        phx-value-win={@node.id} phx-value-cmd="dismiss-buffer"
        aria-label="Dismiss child or go back (q)"><kbd>q</kbd></button>
      <c-headerline :if={@node.header_line} class="buffer-header">{@node.header_line}</c-headerline>
      <c-dashboard :if={@node.dash || @node.dashboard_line_blocks} class="dash-top">
        <%!-- The window's header line: identity. Scheme builds every block
               (dashboard-line-blocks): the group pin, the title, the open
               change, the cua/focus tag and the one switcher. data-pin marks
               a window whose buffer is in a group other than the frame's;
               only then does the pin show. --%>
        <c-headerline
          :if={@node.dashboard_line_blocks}
          class="dash-persistent"
          title="open dashboard"
          data-pin={Map.get(@node, :pin)}
          phx-click="ui_cmd"
          phx-value-win={@node.id}
          phx-value-cmd="modeline-expand"
        >
          <.blk :for={b <- @node.dashboard_line_blocks || []} b={block_view(b)} line={-1} win={@node.id} />
        </c-headerline>
        <c-toolbar :if={@node.dash} class="dash-live">
          <c-position>L{@line}:C{@col}</c-position>
          <c-metric>point {@node.point}</c-metric>
          <c-metric>{ml_bytes(Map.get(@node, :size) || @node.text)}</c-metric>
          <c-metric>{pct(@node)}</c-metric>
          <c-status :if={@node.modified} class="dash-live-mod">modified</c-status>
        </c-toolbar>
        <%!-- The modes card is the dashboard's own, built in Scheme beside
               the group, tools and llm cards. A second one drawn here said
               the same thing twice. --%>
        <%= case @node.dash do %>
          <% [head | cards] -> %>
            <.blk b={block_view(head)} line={0} win={@node.id} />
            <c-list class="dash-grid">
              <.blk :for={b <- Enum.map(cards, &block_view/1)} b={b} line={0} win={@node.id} />
            </c-list>
          <% _ -> %>
        <% end %>
      </c-dashboard>
      <%= if @node.render_mode == "terminal" do %>
        <c-terminal
          class="terminal-view"
          id={"terminal-#{@node.id}-#{@node.buffer}"}
          phx-hook="Terminal"
          phx-update="ignore"
          data-buffer={@node.buffer}
          data-win={@node.id}
          data-scroll={scroll_request(@node)}
        ></c-terminal>
      <% else %>
      <%= if @node.render_mode == "blocks" and Map.has_key?(@node, :blk) do %>
        <%!-- a c-buffer root is a static tag: a dynamic tag re-sends its
             own markup on every render --%>
        <c-buffer :if={@node.blk_root.tag == "c-buffer"} class={"blocks-view #{@node.blk_root.class}"} style={@node.style} id={"blocks-#{@node.id}"} phx-hook="BlockScroll" data-scroll={scroll_request(@node)} data-pl={@node.blk_line} data-pn={Map.get(@node, :blk_nlines, 0)} {@node.blk_root.attrs}>
          <.blocks_body node={@node} active?={@active?} completion={@completion} />
        </c-buffer>
        <.dynamic_tag :if={@node.blk_root.tag != "c-buffer"} tag_name={@node.blk_root.tag} class={"blocks-view #{@node.blk_root.class}"} style={@node.style} id={"blocks-#{@node.id}"} phx-hook="BlockScroll" data-scroll={scroll_request(@node)} data-pl={@node.blk_line} data-pn={Map.get(@node, :blk_nlines, 0)} {@node.blk_root.attrs}>
          <.blocks_body node={@node} active?={@active?} completion={@completion} />
        </.dynamic_tag>
      <% else %>
      <%= if @node.render_mode == "file" and Map.has_key?(@node, :file_url) do %>
        <c-preview kind="file" source={@node.file_url} buffer={@node.buffer} style="display: contents">
        <iframe
          class="file-preview"
          src={@node.file_url}
          sandbox=""
          title={@node.buffer}
        ></iframe>
        </c-preview>
      <% else %>
      <%= if @node.render_mode == "web" and is_binary(@node.web_url) do %>
        <%!-- A live web page. The NativeWeb hook lays the desktop shell's
             native web view over the host, which no site can refuse; in a
             browser tab it puts an iframe in the ignored slot, and a site
             that forbids framing shows the browser's refusal there. --%>
        <c-preview kind="web" source={@node.web_url} buffer={@node.buffer} style="display: contents">
        <c-page
          class="web-host"
          id={"web-#{@node.id}"}
          phx-hook="NativeWeb"
          data-win={@node.id}
          data-url={@node.web_url}
          data-buffer={@node.buffer}
        ><c-card class="web-slot" id={"web-#{@node.id}-slot"} phx-update="ignore"></c-card></c-page>
        </c-preview>
      <% else %>
      <%= if @node.render_mode == "app" and Map.has_key?(@node, :app_url) do %>
        <%!-- An app runs its own scripts, so it must not share the editor's
             origin: it is served from the app port (4005), separate from the
             editor port (4004). allow-same-origin here grants the app its OWN
             origin, which buys it storage and relative URLs; the browser
             still refuses it every reach into this page. src, not srcdoc,
             for the same reason — a srcdoc document inherits us. --%>
        <c-preview kind="app" source={@node.app_url} buffer={@node.buffer} style="display: contents">
        <iframe
          class="app-preview"
          id={"app-#{@node.id}-#{:erlang.phash2(@node.app_url)}"}
          phx-hook="AppFrame"
          data-win={@node.id}
          data-ctop={@node.ctop}
          data-app-message={@node.app_message}
          sandbox="allow-scripts allow-same-origin allow-forms allow-modals allow-popups"
          allow="autoplay; fullscreen; microphone"
          src={@node.app_url}
          title={@node.buffer}
        >
        </iframe>
        </c-preview>
      <% else %>
      <%= if @node.render_mode in ["html", "markdown"] do %>
        <%!-- allow-same-origin, and nothing else. The parent must reach
             the frame's document to scroll it from a key; without it the
             page only answers the mouse. No allow-scripts, so the
             previewed document still runs nothing. --%>
        <c-preview kind="document" format={@node.render_mode} source={@node.buffer} buffer={@node.buffer} style="display: contents">
        <iframe
          class="html-preview"
          id={"prev-#{@node.id}"}
          phx-hook="PreviewScroll"
          style={@node.style}
          data-win={@node.id}
          data-ctop={@node.ctop}
          data-pt={@node.point}
          data-anchor={Map.get(@node, :anchor)}
          data-rm={@node.render_mode}
          data-visual-lines={to_string(@node.visual_line_mode)}
          data-reading={to_string("reading-mode" in (Map.get(@node, :minor_modes) || []))}
          data-v={@node.version}
          data-doc={Base.encode64(@node.preview)}
          sandbox="allow-same-origin"
          title={@node.buffer}
        ></iframe>
        </c-preview>
      <% else %>
      <%= if @plain_buf? do %>
      <%!-- Static root and keyed lines: scrolling diffs only newly entered
           rows instead of re-sending the entire viewport on every tick. --%>
      <c-buffer
        class={"buf #{if Map.get(@node, :client_scroll?, false), do: "client-scroll"}"}
        style={@node.style}
        data-ctop={@node.ctop}
        data-manual={to_string(@node.manual)}
        data-scroll={scroll_request(@node)}
        data-visual-lines={to_string(@node.visual_line_mode)}
        data-hl-line={to_string(Map.get(@node, :hl_line, true))}
        data-ws={to_string(Compos.Core.Display.whitespace?(@node))}
        data-v={@node.version}
        data-pt={@node.point}
        data-mark={@node.mark}
        data-editable={if @node.read_only, do: "false", else: "true"}
      >
        <c-line
          :for={ln <- @lines}
          :key={ln.num}
          id={ln.dom_id}
          class={"line #{ln.row} #{if ln.current, do: "hl-line"} #{if ln.selected, do: "selected-line"}"}
          data-s={ln.start}
        >
          <c-linenum class="linenum" contenteditable="false">{ln.num}</c-linenum>
          <c-line-content class="line-content"><%= if ln.html do %>{Phoenix.HTML.raw(ln.html)}<% else %><.seg :for={{{txt, cls}, sx} <- Enum.with_index(ln.segs)} id={"#{ln.sg_prefix}-#{sx}"} txt={txt} cls={cls} base={ln.buf} win={ln.win_id} /><% end %><br
              :if={ln.segs == []}
              class="empty-row"
            /><.line_completion :if={@completion && ln.at_point} completion={@completion} /></c-line-content>
        </c-line>
      </c-buffer>
      <% else %>
      <.dynamic_tag tag_name={block_root(Map.get(@node, :text_root)).tag}
        {block_root(Map.get(@node, :text_root)).attrs}
        class={"buf #{if Map.get(@node, :client_scroll?, false), do: "client-scroll"}"}
        style={@node.style}
        data-ctop={@node.ctop}
        data-manual={to_string(@node.manual)}
        data-scroll={scroll_request(@node)}
        data-visual-lines={to_string(@node.visual_line_mode)}
        data-hl-line={to_string(Map.get(@node, :hl_line, true))}
        data-ws={to_string(Compos.Core.Display.whitespace?(@node))}
        data-v={@node.version}
        data-pt={@node.point}
        data-mark={@node.mark}
        data-editable={if @node.read_only, do: "false", else: "true"}
      >
        <%= for group <- semantic_line_groups(@lines, Map.get(@node, :semantic_records)) do %>
        <%= if group.direct do %>
          <.dynamic_tag :for={ln <- group.lines} tag_name={group.tag} {group.attrs}
            id={"ln-#{@node.id}-#{ln.num}"}
            class={"line line-content semantic-direct #{ln.row} #{if ln.current, do: "hl-line"} #{if ln.selected, do: "selected-line"}"}
            data-s={ln.start} data-line={ln.num} {[{"selected", to_string(ln.current)}]}><.semantic_line id_prefix={"sg-#{@node.id}-#{ln.num}"} segs={ln.segs} start={ln.start} fields={group.fields} base={@node.buffer} win={@node.id} direct={true} /></.dynamic_tag>
        <% else %>
        <%= if group.grouped do %>
        <.dynamic_tag tag_name={group.tag} class="semantic-record" style="display: contents" {group.attrs}>
        <c-line
          :for={ln <- group.lines}
          :key={ln.num}
          id={"ln-#{@node.id}-#{ln.num}"}
          class={"line #{ln.row} #{if ln.current, do: "hl-line"} #{if ln.selected, do: "selected-line"}"}
          data-s={ln.start}
        >
          <c-linenum class="linenum" contenteditable="false">{ln.num}</c-linenum>
          <c-line-content class="line-content"><.semantic_line id_prefix={"sg-#{@node.id}-#{ln.num}"} segs={ln.segs} start={ln.start} fields={group.fields} base={@node.buffer} win={@node.id} /><br
              :if={ln.segs == []}
              class="empty-row"
            /><.line_completion :if={@completion && ln.at_point} completion={@completion} /></c-line-content>
        </c-line>
        </.dynamic_tag>
        <% else %>
        <c-line
          :for={ln <- group.lines}
          :key={ln.num}
          id={"ln-#{@node.id}-#{ln.num}"}
          class={"line #{ln.row} #{if ln.current, do: "hl-line"} #{if ln.selected, do: "selected-line"}"}
          data-s={ln.start}
        >
          <c-linenum class="linenum" contenteditable="false">{ln.num}</c-linenum>
          <c-line-content class="line-content"><.semantic_line id_prefix={"sg-#{@node.id}-#{ln.num}"} segs={ln.segs} start={ln.start} fields={group.fields} base={@node.buffer} win={@node.id} /><br
              :if={ln.segs == []}
              class="empty-row"
            /><.line_completion :if={@completion && ln.at_point} completion={@completion} /></c-line-content>
        </c-line>
        <% end %>
        <% end %>
        <% end %>
      </.dynamic_tag>
      <% end %>
      <% end %>
      <% end %>
      <% end %>
      <% end %>
      <% end %>
      <% end %>
      <c-footerline :if={@node.footer_line || Map.get(@node, :footer_line_blocks)} class="buffer-footer">
        <.blk :for={b <- Map.get(@node, :footer_line_blocks) || []} b={block_view(b)} line={-1} win={@node.id} />
        {@node.footer_line}
      </c-footerline>
      <.minibuffer_panel :if={assigns[:minibuffer]} mb={@minibuffer} geom="window" frame_path={nil} />
      <%!-- The mode line is Scheme's mode-line-format (appearance.scm): a list
             of constructs in order. The view draws each construct and fills
             the %-constructs only it can know: %I the size, %l the line,
             %c the column, %p the scroll position. --%>
      <c-modeline class="modeline"><%= for {name, args} <- ml_format(@node) do %><%= case name do %>
        <% "dot" -> %><c-action
          class={"ml-dot #{if @node.modified, do: "modified"}"}
          role="button"
          title={@node.buffer}
          phx-click="ui_cmd"
          phx-value-win={@node.id}
          phx-value-cmd="modeline-expand"
        ></c-action>
        <% "project" -> %><c-field name="project" :if={@node.modeline_project && @node.modeline_project != ""} class="ml-project">{@node.modeline_project}</c-field>
        <% "selected" -> %><c-status state="selected" :if={@node.selected} class="ml-mode ml-selected">{ml_arg(args)}</c-status>
        <% "preview" -> %><c-mode :if={@node.render_mode in ["html", "markdown"]} class="ml-mode">{ml_arg(args)}</c-mode>
        <% "info" -> %><c-field name="info"
          :if={@node.modeline_info}
          class="ml-mode"
          phx-click="ui_cmd"
          phx-value-win={@node.id}
          phx-value-buf={@node.buffer}
        >{@node.modeline_info}</c-field>
        <% "facts" -> %><c-properties :if={@facts != []} class="ml-facts">
          <c-field :for={{k, v, tone, rank} <- @facts} name={k} class="ml-fact" tone={tone} rank={rank}><c-label class="ml-fact-k">{k}</c-label><c-value class={"ml-fact-v #{tone}"}>{v}</c-value></c-field>
        </c-properties>
        <% "spacer" -> %><c-text class="mb-spacer"></c-text>
        <% "text" -> %><c-text class={Enum.at(args, 0)}>{ml_fill(Enum.at(args, 1), @node)}</c-text>
        <% "position" -> %><c-position class="ml-pos" line={@line} column={@col}><%= for {cls, txt} <- ml_position(args, @node) do %><%= if cls == "" do %>{txt}<% else %><c-text class={cls}>{txt}</c-text><% end %><% end %></c-position>
        <% _ -> %>
      <% end %><% end %></c-modeline>
    </c-window>
    """
  end

  # cut the line at every range boundary; each segment takes the last-wins
  # ts class plus any active overlay classes
  # a seg whose overlay face says img-embed IS an image: the buffer text
  # stays the URL (the buffer is truth), the client draws the picture
  # An island draws in the text's place and is one character to the caret
  # (contenteditable=false): an image, an X card, or a YouTube card.
  # data-len says how many source bytes it stands for, so the
  # client's byte mapping walks over it.
  # the id keys the node for the DOM patcher: without one, LiveView
  # stamps a fresh magic id on every render of this comprehension and
  # morphdom tears the span down and builds it again instead of writing
  # the new text into it
  attr(:id, :string, required: true)
  attr(:txt, :string, required: true)
  attr(:cls, :string, required: true)
  attr(:base, :string, default: nil)
  attr(:win, :any, default: nil)

  defp seg(%{cls: cls, txt: txt} = assigns)
       when is_binary(cls) and is_binary(txt) do
    src = if cls =~ "img-embed", do: image_src(txt, assigns.base)
    assigns = assign(assigns, href: link_href(cls))

    cond do
      # chrome: text the buffer does not hold, standing at one byte and
      # holding zero bytes; the byte walker skips it by its data-len.
      # A click id routes through the block-click registry like a block
      # tree's click.
      # A chrome img-embed is a picture the buffer does not hold: its text
      # is the image's path or URL (a mermaid diagram over its fence).
      String.starts_with?(cls, "chrome-seg") and cls =~ "img-embed" ->
        assigns = assign(assigns, src: image_src(txt, assigns.base), cls: String.replace_prefix(cls, "chrome-seg ", ""))

        ~M|<img id={@id} src={@src} class={@cls} loading="lazy" contenteditable="false" data-len="0" />|

      String.starts_with?(cls, "chrome-seg") ->
        {shown, click} = chrome_click_off(cls)
        assigns = assign(assigns, cls: shown, click: click)

        ~M"""
        <c-text
          id={@id}
          class={@cls}
          contenteditable="false"
          data-len="0"
          phx-click={@click && "block_click"}
          phx-value-win={@click && @win}
          phx-value-id={@click}
        >{@txt}</c-text>
        """

      is_binary(src) ->
        avatar? = String.ends_with?(txt, "#compos-avatar")

        assigns =
          assign(assigns,
            src: src,
            len: byte_size(txt),
            image_class: if(avatar?, do: "img-embed img-avatar", else: "img-embed"),
            # img-w-N on the seg: the author's width, as <img width=N> asks
            image_style:
              case Regex.run(~r/\bimg-w-(\d+)\b/, cls) do
                [_, w] -> "width: #{w}px"
                _ -> nil
              end
          )

        ~M|<img id={@id} src={@src} class={@image_class} style={@image_style} loading="lazy" contenteditable="false" data-len={@len} />|

      cls =~ "x-embed" ->
        assigns = assign(assigns, len: byte_size(txt), card: Compos.Ui.Oembed.card(txt))

        ~M"""
        <c-text id={@id} class="x-card" contenteditable="false" data-len={@len}><%= case @card do %><% {:ok, html} -> %>{Phoenix.HTML.raw(html)}<% _ -> %><c-text class="x-pending">{@txt}</c-text><% end %></c-text>
        """

      cls =~ "youtube-embed" and Compos.Core.Markdown.Html.youtube_id(txt) ->
        id = Compos.Core.Markdown.Html.youtube_id(txt)

        assigns =
          assign(assigns,
            len: byte_size(txt),
            thumbnail: Compos.Core.Markdown.Html.youtube_thumbnail(id)
          )

        ~M"""
        <a id={@id} class="youtube-card youtube-island" href={@txt} target="_blank" rel="noopener noreferrer" contenteditable="false" data-len={@len} aria-label="Watch this video on YouTube"><img src={@thumbnail} alt="YouTube video thumbnail" loading="lazy" /><c-text class="youtube-play" aria-hidden="true">▶</c-text></a>
        """

      true ->
        ~M|<c-text id={@id} class={@cls} data-href={@href}>{@txt}</c-text>|
    end
  end

  # a URL draws as it is; a relative path resolves beside the buffer's
  # file and is served signed (LocalImage); a path with no file has no picture
  defp image_src(txt, base) do
    cond do
      # a base64 picture is its own source: the bytes stand in the text,
      # the browser decodes them, and nothing is fetched
      String.starts_with?(txt, "data:image/") ->
        String.trim_trailing(txt, "#compos-avatar")

      String.starts_with?(txt, "http") ->
        String.trim_trailing(txt, "#compos-avatar")

      is_binary(base) and String.starts_with?(base, "/") ->
        LocalImage.url(Path.expand(txt, Path.dirname(base)))

      String.starts_with?(txt, "/") ->
        LocalImage.url(txt)

      true ->
        nil
    end
  end

  # take the click id back off a chrome seg's class; the shown class keeps
  # only the styling tokens
  defp chrome_click_off(cls) do
    {clicks, rest} =
      cls |> String.split(" ") |> Enum.split_with(&String.starts_with?(&1, "chrome-click:"))

    click =
      case clicks do
        ["chrome-click:" <> id | _] -> URI.decode(id)
        [] -> nil
      end

    {Enum.join(rest, " "), click}
  end

  # A drawn Markdown link carries its target in its class, because a class
  # is the only channel a span has. The reader clicks the text; the client
  # reads the target back off the element.
  defp link_href(cls) do
    cls
    |> String.split(" ")
    |> Enum.find_value(fn
      "link-to:" <> encoded -> URI.decode(encoded)
      _ -> nil
    end)
  end

  # both previews follow the live theme; `(buffer-set-local! buf
  # 'preview-authored #t)` renders html exactly as authored instead
  # The transcript is markdown; the page renderer draws it (core).
  defp prose_html(md), do: Compos.Core.Markdown.Html.prose(md, local_url: &LocalImage.url/1)

  # The one renderer for block trees. Structure only: tags, classes, segs,
  # click ids and the point mark all come from the mode. The mark: a block
  # with a mark class and a line range gets that class while point's line is
  # inside the range — and, when it also has an anchor, a data-current
  # attribute the scroll hook follows.
  # The top blocks of a window. Only a block that holds the caret input
  # sees the input in its context, so a key that types re-renders that
  # block alone, and every other block's assigns are unchanged.
  defp blocks_body(assigns) do
    ~M"""
    <c-buffer-scroll class="blocks-scroll"><.blk
        :for={{b, input?} <- Enum.zip(@node.blk, @node.blk_inputs)}
        b={b}
        line={@node.blk_line}
        win={@node.id}
        ctx={if input?, do: blk_ctx(@node, @active?, @completion), else: blk_ctx(@node, false, nil) |> Map.delete(:input)}
      /></c-buffer-scroll>
    """
  end

  def blk(assigns), do: assigns |> assign_new(:ctx, fn -> %{} end) |> blk_node()

  defp blk_node(%{b: %{empty: true}} = assigns), do: ~M||

  # An isolated list: its children draw inside the list component, so a
  # render that does not change them diffs to a skip placeholder. A preview
  # or a header has no component, and draws the list in place.
  defp blk_node(%{b: %{isolate: true}, ctx: %{live: true}} = assigns) do
    ~M"""
    <.live_component module={Compos.Ui.BlockList} id={"blist-#{@win}-#{@b.anchor || "list"}"}
      b={Map.delete(@b, :children)} children={@b.children} win={@win} buf={@ctx[:buf]}
      follow={@b.follow && @ctx[:follow]} />
    """
  end

  defp blk_node(%{b: %{isolate: true}} = assigns) do
    ~M"""
    <.dynamic_tag tag_name={@b.tag} class={@b.class} {@b.attrs}><.blk :for={c <- @b.children} b={c} line={@line} win={@win} ctx={@ctx} /></.dynamic_tag>
    """
  end

  # The caret input: the text past the window's input start, with the
  # caret at point. The hint shows while the input is empty. The
  # completion card opens upward, because the input sits at the foot.
  defp blk_node(%{b: %{input: true}} = assigns) do
    ~M"""
    <c-input
      class={@b.class}
      data-input-start={@ctx[:input] && @ctx.input.start}
      data-v={@ctx[:input] && @ctx.input.v}
      {@b.attrs}
    ><%= if @ctx[:input] do %><%= for seg <- @ctx.input.segs do %><%= case seg do %><% {:text, t} -> %>{t}<% {:region, t} -> %><c-text class="region">{t}</c-text><% {:cursor, t, reg?, ph?} -> %><%= if t != "" && Map.get(@ctx, :cursor, true) do %><c-cursor class={if reg?, do: "region cursor", else: "cursor"} data-placeholder={if ph?, do: "1"}>{t}</c-cursor><% else %><%= if not ph? do %><%= if reg? do %><c-text class="region">{t}</c-text><% else %>{t}<% end %><% end %><% end %><% end %><% end %><% end %></c-input><%= if @ctx[:completion] do %><c-completion-popup
      class="cap-pop cap-pop-up"
      contenteditable="false"
    ><c-headline class="cap-title">completion-at-point · {@ctx.completion.total}</c-headline><c-completion
      :for={c <- @ctx.completion.candidates}
      class={"cap-row #{if c.selected, do: "selected"}"}
    ><c-label class="cap-label">{c.label}</c-label><c-hint class="cap-kind">{c.hint}</c-hint></c-completion><c-completion-doc
      :for={c <- @ctx.completion.candidates}
      :if={c.selected}
      class="cap-doc"
      popover="manual"
      role="note"
      aria-label="Completion documentation"
    ><c-headline class="cap-doc-name">{c.label}</c-headline><c-message-body class="cap-doc-body">{completion_doc(c)}</c-message-body></c-completion-doc></c-completion-popup><% end %><c-key-hints
      :if={@b.hint && (@ctx[:input] == nil or (@ctx.input.pre == "" and @ctx.input.post == ""))}
      class="input-hint"
    >{@b.hint}</c-key-hints>
    """
  end

  # A disclosure. `open` is the mode's state; a summary with a click is
  # controlled, so the browser must not toggle it on its own.
  defp blk_node(%{b: %{tag: "details"}} = assigns) do
    ~M"""
    <details class={blk_class(@b, @line)} open={@b.open} {@b.attrs}><.blk :for={c <- @b.children} b={c} line={@line} win={@win} ctx={@ctx} /></details>
    """
  end

  defp blk_node(%{b: %{tag: "summary"}} = assigns) do
    ~M"""
    <summary
      class={if @b.class != "", do: @b.class}
      phx-click={@b.click && "block_click"}
      phx-value-win={@b.click && @win}
      phx-value-id={@b.click}
      onclick={@b.click && "event.preventDefault()"}
      {@b.attrs}
    ><.dynamic_tag :for={{c, t, tag} <- @b.semantic_segs} tag_name={tag} class={c} {[{"face", block_faces(c)}]}>{t}</.dynamic_tag><%= if @b.text do %>{@b.text}<% end %><.blk :for={c <- @b.children} b={c} line={@line} win={@win} ctx={@ctx} /></summary>
    """
  end

  defp blk_node(%{b: %{tag: "button"}} = assigns) do
    ~M"""
    <button
      type="button"
      class={@b.class}
      phx-click={@b.click && "block_click"}
      phx-value-win={@b.click && @win}
      phx-value-id={@b.click}
      {@b.attrs}
    ><%= if @b.text do %>{@b.text}<% end %><.blk :for={c <- @b.children} b={c} line={@line} win={@win} ctx={@ctx} /></button>
    """
  end

  # a range drawn as Markdown: the prose HTML goes in as it is
  defp blk_node(%{b: %{html: html}} = assigns) when is_binary(html) do
    ~M"""
    <.dynamic_tag tag_name={@b.tag} class={blk_class(@b, @line)} {@b.attrs}>{Phoenix.HTML.raw(@b.html)}</.dynamic_tag>
    """
  end

  # The one renderer for block trees. Structure only: tags, classes, segs,
  # click ids and the point mark all come from the mode. The mark: a block
  # with a mark class and a line range gets that class while point's line is
  # inside the range — and, when it also has an anchor, a data-current
  # attribute the scroll hook follows.
  defp blk_node(%{b: %{tag: "pre"}} = assigns) do
    ~M|<pre class={blk_class(@b, @line)} {@b.attrs}>{@b.text}</pre>|
  end

  defp blk_node(%{b: %{tag: "span"}} = assigns) do
    ~M|<c-text class={blk_class(@b, @line)} phx-click={@b.click && "block_click"} phx-value-win={@b.click && @win} phx-value-id={@b.click} {@b.attrs}><.dynamic_tag :for={{c, t, tag} <- @b.semantic_segs} tag_name={tag} class={c} {[{"face", block_faces(c)}]}>{t}</.dynamic_tag><%= if @b.text do %>{@b.text}<% end %></c-text>|
  end

  defp blk_node(%{b: %{tag: "div"}} = assigns) do
    ~M"""
    <c-group
      class={blk_class(@b, @line)}
      data-anchor={@b.anchor}
      data-current={if @b.anchor && blk_current?(@b, @line), do: "1"}
      data-lines={blk_lines_attr(@b.lines)}
      phx-click={@b.click && "block_click"}
      phx-value-win={@b.click && @win}
      phx-value-id={@b.click}
      {@b.attrs}
    ><.dynamic_tag :for={{c, t, tag} <- @b.semantic_segs} tag_name={tag} class={c} {[{"face", block_faces(c)}]}>{t}</.dynamic_tag><%= if @b.text do %>{@b.text}<% end %><.blk :for={c <- @b.children} b={c} line={@line} win={@win} ctx={@ctx} /></c-group>
    """
  end

  # a product photo or an embedded picture, drawn from its src attr
  defp blk_node(%{b: %{tag: "img"}} = assigns) do
    ~M|<img class={blk_class(@b, @line)} {@b.attrs} loading="lazy" referrerpolicy="no-referrer" />|
  end

  # A ComposML element draws with a static tag: a dynamic tag re-sends its
  # own markup on every render of its block, and the blocks around a caret
  # input render on every key. One clause per element, compiled here.
  for tag <- Compos.Ui.ComposML.elements() do
    source = """
    <#{tag}
      class={blk_class(@b, @line)}
      id={@b.anchor && "block-\#{@win}-\#{@b.anchor}"}
      data-anchor={@b.anchor}
      data-current={if @b.anchor && blk_current?(@b, @line), do: "1"}
      data-lines={blk_lines_attr(@b.lines)}
      {if @b.anchor, do: [{"selected", to_string(blk_current?(@b, @line))}], else: []}
      phx-click={@b.click && "block_click"}
      phx-value-win={@b.click && @win}
      phx-value-id={@b.click}
      {@b.attrs}
    ><c-text :if={{"marked", "true"} in @b.attrs} class="list-mark" aria-label="Marked">✱</c-text><.dynamic_tag :for={{c, t, tag} <- @b.semantic_segs} tag_name={tag} class={c} {[{"face", block_faces(c)}]}>{t}</.dynamic_tag><%= if @b.text do %>{@b.text}<% end %><.blk :for={c <- @b.children} b={c} line={@line} win={@win} ctx={@ctx} /></#{tag}>
    """

    defp blk_node(%{b: %{tag: unquote(tag)}} = var!(assigns)) do
      unquote(
        Phoenix.LiveView.TagEngine.compile(source,
          file: __ENV__.file,
          line: __ENV__.line,
          caller: __ENV__,
          indentation: 0,
          tag_handler: Compos.Ui.ComposML
        )
      )
    end
  end

  # any other tag: an SVG chart, a table, a label. The attributes are the
  # mode's, filtered by the allowlist below; a click still routes by id.
  defp blk_node(assigns) do
    ~M"""
    <.dynamic_tag
      tag_name={@b.tag}
      class={blk_class(@b, @line)}
      id={@b.anchor && "block-#{@win}-#{@b.anchor}"}
      data-anchor={@b.anchor}
      data-current={if @b.anchor && blk_current?(@b, @line), do: "1"}
      data-lines={blk_lines_attr(@b.lines)}
      {if @b.anchor, do: [{"selected", to_string(blk_current?(@b, @line))}], else: []}
      phx-click={@b.click && "block_click"}
      phx-value-win={@b.click && @win}
      phx-value-id={@b.click}
      {@b.attrs}
    ><c-text :if={{"marked", "true"} in @b.attrs} class="list-mark" aria-label="Marked">✱</c-text><.dynamic_tag :for={{c, t, tag} <- @b.semantic_segs} tag_name={tag} class={c} {[{"face", block_faces(c)}]}>{t}</.dynamic_tag><%= if @b.text do %>{@b.text}<% end %><.blk :for={c <- @b.children} b={c} line={@line} win={@win} ctx={@ctx} /></.dynamic_tag>
    """
  end

  # the server's last scroll of a client-scrolled window: "GEN:LINES". The
  # client applies a request once, when the generation is new to it.
  defp scroll_request(%{scroll_gen: gen, scroll_lines: lines}) when is_integer(gen),
    do: "#{gen}:#{lines}"

  defp scroll_request(_node), do: nil

  defp blk_class(b, line),
    do: if(blk_current?(b, line), do: "#{b.class} #{b.mark}", else: b.class)

  defp block_faces(classes) do
    classes |> String.split() |> Enum.filter(&String.starts_with?(&1, "f-"))
    |> Enum.map(&String.replace_prefix(&1, "f-", "")) |> Enum.join(" ")
  end

  defp blk_current?(%{lines: [a, b], mark: m}, line) when is_binary(m),
    do: line >= a and line <= b

  defp blk_current?(_, _), do: false

  # The tags and attributes a block may carry beyond the structural keys.
  # Presentation only: style, and the SVG geometry and paint attributes.
  # Nothing that loads a resource, runs a script, or submits a form. A tag
  # outside the list draws as a div, an attribute outside it is dropped.
  @block_tags Compos.Ui.ComposML.domain_elements() ++ Compos.Ui.ComposML.elements() ++ ~w(div span pre kbd p h1 h2 h3 h4 table thead tbody tr th td ul ol li details summary button
                 svg g path rect circle ellipse line polyline polygon text tspan title img audio video)
  @block_attrs ~w(component path bytes mtime permissions mark mode source profile field record-id query unread marked message-id content-type part-id name face state level role aria-level modified folded value max unit kind target glyph style d viewBox preserveAspectRatio fill stroke stroke-width
                  stroke-dasharray stroke-dashoffset stroke-linecap stroke-linejoin
                  stroke-opacity fill-opacity fill-rule opacity x y x1 y1 x2 y2 cx cy r rx ry
                  width height points transform vector-effect text-anchor font-size
                  dominant-baseline shape-rendering title colspan rowspan src alt
                  controls preload playsinline
                  author call verbosity aria-label aria-hidden rows-click)

  defp plain_text_buf?(node) do
    Map.get(node, :text_root) in [nil, false] and
      Map.get(node, :semantic_records) in [nil, false, []]
  end

  defp window_completion(node, active, comp) when is_map(comp) and node.id == active do
    at_line = Enum.find(Map.get(node, :lines, []), & &1.at_point)
    col = if at_line, do: pop_col(node.text, at_line.start, comp.start), else: 0
    Map.put(comp, :col, col)
  end

  defp window_completion(_node, _active, _comp), do: nil

  defp line_completion(assigns) do
    ~M"""
    <c-completion-popup
      class="cap-pop"
      contenteditable="false"
      style={"left: #{@completion.col}ch"}
    ><c-headline class="cap-title">completion-at-point · {@completion.total}</c-headline><c-completion
      :for={c <- @completion.candidates}
      class={"cap-row #{if c.selected, do: "selected"}"}
    ><c-label class="cap-label">{c.label}</c-label><c-hint class="cap-kind">{c.hint}</c-hint></c-completion><c-completion-doc
      :for={c <- @completion.candidates}
      :if={c.selected}
      class="cap-doc"
      popover="manual"
      role="note"
      aria-label="Completion documentation"
    ><c-headline class="cap-doc-name">{c.label}</c-headline><c-message-body class="cap-doc-body">{completion_doc(c)}</c-message-body></c-completion-doc></c-completion-popup>
    """
  end

  defp plain_line_segs(assigns) do
    if plain_segs?(assigns.segs) do
      assigns = assign(assigns, html: render_plain_segs_html(assigns.id_prefix, assigns.segs))
      ~M|{Phoenix.HTML.raw(@html)}|
    else
      ~M"""
      <.seg :for={{{txt, cls}, sx} <- Enum.with_index(@segs)} id={"#{@id_prefix}-#{sx}"} txt={txt} cls={cls} base={@base} win={@win} />
      """
    end
  end

  defp plain_segs?(segs) do
    Enum.all?(segs, fn
      {txt, cls} when is_binary(txt) and is_binary(cls) ->
        not (String.starts_with?(cls, "chrome-seg") or
               String.contains?(cls, "img-embed") or
               String.contains?(cls, "x-embed") or
               String.contains?(cls, "youtube-embed") or
               String.contains?(cls, "link-to:"))

      _ ->
        false
    end)
  end

  defp render_plain_segs_html(id_prefix, segs) do
    segs
    |> Enum.with_index()
    |> Enum.map(fn {{txt, cls}, sx} ->
      [
        "<c-text id=\"",
        id_prefix,
        "-",
        Integer.to_string(sx),
        "\" class=\"",
        elem(Phoenix.HTML.html_escape(cls), 1),
        "\">",
        elem(Phoenix.HTML.html_escape(txt), 1),
        "</c-text>"
      ]
    end)
    |> IO.iodata_to_binary()
  end

  defp semantic_line(%{fields: []} = assigns) do
    ~M"""
    <.plain_line_segs id_prefix={@id_prefix} segs={@segs} base={@base} win={@win} />
    """
  end

  defp semantic_line(assigns) do
    {segments, _} =
      Enum.map_reduce(assigns.segs, assigns.start, fn {txt, cls}, at ->
        {{at, at + byte_size(txt), txt, cls}, at + byte_size(txt)}
      end)

    stop =
      case List.last(segments) do
        nil -> assigns.start
        {_, b, _, _} -> b
      end

    fields = Enum.filter(assigns.fields, fn {a, b, _} -> a < stop and b > assigns.start end)
    # A field range is bytes, and it can end inside a multi-byte character:
    # a list row draws box characters, and the column the block declares
    # lands on the second byte of one. The binary_part below then cuts a
    # segment that is not valid UTF-8, and Jason kills the LiveView socket
    # when it encodes the reply. Snap every boundary down to a character
    # boundary first. The tiling holds, because floor_utf8 keeps
    # assigns.start and stop fixed.
    line = Enum.map_join(segments, &elem(&1, 2))
    snap = fn at -> assigns.start + Text.floor_utf8(line, at - assigns.start) end
    boundaries = ([assigns.start, stop] ++ Enum.flat_map(fields, fn {a, b, _} -> [max(a, assigns.start), min(b, stop)] end)) |> Enum.map(snap) |> Enum.uniq() |> Enum.sort()
    pieces = for [a, b] <- Enum.chunk_every(boundaries, 2, 1, :discard), a < b do
      field = Enum.find_value(fields, fn {x, y, field} -> if x <= a and b <= y, do: field end)
      segs = for {x, y, txt, cls} <- segments, x < b and y > a, do: {binary_part(txt, max(x, a) - x, min(y, b) - max(x, a)), cls}
      prefix = for {x, y, txt, _} <- segments, x < a, do: binary_part(txt, 0, min(y, a) - x)
      %{field: field, segs: segs, col: String.length(Enum.join(prefix)), width: max(1, String.length(Enum.map_join(segs, &elem(&1, 0))))}
    end
    assigns = assigns |> assign(:pieces, pieces) |> assign(:direct, Map.get(assigns, :direct, false))
    ~M"""
    <%= for {piece, px} <- Enum.with_index(@pieces) do %><%= if piece.field do %><%= if @direct do %><.direct_field id_prefix={"#{@id_prefix}-#{px}"} field={piece.field} segs={piece.segs} col={piece.col} width={piece.width} base={@base} win={@win} /><% else %><.dynamic_tag tag_name={piece.field.tag} {piece.field.attrs} class={piece.field.class}><.seg :for={{{txt, cls}, sx} <- Enum.with_index(piece.segs)} id={"#{@id_prefix}-#{px}-#{sx}"} txt={txt} cls={cls} base={@base} win={@win} /></.dynamic_tag><% end %><% else %><%= unless @direct do %><.seg :for={{{txt, cls}, sx} <- Enum.with_index(piece.segs)} id={"#{@id_prefix}-#{px}-#{sx}"} txt={txt} cls={cls} base={@base} win={@win} /><% end %><% end %><% end %>
    """
  end

  # Uniform field styling belongs on the domain element itself. Only mixed
  # cursor/face runs need inner spans.
  defp direct_field(assigns) do
    classes = assigns.segs |> Enum.map(&elem(&1, 1)) |> Enum.uniq()
    assigns = assign(assigns, uniform: length(classes) == 1, face_class: List.first(classes) || "",
      text: Enum.map_join(assigns.segs, &elem(&1, 0)))
    ~M"""
    <.dynamic_tag tag_name={@field.tag} {@field.attrs} data-col={@col} style={"--field-column: #{@col + 1}; --field-width: #{@width}"} class={Enum.join(Enum.reject([@field.class, if(@uniform, do: @face_class)], &(&1 in [nil, ""])), " ")}><%= if @uniform do %>{@text}<% else %><.seg :for={{{txt, cls}, sx} <- Enum.with_index(@segs)} id={"#{@id_prefix}-#{sx}"} txt={txt} cls={cls} base={@base} win={@win} /><% end %></.dynamic_tag>
    """
  end

  defp semantic_line_groups(lines, records) do
    records = for [start, stop, pl] <- records || [], is_integer(start) and is_integer(stop), do: {start, stop, block_view(pl)}
    {tagged, _} = Enum.map_reduce(lines, records, fn line, remaining ->
      remaining = Enum.drop_while(remaining, fn {_, stop, _} -> stop <= line.start end)
      block = case remaining do
        [{start, _, block} | _] when start <= line.start -> Map.merge(block, %{record_start: start, grouped: true})
        _ -> %{tag: "c-group", attrs: [], fields: [], direct: false, grouped: false}
      end
      {{block, line}, remaining}
    end)
    tagged
    |> Enum.chunk_by(fn {block, _} -> {block.grouped, block.tag, block.attrs, Map.get(block, :record_start)} end)
    |> Enum.map(fn [{block, _} | _] = chunk ->
      %{tag: block.tag, attrs: block.attrs, fields: block.fields, direct: block.direct, grouped: block.grouped, lines: Enum.map(chunk, &elem(&1, 1))}
    end)
  end

  defp block_root(pl) do
    block = block_view(pl || [])
    %{tag: if(block.tag == "div", do: "c-buffer", else: block.tag), attrs: block.attrs, class: block.class}
  end

  @doc "Normalize a Scheme block plist into the view map used by UI renderers."
  def block_view(pl) do
    %{block_node(pl) | children: Enum.map(pget(pl, "children") || [], &block_view/1)}
  end

  # One block without its children. The keys past `attrs` are the kinds
  # a mode may use: `range` draws the buffer's own bytes in a `format`,
  # `open` is a disclosure's state, `isolate` draws the children in their
  # own component, `follow` keeps that list at its tail, `input` is the
  # caret input and `hint` the words it shows while empty, `file` is a
  # local picture.
  defp block_node(pl) do
    tag = pget(pl, "tag") || "div"

    %{
      # a package's own elements (define-element!) draw as themselves too
      tag: if(tag in @block_tags or MapSet.member?(Compos.Core.SchemeAPI.block_elements(), tag), do: tag, else: "div"),
      direct: pget(pl, "layout") == "columns",
      fields: for([a, b, field] <- pget(pl, "fields") || [], is_integer(a) and is_integer(b) and a < b, do: {a, b, block_view(field)}),
      class: pget(pl, "class") || "",
      anchor: falsy(pget(pl, "anchor")),
      lines: falsy(pget(pl, "lines")),
      mark: falsy(pget(pl, "mark")),
      # a part of the page selects on click: an anchored block with no click
      # of its own hands back its first line (anchor.scm's block-click)
      click: falsy(pget(pl, "click")) || anchor_click(pl),
      text: falsy(pget(pl, "text")),
      segs: for([c, t | _] <- pget(pl, "segs") || [], do: {c, t}),
      semantic_segs: for([c, t | tags] <- pget(pl, "segs") || [], do: {c, t, if(List.first(tags) in @block_tags, do: List.first(tags), else: "c-text")}),
      attrs: block_attrs(pget(pl, "attrs") || []),
      children: [],
      range: block_range(pget(pl, "range")),
      # the text to draw in place of the range's own, e.g. anon's redaction
      content: if(is_binary(pget(pl, "content")), do: pget(pl, "content")),
      format: pget(pl, "format"),
      html: nil,
      empty: false,
      open: pget(pl, "open") == true,
      isolate: pget(pl, "isolate") == true,
      follow: pget(pl, "follow") == true,
      input: pget(pl, "input") == true,
      hint: falsy(pget(pl, "hint")),
      file: falsy(pget(pl, "file"))
    }
  end

  defp anchor_click(pl) do
    case {falsy(pget(pl, "anchor")), pget(pl, "lines")} do
      {a, [first | _]} when is_binary(a) and is_integer(first) -> "anchor-line:#{first}"
      _ -> nil
    end
  end

  defp block_input?(%{input: true}), do: true
  defp block_input?(%{children: cs}), do: Enum.any?(cs, &block_input?/1)

  defp block_marks?(%{mark: m, lines: l}) when is_binary(m) and is_list(l), do: true
  defp block_marks?(%{children: cs}), do: Enum.any?(cs, &block_marks?/1)

  defp block_lines?(%{lines: [a, b | _]}) when is_integer(a) and is_integer(b), do: true
  defp block_lines?(%{children: cs}), do: Enum.any?(cs, &block_lines?/1)

  defp block_follow?(%{follow: true}), do: true
  defp block_follow?(%{children: cs}), do: Enum.any?(cs, &block_follow?/1)

  # the lines a block covers, as the scroll hook reads them: "FIRST-LAST"
  defp blk_lines_attr([a, b | _]) when is_integer(a) and is_integer(b), do: "#{a}-#{b}"
  defp blk_lines_attr(_), do: nil

  defp block_range([a, b]) when is_integer(a) and is_integer(b) and a <= b, do: {a, b}
  defp block_range(_), do: nil

  # A tree as the window draws it: every range filled from TEXT, every
  # isolated list's children kept in MEMO by position, plist and bytes.
  # The accumulator is {last range end, the memo for the next build}.
  defp blocks_dirty_from(%{buf: buf, version: v1}, %{buffer: buf, version: v2} = leaf) do
    cond do
      v1 == v2 -> :none
      v2 < v1 -> 0
      true -> min_edit_pos(v1, v2, Map.get(leaf, :edit_positions, []))
    end
  end

  defp blocks_dirty_from(_, _), do: 0

  # Walk the buffer's recent {version, pos} entries back to v1. Returns the
  # lowest edited byte offset when every edit since v1 is accounted for, else 0.
  defp min_edit_pos(v1, v2, edits) do
    need = v2 - v1

    Enum.reduce_while(edits, {0, :none}, fn
      {v, pos}, {count, lo} when v > v1 and v <= v2 ->
        lo = if lo == :none, do: pos, else: min(lo, pos)
        count = count + 1
        if count == need, do: {:halt, {:ok, lo}}, else: {:cont, {count, lo}}

      _, acc ->
        {:cont, acc}
    end)
    |> case do
      {:ok, lo} -> lo
      _ -> 0
    end
  end

  defp source_size(%Compos.Core.Rope{size: size}), do: size
  defp source_size(bin) when is_binary(bin), do: byte_size(bin)

  defp source_slice(%Compos.Core.Rope{size: size} = rope, a, b) do
    a = a |> max(0) |> min(size)
    b = b |> max(a) |> min(size)
    if a < b, do: Compos.Core.Rope.slice(rope, a, b - a), else: ""
  end

  defp source_slice(bin, a, b) when is_binary(bin), do: Text.slice(bin, a, b)

  defp source_text(%Compos.Core.Rope{} = rope), do: Compos.Core.Rope.to_binary(rope)
  defp source_text(bin) when is_binary(bin), do: bin

  defp blocks_build(raw, source, memo, win, dirty_from) do
    Enum.map_reduce(raw, {0, %{}}, &block_build(&1, source, {memo, win, dirty_from}, &2))
  end

  defp block_build(pl, source, memo, acc) when not is_tuple(memo),
    do: block_build(pl, source, {memo, nil, 0}, acc)

  defp block_build(pl, source, {memo, win, dirty_from}, acc) do
    view = block_node(pl)
    {span, fresh} = acc
    span = if view.range, do: max(span, elem(view.range, 1)), else: span
    raw_children = pget(pl, "children") || []

    {children, acc} =
      if view.isolate,
        do:
          isolated_children(
            raw_children,
            pget(pl, "index-base") || 0,
            source,
            {memo, win, dirty_from},
            {span, fresh}
          ),
        else:
          Enum.map_reduce(
            raw_children,
            {span, fresh},
            &block_build(&1, source, {memo, win, dirty_from}, &2)
          )

    {block_fill(%{view | children: Enum.reject(children, & &1.empty)}, source), acc}
  end

  # BASE is the first child's place in the whole list. A mode that draws
  # only the tail of a long list (the chat transcript window) passes it,
  # so an index names the same block while the window moves: the memo key
  # holds, and the reader's saved place still finds its block.
  #
  # Unchanged children with all ranges before DIRTY_FROM reuse their cached
  # view in O(1) without slicing bytes from the rope.
  defp isolated_children(raw_children, base, source, {memo, win, dirty_from}, acc) do
    raw_children
    |> Enum.with_index(base)
    |> Enum.map_reduce(acc, fn {c, i}, {span, fresh} ->
      case Map.get(memo, i) do
        {^c, max_end, view} when dirty_from == :none or max_end <= dirty_from ->
          {view, {max(span, max_end), Map.put(fresh, i, {c, max_end, view})}}

        prev ->
          ranges = block_ranges(c, [])
          max_end = Enum.reduce(ranges, 0, fn {_, b}, m -> max(m, b) end)

          view =
            case prev do
              {^c, ^max_end, v} ->
                slices = Enum.map(ranges, fn {a, b} -> source_slice(source, a, b) end)
                if Map.get(v, :range_slices) == slices, do: v, else: build_isolated_child(c, i, ranges, slices, source, win)

              _ ->
                slices = Enum.map(ranges, fn {a, b} -> source_slice(source, a, b) end)
                build_isolated_child(c, i, ranges, slices, source, win)
            end

          {view, {max(span, max_end), Map.put(fresh, i, {c, max_end, view})}}
      end
    end)
  end

  defp build_isolated_child(c, i, _ranges, slices, source, win) do
    {v, _} = block_build(c, source, {%{}, win, 0}, {0, %{}})
    v = %{v | attrs: v.attrs ++ [{"data-index", Integer.to_string(i)}]}
    stream_key = if v.class == "ag-earlier", do: "earlier", else: "i-#{i}"
    parts = frozen_parts(v, win)

    v
    |> Map.put(:stream_key, stream_key)
    |> Map.put(:frozen_parts, parts)
    |> Map.put(:range_slices, slices)
  end

  # A list child drawn once, as HTML: the list component then holds one
  # string per child, and a changed list re-sends only strings it has.
  defp frozen_html(%{empty: true}, _win), do: ""

  defp frozen_html(view, win) do
    %{b: view, line: -1, win: win, ctx: %{}, __changed__: nil}
    |> blk_node()
    |> Phoenix.HTML.Safe.to_iodata()
    |> IO.iodata_to_binary()
  end

  # Split an isolated list child into {tag, attrs, inner} so BlockList can
  # stream it directly under phx-update="stream" without an extra wrapper.
  defp frozen_parts(%{empty: true}, _win), do: %{tag: "c-group", attrs: [], inner: ""}

  defp frozen_parts(%{html: html} = view, _win) when is_binary(html) do
    %{tag: view.tag, attrs: clean_outer_attrs([{"class", view.class} | view.attrs]), inner: html}
  end

  defp frozen_parts(%{tag: "details"} = view, win) do
    attrs =
      [{"class", view.class}, if(view.open, do: {"open", ""}) | view.attrs]
      |> clean_outer_attrs()

    %{tag: "details", attrs: attrs, inner: frozen_children(view.children, win)}
  end

  defp frozen_parts(%{tag: "button"} = view, win) do
    attrs =
      ([{"type", "button"}, {"class", view.class}] ++ click_attrs(view.click, win) ++ view.attrs)
      |> clean_outer_attrs()

    %{tag: "button", attrs: attrs, inner: frozen_escape(view.text) <> frozen_children(view.children, win)}
  end

  defp frozen_parts(%{tag: "pre"} = view, _win) do
    %{tag: "pre", attrs: clean_outer_attrs([{"class", view.class} | view.attrs]), inner: frozen_escape(view.text)}
  end

  defp frozen_parts(%{tag: "span"} = view, win) do
    %{tag: "c-text", attrs: clean_outer_attrs([{"class", view.class} | view.attrs]), inner: frozen_body(view, win)}
  end

  defp frozen_parts(%{tag: "img"} = view, _win) do
    attrs =
      ([{"class", view.class}, {"loading", "lazy"}, {"referrerpolicy", "no-referrer"}] ++ view.attrs)
      |> clean_outer_attrs()

    %{tag: "img", attrs: attrs, inner: ""}
  end

  defp frozen_parts(view, win) do
    tag = if view.tag == "div", do: "c-group", else: view.tag

    attrs =
      ([
         {"class", view.class},
         {"data-anchor", view.anchor},
         {"data-lines", blk_lines_attr(view.lines)},
         if(view.anchor, do: {"selected", "false"})
       ] ++ click_attrs(view.click, win) ++ view.attrs)
      |> clean_outer_attrs()

    %{tag: tag, attrs: attrs, inner: frozen_body(view, win)}
  end

  defp clean_outer_attrs(list) do
    Enum.filter(list, fn
      nil -> false
      {_, nil} -> false
      {"id", _} -> false
      {"class", ""} -> false
      {_, _} -> true
    end)
  end

  defp click_attrs(nil, _win), do: []

  defp click_attrs(click, win),
    do: [{"phx-click", "block_click"}, {"phx-value-win", to_string(win)}, {"phx-value-id", click}]

  defp frozen_escape(nil), do: ""

  defp frozen_escape(text),
    do: text |> Phoenix.HTML.html_escape() |> Phoenix.HTML.safe_to_string()

  defp frozen_children([], _win), do: ""

  defp frozen_children(children, win) do
    children
    |> Enum.map(&frozen_html(&1, win))
    |> IO.iodata_to_binary()
  end

  defp frozen_body(view, win) do
    mark =
      if {"marked", "true"} in view.attrs,
        do: ~s(<c-text class="list-mark" aria-label="Marked">✱</c-text>),
        else: ""

    segs =
      Enum.map(view.semantic_segs, fn {c, t, tag} ->
        faces = block_faces(c)
        ["<", tag, " class=\"", frozen_escape(c), "\" face=\"", frozen_escape(faces), "\">", frozen_escape(t), "</", tag, ">"]
      end)

    IO.iodata_to_binary([mark, segs, frozen_escape(view.text), frozen_children(view.children, win)])
  end

  defp block_ranges(pl, acc) do
    acc =
      case block_range(pget(pl, "range")) do
        nil -> acc
        r -> [r | acc]
      end

    Enum.reduce(pget(pl, "children") || [], acc, &block_ranges/2)
  end

  # Fill a block's range and file. A range that draws nothing and has no
  # children is empty, and the renderer skips it.
  defp block_fill(%{range: {a, b}} = view, source) do
    view =
      case range_content(Map.get(view, :content) || source_slice(source, a, b), view.format) do
        {:html, html} -> %{view | html: html}
        {:text, t} -> %{view | text: t}
      end

    %{view | empty: (view.html || view.text || "") == "" and view.children == []}
    |> block_file()
  end

  defp block_fill(view, _text), do: block_file(view)

  # A picture comes from the image route, which a browser may cache; a sound
  # or a video from the file route, which answers the byte ranges a player
  # asks for.
  defp block_file(%{file: path} = view) when is_binary(path) do
    url =
      if String.starts_with?(MIME.from_path(path), "image/"),
        do: LocalImage.url(path),
        else: LocalFile.url(path)

    %{view | attrs: view.attrs ++ [{"src", url}]}
  end

  defp block_file(view), do: view

  # The formats a range draws in. "text" trims the bytes; "markdown" is
  # prose HTML; "html" is markup the mode made, e.g. a chat card's result.
  defp range_content(t, "markdown"), do: {:html, t |> prose_html() |> wrap_tables()}
  defp range_content(t, "raw"), do: {:text, t}
  defp range_content(t, "html"), do: {:html, t}
  defp range_content(t, _), do: {:text, String.trim(t)}

  defp input_min_byte(buf) do
    with "blocks" <- Compos.Core.Buffer.get_local(buf, "render-mode"),
         name when is_binary(name) <- Compos.Core.Buffer.get_local(buf, "render-input"),
         n when is_integer(n) <- Compos.Core.Buffer.get_local(buf, name) do
      max(n, 0)
    else
      _ -> 0
    end
  end

  # The caret input: the window's text from START to the end, split at
  # point and active region. A point before START draws the caret at the end.
  defp caret_input(_leaf, nil), do: nil

  defp caret_input(leaf, start) do
    source = Map.get(leaf, :rope) || leaf.text
    size = Map.get(leaf, :size) || source_size(source)
    start = start |> min(size) |> max(0)
    live = source_slice(source, start, size)
    live_len = byte_size(live)

    rel =
      if leaf.point >= start do
        (leaf.point - start) |> min(live_len) |> then(&Text.floor_utf8(live, &1))
      else
        live_len
      end

    rest = binary_part(live, rel, live_len - rel)

    {pre, cur, post, cur_len, placeholder?} =
      case String.next_grapheme(rest) do
        nil -> {live, " ", "", 0, true}
        {g, more} -> {binary_part(live, 0, rel), g, more, byte_size(g), false}
      end

    region = input_region_bounds(leaf, start, live, live_len)
    segs = input_segments(live, live_len, rel, cur, cur_len, placeholder?, region)

    %{
      start: start,
      v: Map.get(leaf, :version),
      pre: pre,
      cur: cur,
      post: post,
      segs: segs
    }
  end

  defp input_region_bounds(leaf, start, live, live_len) do
    raw =
      cond do
        is_integer(leaf.mark) and leaf.mark != leaf.point ->
          {min(leaf.mark, leaf.point), max(leaf.mark, leaf.point)}

        Map.get(leaf, :select_all) == true ->
          {start, start + live_len}

        ov =
            Enum.find(Map.get(leaf, :overlays) || [], fn {_s, _e, face} ->
              face == "cua-select-all"
            end) ->
          {s, e, _} = ov
          {s, e}

        true ->
          nil
      end

    case raw do
      {a, b} ->
        rs = (a - start) |> max(0) |> min(live_len) |> then(&Text.floor_utf8(live, &1))
        re = (b - start) |> max(0) |> min(live_len) |> then(&Text.floor_utf8(live, &1))
        if rs < re, do: {rs, re}, else: nil

      nil ->
        nil
    end
  end

  defp input_segments(live, live_len, rel, cur, cur_len, placeholder?, region) do
    cur_reg? =
      case region do
        {rs, re} when not placeholder? -> rel >= rs and rel < re
        _ -> false
      end

    pre_segs = input_slice_segs(live, 0, rel, region)
    cur_seg = [{:cursor, cur, cur_reg?, placeholder?}]
    post_segs = input_slice_segs(live, rel + cur_len, live_len, region)
    pre_segs ++ cur_seg ++ post_segs
  end

  defp input_slice_segs(_live, from, to, _region) when from >= to, do: []

  defp input_slice_segs(live, from, to, nil) do
    [{:text, binary_part(live, from, to - from)}]
  end

  defp input_slice_segs(live, from, to, {rs, re}) do
    ov_s = max(from, rs)
    ov_e = min(to, re)

    if ov_s >= ov_e do
      [{:text, binary_part(live, from, to - from)}]
    else
      before = if from < ov_s, do: [{:text, binary_part(live, from, ov_s - from)}], else: []
      mid = [{:region, binary_part(live, ov_s, ov_e - ov_s)}]
      after_s = if ov_e < to, do: [{:text, binary_part(live, ov_e, to - ov_e)}], else: []
      before ++ mid ++ after_s
    end
  end

  # What the top of a block tree hands down: the list component's buffer
  # and reader place, the caret input, and the completion at point.
  defp blk_ctx(node, active?, completion) do
    %{
      live: true,
      buf: node.buffer,
      follow: Map.get(node, :blocks_follow),
      input: Map.get(node, :blk_input),
      cursor: Map.get(node, :cursor_visible, true),
      completion: active? && completion
    }
  end

  defp block_attrs(attrs) when is_list(attrs) do
    for [name, value] <- attrs,
        is_binary(name) and name in @block_attrs,
        is_binary(value) or is_number(value),
        do: {name, to_string(value)}
  end

  defp block_attrs(_), do: []

  defp pget([{:sym, k}, v | _], k), do: v
  defp pget([_, _ | rest], k), do: pget(rest, k)
  defp pget(_, _), do: nil

  defp falsy(false), do: nil
  defp falsy(v), do: v

  # A table always shrinks to the width it is given, and then clips what
  # does not fit. So the scrollbar must sit on an element OUTSIDE the
  # table. The renderer emits a bare <table>; give each one a box to scroll in.
  defp wrap_tables(html) do
    html
    |> String.replace(~r/<table(?=[\s>])/, ~s(<div class="ag-table"><table))
    |> String.replace("</table>", "</table></div>")
  end

  @doc false
  # Preview folds keep source byte offsets stable. Hidden lines become spaces.
  # A closing fence stays present so the Markdown tree remains valid.
  # A narrowed buffer previews only its narrowed lines. The lines outside
  # turn to spaces of the same length, so every byte keeps its offset and
  # a click on the page still lands on its source.
  defp preview_narrow(%{text: text} = leaf) do
    case Map.get(leaf, :narrow_lines) do
      {first, last} ->
        text
        |> String.split("\n", trim: false)
        |> Enum.with_index()
        |> Enum.map_join("\n", fn {line, index} ->
          if index < first or index > last,
            do: String.duplicate(" ", byte_size(line)),
            else: line
        end)

      _ ->
        text
    end
  end

  defp preview_fold_source("markdown", text, point, mark, hidden) do
    fences = if MapSet.size(hidden) == 0, do: MapSet.new(), else: fence_lines(text)

    folded =
      text
      |> String.split("\n", trim: false)
      |> Enum.with_index()
      |> Enum.map_join("\n", fn {line, index} ->
        if MapSet.member?(hidden, index) and not MapSet.member?(fences, index) do
          String.duplicate(" ", byte_size(line))
        else
          line
        end
      end)

    visible_point = preview_fold_point(text, point, hidden)

    visible_mark =
      if is_integer(mark), do: preview_fold_point(text, mark, hidden), else: mark

    {folded, visible_point, visible_mark}
  end

  defp preview_fold_source(_mode, text, point, mark, _hidden),
    do: {text, point, mark}

  # the line index of every fence delimiter the Markdown grammar finds
  defp fence_lines(text) do
    for {_, s, _} <-
          Compos.Core.TS.ts_query_nif("markdown", text, "(fenced_code_block_delimiter) @d"),
        into: MapSet.new(),
        do: Compos.Core.Text.line_index(text, s)
  end

  defp preview_fold_point(text, point, hidden) do
    line = Compos.Core.Text.line_index(text, point)

    if MapSet.member?(hidden, line) do
      first = preview_first_hidden_line(hidden, line)
      starts = [0 | Enum.map(:binary.matches(text, "\n"), fn {at, _} -> at + 1 end)]
      max(Enum.at(starts, first) - 1, 0)
    else
      point
    end
  end

  defp preview_first_hidden_line(hidden, line) when line > 0 do
    if MapSet.member?(hidden, line - 1),
      do: preview_first_hidden_line(hidden, line - 1),
      else: line
  end

  defp preview_first_hidden_line(_hidden, 0), do: 0

  # The page is Markdown.Html's; the LiveView keeps the parse cache.
  # Parsing a document costs a hundred times what drawing it does, and the
  # tree does not change when the caret moves. So the tree is cached against
  # the buffer's version: a keystroke that moves point redraws and nothing
  # more, and only an edit parses again.
  defp render_preview("markdown" = rm, leaf, pt, mark, faces, cache) do
    {text, pt, mark} =
      preview_fold_source(rm, preview_narrow(leaf), pt, mark, leaf.hidden_lines)

    leaf = %{leaf | text: text}
    key = {leaf.buffer, leaf.version, leaf.hidden_lines, Map.get(leaf, :narrow_lines), leaf.overlays}
    {tree, cache} = md_tree(leaf, key, cache)

    html =
      Compos.Core.Markdown.Html.document(
        leaf.text,
        pt,
        mark,
        faces,
        preview_opts(leaf.buffer) ++
          [
            tree: tree,
            overlays: leaf.overlays,
            whitespace: Compos.Core.Buffer.get_local(leaf.buffer, "whitespace-mode") == true,
            line_numbers: Compos.Core.Buffer.get_local(leaf.buffer, "line-numbers") == "on",
            hidden_lines: leaf.hidden_lines
          ]
      )

    {html, cache}
  end

  defp render_preview(rm, leaf, pt, mark, faces, cache) do
    {text, pt, mark} = preview_fold_source(rm, preview_narrow(leaf), pt, mark, leaf.hidden_lines)
    html = preview_doc(rm, text, pt, mark, faces, leaf.preview_authored, leaf.overlays)
    {if(rm == "html", do: local_images(html, Map.get(leaf, :path)), else: html), cache}
  end

  # The preview writes the page into a frame of the editor's own origin, so a
  # relative image would resolve against the editor. Point each one that names
  # a file beside the page at a signed LocalFile URL instead.
  @local_image ~r/(\s(?:src|href|poster)=["'])([^"'#?:]+?\.(?:png|jpe?g|gif|webp|avif|svg|ico|wav|mp3|m4a|aac|flac|ogg|oga|opus|weba|mp4|m4v|mov|webm))(["'])/i

  # A page that is no file, such as a page a mode draws, still names files
  # by their full path; only a relative name needs the page's own place.
  defp local_images(html, path) do
    dir = if is_binary(path), do: Path.dirname(path)

    Regex.replace(@local_image, html, fn whole, open, rel, close ->
      file =
        cond do
          Path.type(rel) == :absolute -> rel
          dir -> Path.expand(rel, dir)
          true -> nil
        end

      if file && File.regular?(file), do: open <> LocalFile.url(file) <> close, else: whole
    end)
  end

  # What only the web client knows: how a local path becomes a URL the
  # page can load, and how an X post becomes a card.
  defp preview_opts(buffer) do
    [
      base_dir: preview_dir(buffer),
      csv_source: csv_source_reader(buffer),
      local_url: &Compos.Ui.LocalImage.url/1,
      tweet_card: &Compos.Ui.Oembed.card/1
    ]
  end

  @doc """
  A preview page with this client's image and card hooks. Markdown draws
  through `Compos.Core.Markdown.Html.document/5`; an html buffer through
  `Compos.Core.Markdown.Html.html_document/3`.
  """
  def preview_doc(rm, text, point, faces, authored),
    do: preview_doc(rm, text, point, nil, faces, authored, [])

  def preview_doc(rm, text, point, mark, faces, authored),
    do: preview_doc(rm, text, point, mark, faces, authored, [])

  def preview_doc(rm, text, point, mark, faces, authored, overlays),
    do: preview_doc(rm, text, point, mark, faces, authored, overlays, [])

  def preview_doc("markdown", text, point, mark, faces, _authored, overlays, opts) do
    ui = [local_url: &Compos.Ui.LocalImage.url/1, tweet_card: &Compos.Ui.Oembed.card/1]
    opts = Keyword.merge(ui, opts) ++ [overlays: overlays]
    Compos.Core.Markdown.Html.document(text, point, mark, faces, opts)
  end

  def preview_doc(_rm, text, _point, _mark, faces, authored, _overlays, _opts),
    do: Compos.Core.Markdown.Html.html_document(text, faces, authored)

  defp csv_source_reader(buffer) do
    fn target ->
      case File.read(csv_preview_path(buffer, target)) do
        {:ok, text} -> text
        _ -> nil
      end
    end
  end

  defp csv_preview_path(buffer, target), do: Path.expand(target, preview_dir(buffer))

  # The document's own directory. A relative link is written relative to the
  # file it sits in, so that is what it resolves against.
  defp preview_dir(buffer) do
    case Compos.Core.Buffer.path(buffer) do
      path when is_binary(path) -> Path.dirname(path)
      _ -> Compos.Core.Buffer.get_local(buffer, "default-directory") || File.cwd!()
    end
  end

  defp md_tree(leaf, tree_key, cache) do
    case cache[{:md_tree, leaf.id}] do
      {^tree_key, tree} ->
        {tree, cache}

      _ ->
        case Compos.Core.Markdown.Html.parse(leaf.text, leaf.overlays) do
          {:ok, tree} -> {tree, Map.put(cache, {:md_tree, leaf.id}, {tree_key, tree})}
          {:error, _} -> {nil, cache}
        end
    end
  end

  # The mode line's facts, as Scheme built them: a list of (KEY VALUE TONE
  # RANK). A row of another shape is skipped, never a crash in the render.
  defp ml_facts(%{modeline_facts: facts}) when is_list(facts) do
    for [k, v, tone, rank] <- facts,
        do: {to_string(k), to_string(v), to_string(tone), to_string(rank)}
  end

  defp ml_facts(_node), do: []

  # the modeline names the buffer the short way; the tooltip keeps the
  # absolute path. Scheme decides what short means (project.scm).
  # The buffer-name grammar (editor.scm) draws the name: Scheme names the
  # classes and the client draws one span each. A buffer whose dashboard
  # has not synced yet carries no segments, and shows the plain name.
  defp ml_segs(%{modeline_name_segments: segs}) when is_list(segs) do
    for [c, t] <- segs, is_binary(c), is_binary(t), do: {c, t}
  end

  defp ml_segs(_), do: []

  defp ml_bytes(b) when is_integer(b) do
    cond do
      b >= 1_048_576 -> "#{Float.round(b / 1_048_576, 1)} MB"
      b >= 1024 -> "#{Float.round(b / 1024, 1)} kB"
      true -> "#{b} B"
    end
  end

  defp ml_bytes(text) when is_binary(text), do: ml_bytes(Kernel.byte_size(text))

  defp ml_bytes(_), do: "0 B"

  defp pct(%{top: 0, rows: rows, total_lines: total}) when total <= rows, do: "All"
  defp pct(%{top: 0}), do: "Top"
  defp pct(%{top: top, rows: rows, total_lines: total}) when top + rows >= total, do: "Bot"

  defp pct(%{top: top, total_lines: total}),
    do: "#{min(div(top * 100, max(total - 1, 1)), 99)}%"

  # The mode-line format: the buffer's own, else the frame default the
  # chrome carries. Each construct is (NAME ARG ...).
  defp ml_format(node) do
    case Map.get(node, :mode_line_format) do
      [_ | _] = format -> for [name | args] <- format, is_binary(name), do: {name, args}
      _ -> []
    end
  end

  defp ml_arg([text | _]) when is_binary(text), do: text
  defp ml_arg(_), do: ""

  # (position SEGS PTY-SEGS): a terminal draws no lines, so it has its own
  # segments. A segment is (CLASS TEXT); an empty class is a bare text node.
  defp ml_position(args, node) do
    segs = if node.render_mode == "terminal", do: Enum.at(args, 1), else: Enum.at(args, 0)

    for [cls, txt] <- List.wrap(segs), is_binary(cls), is_binary(txt),
        do: {cls, ml_fill(txt, node)}
  end

  # the %-constructs of Emacs's mode-line-format that the view alone knows
  defp ml_fill(text, node) when is_binary(text) do
    Regex.replace(~r/%[Ilcp%]/, text, fn
      "%I" -> ml_bytes(Map.get(node, :size) || node.text)
      "%l" -> to_string(node.line)
      "%c" -> to_string(node.col)
      "%p" -> pct(node)
      "%%" -> "%"
    end)
  end

  defp ml_fill(_text, _node), do: ""

  # popup anchor column in ch units (monospace): graphemes from line start
  # to the completion region start
  defp completion_doc(candidate) do
    case List.keyfind(Map.get(candidate, :facts, []), "Documentation", 0) do
      {_, doc} -> doc
      nil -> "No documentation available."
    end
  end

  defp pop_col(text, line_start, comp_start) do
    len = comp_start |> max(line_start) |> min(byte_size(text))
    text |> binary_part(line_start, len - line_start) |> String.length()
  end

  @doc """
  Render the body of a decorated leaf to static HTML using the editor's own
  block and semantic-line renderers, with isolated lists drawn in place.
  """
  def render_static_body(leaf) when is_map(leaf) do
    %{node: leaf, __changed__: nil}
    |> static_window_body()
    |> Phoenix.HTML.Safe.to_iodata()
    |> IO.iodata_to_binary()
  end

  defp static_window_body(%{node: %{render_mode: "blocks", blk: _}} = assigns) do
    ~M"""
    <c-headerline :if={@node.header_line} class="buffer-header">{@node.header_line}</c-headerline>
    <c-buffer :if={@node.blk_root.tag == "c-buffer"} class={"blocks-view #{@node.blk_root.class}"} style={@node.style} {@node.blk_root.attrs}>
      <c-buffer-scroll class="blocks-scroll"><.blk
          :for={{b, input?} <- Enum.zip(@node.blk, @node.blk_inputs)}
          b={b}
          line={@node.blk_line}
          win={@node.id}
          ctx={static_blk_ctx(@node, input?)}
        /></c-buffer-scroll>
    </c-buffer>
    <.dynamic_tag :if={@node.blk_root.tag != "c-buffer"} tag_name={@node.blk_root.tag} class={"blocks-view #{@node.blk_root.class}"} style={@node.style} {@node.blk_root.attrs}>
      <c-buffer-scroll class="blocks-scroll"><.blk
          :for={{b, input?} <- Enum.zip(@node.blk, @node.blk_inputs)}
          b={b}
          line={@node.blk_line}
          win={@node.id}
          ctx={static_blk_ctx(@node, input?)}
        /></c-buffer-scroll>
    </.dynamic_tag>
    <c-footerline :if={@node.footer_line || Map.get(@node, :footer_line_blocks)} class="buffer-footer">
      <.blk :for={b <- Map.get(@node, :footer_line_blocks) || []} b={block_view(b)} line={-1} win={@node.id} ctx={%{live: false}} />
      {@node.footer_line}
    </c-footerline>
    """
  end

  defp static_window_body(assigns) do
    ~M"""
    <c-headerline :if={@node.header_line} class="buffer-header">{@node.header_line}</c-headerline>
    <.dynamic_tag tag_name={block_root(Map.get(@node, :text_root)).tag}
      {block_root(Map.get(@node, :text_root)).attrs}
      class={"buf #{if Map.get(@node, :client_scroll?, false), do: "client-scroll"}"}
      style={@node.style}
      data-visual-lines={to_string(Map.get(@node, :visual_line_mode, false))}
      data-hl-line={to_string(Map.get(@node, :hl_line, true))}
      data-ws={to_string(Compos.Core.Display.whitespace?(@node))}
    >
      <%= for group <- semantic_line_groups(Map.get(@node, :lines, []), Map.get(@node, :semantic_records)) do %>
      <%= if group.direct do %>
        <.dynamic_tag :for={ln <- group.lines} tag_name={group.tag} {group.attrs}
          class={"line line-content semantic-direct #{ln.row} #{if ln.current, do: "hl-line"} #{if ln.selected, do: "selected-line"}"}
          data-s={ln.start} data-line={ln.num} {[{"selected", to_string(ln.current)}]}><.semantic_line id_prefix={"ov-#{@node.id}-#{ln.num}"} segs={ln.segs} start={ln.start} fields={group.fields} base={@node.buffer} win={@node.id} direct={true} /></.dynamic_tag>
      <% else %>
      <%= if group.grouped do %>
      <.dynamic_tag tag_name={group.tag} class="semantic-record" style="display: contents" {group.attrs}>
      <c-line
        :for={ln <- group.lines}
        class={"line #{ln.row} #{if ln.current, do: "hl-line"} #{if ln.selected, do: "selected-line"}"}
        data-s={ln.start}
      >
        <c-linenum class="linenum">{ln.num}</c-linenum>
        <c-line-content class="line-content"><.semantic_line id_prefix={"ov-#{@node.id}-#{ln.num}"} segs={ln.segs} start={ln.start} fields={group.fields} base={@node.buffer} win={@node.id} /><br :if={ln.segs == []} class="empty-row" /></c-line-content>
      </c-line>
      </.dynamic_tag>
      <% else %>
      <c-line
        :for={ln <- group.lines}
        class={"line #{ln.row} #{if ln.current, do: "hl-line"} #{if ln.selected, do: "selected-line"}"}
        data-s={ln.start}
      >
        <c-linenum class="linenum">{ln.num}</c-linenum>
        <c-line-content class="line-content"><.semantic_line id_prefix={"ov-#{@node.id}-#{ln.num}"} segs={ln.segs} start={ln.start} fields={group.fields} base={@node.buffer} win={@node.id} /><br :if={ln.segs == []} class="empty-row" /></c-line-content>
      </c-line>
      <% end %>
      <% end %>
      <% end %>
    </.dynamic_tag>
    <c-footerline :if={@node.footer_line || Map.get(@node, :footer_line_blocks)} class="buffer-footer">
      <.blk :for={b <- Map.get(@node, :footer_line_blocks) || []} b={block_view(b)} line={-1} win={@node.id} ctx={%{live: false}} />
      {@node.footer_line}
    </c-footerline>
    """
  end

  defp static_blk_ctx(node, input?) do
    base = %{
      live: false,
      buf: node.buffer,
      follow: Map.get(node, :blocks_follow),
      cursor: false,
      completion: nil
    }

    if input?, do: Map.put(base, :input, Map.get(node, :blk_input)), else: base
  end

  @impl true
  def render(assigns), do: Compos.Ui.Representation.live(__MODULE__, assigns)

end
