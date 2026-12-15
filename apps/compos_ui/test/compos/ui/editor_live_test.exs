defmodule Compos.Ui.EditorLiveTest do
  use ExUnit.Case

  import Phoenix.ConnTest
  import Phoenix.LiveViewTest

  @endpoint Compos.Ui.Endpoint

  defp keys(view, specs) do
    Enum.each(specs, fn k -> view |> element("#editor") |> render_hook("key", %{"k" => k}) end)
    render(view)
  end

  defp type(view, str), do: keys(view, String.graphemes(str))

  # The panel is debounced (which-key-idle-delay), so it is NOT in the first
  # render after a prefix. Press, then wait for it the way a reader does.
  # NOT `html =~ "which-key"`: the stylesheet carries that string inside a
  # :has() selector, so a text match is true whether the panel is there or
  # not. Ask for the element.
  defp which_key_up?(view), do: has_element?(view, ".which-key .wk-title")

  # The page as elements. A test reads what the reader is shown, by selector,
  # never by matching copy or markup in the rendered string.
  defp page(view), do: view |> render() |> LazyHTML.from_fragment()

  defp texts(view, selector),
    do: view |> page() |> LazyHTML.query(selector) |> Enum.map(&String.trim(LazyHTML.text(&1)))

  defp attrs(view, selector, name),
    do: view |> page() |> LazyHTML.query(selector) |> LazyHTML.attribute(name)

  defp count(view, selector), do: view |> page() |> LazyHTML.query(selector) |> Enum.count()

  defp frame_id(view), do: view |> attrs("#editor", "data-frame") |> hd()

  # a document preview ships its page base64 in data-doc; read it as a document
  defp preview(view) do
    view |> attrs("iframe.html-preview", "data-doc") |> hd() |> Base.decode64!() |> LazyHTML.from_document()
  end

  defp preview_has?(view, selector, text \\ nil) do
    view
    |> preview()
    |> LazyHTML.query(selector)
    |> Enum.any?(&(text == nil or String.contains?(LazyHTML.text(&1), text)))
  end

  defp preview_shows?(view, text), do: preview_has?(view, "body", text)

  defp which_key(view, specs, tries \\ 60) do
    keys(view, specs)
    wait_for_which_key(view, tries)
  end

  defp wait_for_which_key(view, 0), do: render(view)

  defp wait_for_which_key(view, tries) do
    if which_key_up?(view) do
      render(view)
    else
      Process.sleep(25)
      wait_for_which_key(view, tries - 1)
    end
  end

  setup do
    Compos.Core.Editor.minibuffer_close()
    Compos.Core.Editor.completion_dismiss()
    Compos.Core.Editor.set_pending([])
    Compos.Core.Editor.set_total_rows(40)
    {:ok, _} = Compos.Core.Session.eval("(test-one-window!)")
    Compos.Core.Editor.set_window_buffer("ui-test-#{System.unique_integer([:positive])}")
    {:ok, conn: build_conn()}
  end

  # the echo area, the notices and the keycast sit between the header line
  # and the windows: they are always drawn so the windows never move
  test "mounts the frame modeline above and the buffer modeline below", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/")
    assert has_element?(view, "#editor > .echo-bar ~ .windows")
    refute has_element?(view, "#editor > .windows ~ .echo-bar")
    assert has_element?(view, ".window > .modeline:last-child")
    refute has_element?(view, ".window > .modeline:not(:last-child)")
    assert has_element?(view, ~s(.window[data-buffer^="ui-test-"]))
  end

  # the frame header line carries no file path since 624b8b4f5 (a path is a
  # fact on the buffer); the prompt's input row still names the file
  test "a prompt's input row shows the active file's full path", %{conn: conn} do
    root = Path.join(System.tmp_dir!(), "compos-frame-path-#{System.unique_integer([:positive])}")
    path = Path.join(root, "notes.txt")
    File.mkdir_p!(root)
    File.write!(path, "notes\n")
    on_exit(fn -> File.rm_rf!(root) end)

    {:ok, _} = Compos.Core.Session.eval(~s{(visit "#{path}")})
    {:ok, view, _html} = live(conn, "/")

    refute has_element?(view, ".echo-bar .ml-frame-path")

    keys(view, ["C-x", "C-f"])
    assert has_element?(view, ".mb-input-row .ml-frame-path", path)
  end

  test "an instance accent renders a named frame indicator", %{conn: conn} do
    old_name = Application.get_env(:compos_core, :name)
    old_accent = Application.get_env(:compos_core, :accent)
    Application.put_env(:compos_core, :name, "code")
    Application.put_env(:compos_core, :accent, "#3f7cac")

    on_exit(fn ->
      restore_env(:name, old_name)
      restore_env(:accent, old_accent)
    end)

    {:ok, view, _html} = live(conn, "/")

    assert has_element?(view, ~s(#editor.instance-identified[data-instance="code"]))
    assert has_element?(view, ~s(#editor[style*="--instance-accent: #3f7cac"]))
  end

  test "an invalid instance accent does not enter CSS", %{conn: conn} do
    old_accent = Application.get_env(:compos_core, :accent)
    Application.put_env(:compos_core, :accent, "red; display: none")
    on_exit(fn -> restore_env(:accent, old_accent) end)

    {:ok, view, _html} = live(conn, "/")

    refute has_element?(view, "#editor.instance-identified")
    refute has_element?(view, ~s(#editor[style*="--instance-accent"]))
  end

  test "a window applies its buffer group color", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/")
    buf = Compos.Core.Editor.current_buffer()
    Compos.Core.Buffer.set_local(buf, "modeline-cache", [{:sym, "group-color"}, "#9b6ab3"])

    assert has_element?(view, ~s([style*="--buffer-group-color: #9b6ab3"]))
  end

  # the group pin moved from the mode line to the window's header line
  # (968c25458): it shows only for a buffer whose group is not the frame's
  test "a buffer from another group pins that group in its header line", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/")
    frame = frame_id(view)
    buf = Compos.Core.Editor.render_state(frame).tree.buffer
    {:ok, _} = Compos.Core.Session.eval(~s{(set-mode! "morg-mode")})
    Compos.Core.Editor.set_frame_group_style("pinned-group ", "#9b6ab3", frame)

    Compos.Core.Buffer.set_local(buf, "modeline-cache", [{:sym, "group"}, "other-group"])
    assert eventually(fn -> has_element?(view, ~s(.dash-persistent[data-pin="other-group"])) end)

    Compos.Core.Buffer.set_local(buf, "modeline-cache", [{:sym, "group"}, "pinned-group"])
    assert eventually(fn -> has_element?(view, ".dash-persistent:not([data-pin])") end)
  end

  defp restore_env(key, nil), do: Application.delete_env(:compos_core, key)
  defp restore_env(key, value), do: Application.put_env(:compos_core, key, value)

  test "caret browsing keeps the cursor visible on a blank line", %{conn: conn} do
    buf = Compos.Core.Editor.current_buffer()
    Compos.Core.Buffer.insert(buf, "\ntext")
    Compos.Core.Buffer.set_read_only(buf, true)
    Compos.Core.Buffer.goto(buf, 0)
    assert {:ok, _} = Compos.Core.Session.eval(~s{(enable-minor-mode! "#{buf}" "caret-browsing-mode")})

    {:ok, view, _html} = live(conn, "/")

    assert has_element?(view, ".cursor")
  end

  test "an inactive editable buffer shows its point", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/")
    frame = frame_id(view)
    buf = "ui-inactive-#{System.unique_integer([:positive])}"
    Compos.Core.Editor.set_window_buffer(buf, frame)
    Compos.Core.Buffer.insert(buf, "inactive point")
    Compos.Core.Editor.split(:h, 0.5, frame)
    Compos.Core.Editor.other_window(frame)

    Compos.Core.Editor.set_window_buffer(
      "ui-active-#{System.unique_integer([:positive])}",
      frame
    )

    assert has_element?(view, ".window.inactive .cursor")
    assert has_element?(view, ".window.active .cursor")
    refute has_element?(view, ".window.active .buf[contenteditable]")
    assert has_element?(view, ".window.active .buf[data-editable=true]")
  end

  test "narrowing clips both boundaries without fold ellipses", %{conn: conn} do
    buf = Compos.Core.Editor.current_buffer()

    text =
      "# morg-boundary-parent-9x\nmorg-prefix-only-9x\n## morg-chosen-9x\nmorg-inside-only-9x\n## morg-boundary-next-9x\nmorg-after-only-9x\n"

    :ok = Compos.Core.Buffer.insert(buf, text, source: :editor)
    {start, _} = :binary.match(text, "## morg-chosen-9x")
    {stop, _} = :binary.match(text, "## morg-boundary-next-9x")
    :ok = Compos.Core.Buffer.narrow(buf, start, stop)

    {:ok, view, _html} = live(conn, "/")

    assert has_element?(view, ".window .buf", "morg-chosen-9x")
    assert has_element?(view, ".window .buf", "morg-inside-only-9x")
    refute has_element?(view, ".window .buf", "morg-boundary-parent-9x")
    refute has_element?(view, ".window .buf", "morg-prefix-only-9x")
    refute has_element?(view, ".window .buf", "morg-boundary-next-9x")
    refute has_element?(view, ".window .buf", "morg-after-only-9x")
    refute has_element?(view, ".f-fold-marker")
  end

  test "a terminal renders a direct PTY surface instead of transcript lines", %{conn: conn} do
    buf = Compos.Core.Editor.current_buffer()
    Compos.Core.Buffer.set_local(buf, "render-mode", "terminal")
    Compos.Core.Buffer.insert(buf, "rails transcript stays readable", source: :process)

    {:ok, view, _html} = live(conn, "/")

    assert has_element?(view, ~s(.terminal-view[phx-hook="Terminal"][data-buffer="#{buf}"]))
    refute has_element?(view, ".window", "rails transcript stays readable")
    assert Compos.Core.Buffer.text(buf) == "rails transcript stays readable"
  end

  # The chord reaches the editor, not the PTY: the switcher opens, and
  # typing narrows it. The switcher is opened by its own command, never
  # by a key — a binding is a preference and it moves.
  test "an editor chord from a terminal completes through the switcher", %{conn: conn} do
    terminal = Compos.Core.Editor.current_buffer()
    target = "terminal-switch-target-#{System.unique_integer([:positive])}"
    Compos.Core.Buffer.set_local(terminal, "render-mode", "terminal")
    Compos.Core.create_buffer(target)
    {:ok, _} = Compos.Core.Session.eval(~s{(global-set-key "<f8>" "switch-to-buffer")})

    on_exit(fn ->
      Compos.Core.Session.eval(~s{(global-unset-key "<f8>")})
      Compos.Core.kill_buffer(target)
    end)

    {:ok, view, _html} = live(conn, "/")
    # the switcher is the *switch* buffer in a window of its own
    switcher = ~s(.window[data-buffer="*switch*"])
    keys(view, ["<f8>"])
    assert has_element?(view, switcher)

    type(view, target)
    assert has_element?(view, switcher, target)

    keys(view, ["RET"])
    refute has_element?(view, switcher)
    assert Compos.Core.Editor.current_buffer() == target
  end

  # Any click in a preview iframe moves focus into the iframe, and the blur
  # relay answers with a win-only mouse event — for a right click too. A
  # window selection is not a click on text, so it must keep the region.
  test "a win-only mouse event keeps the region, a text click clears it", %{conn: conn} do
    buf = Compos.Core.Editor.current_buffer()

    {:ok, _} =
      Compos.Core.Session.eval(
        ~s{(begin (switch-to-buffer! "#{buf}") (insert! "alpha beta") (set-mark! 2) (goto-char! 7))}
      )

    win = Compos.Core.Editor.render_state() |> Map.get(:tree) |> Map.get(:id)
    {:ok, view, _html} = live(conn, "/")

    view |> element("#editor") |> render_hook("mouse", %{"win" => win})
    assert {:ok, "2"} = Compos.Core.Session.eval("(mark)")

    view |> element("#editor") |> render_hook("mouse", %{"win" => win, "line" => 0, "col" => 1})
    assert {:ok, cleared} = Compos.Core.Session.eval("(mark)")
    assert cleared in [false, "#f"]
  end

  # the client measures where the visual rows begin and sends the map;
  # the editor keeps it for Scheme and draws nothing for it
  test "a wrap map is kept for the window it names", %{conn: conn} do
    win = Compos.Core.Editor.render_state() |> Map.get(:tree) |> Map.get(:id)
    {:ok, view, _html} = live(conn, "/")
    # the page names what the map measures: the buffer version and the
    # start byte of every line
    assert has_element?(view, ".window .buf[data-v]")
    assert has_element?(view, ~s(.window .buf .line[data-s="0"]))

    view
    |> element("#editor")
    |> render_hook("wrap_map", %{"maps" => %{"#{win}" => %{"v" => 7, "r" => [0, 5, 10]}}})

    assert {:ok, "7"} = Compos.Core.Session.eval("(car (window-wrap-map #{win}))")
    assert {:ok, "(0 5 10)"} = Compos.Core.Session.eval("(cadr (window-wrap-map #{win}))")

    # a window nobody measured has no map
    assert {:ok, "#f"} = Compos.Core.Session.eval("(window-wrap-map 999999)")
  end

  test "a worktree buffer renders its persistent header and attention frame", %{conn: conn} do
    buf = Compos.Core.Editor.current_buffer()

    {:ok, _} =
      Compos.Core.Session.eval(
        ~s{(begin (buffer-set-local! "#{buf}" 'header-line "WORKTREE a1 · UNMERGED") (buffer-set-local! "#{buf}" 'window-class "workspace-pending"))}
      )

    {:ok, view, _html} = live(conn, "/")

    assert has_element?(view, ".window .buffer-header", "WORKTREE a1 · UNMERGED")
    assert has_element?(view, ".window.workspace-pending")
  end

  test "a workspace daemon renders one frame-wide worktree bar", %{conn: conn} do
    old_root = Application.get_env(:compos_core, :workspace_root)
    old_name = Application.get_env(:compos_core, :name)
    old_project = Application.get_env(:compos_core, :workspace_project)
    old_workspace_name = Application.get_env(:compos_core, :workspace_name)
    Application.put_env(:compos_core, :workspace_root, "/tmp/compos-worktrees/a1")
    Application.put_env(:compos_core, :name, "worktree-a1")
    Application.put_env(:compos_core, :workspace_project, "compos")
    Application.put_env(:compos_core, :workspace_name, "workspace prompts")

    on_exit(fn ->
      if old_root,
        do: Application.put_env(:compos_core, :workspace_root, old_root),
        else: Application.delete_env(:compos_core, :workspace_root)

      if old_name,
        do: Application.put_env(:compos_core, :name, old_name),
        else: Application.delete_env(:compos_core, :name)

      if old_project,
        do: Application.put_env(:compos_core, :workspace_project, old_project),
        else: Application.delete_env(:compos_core, :workspace_project)

      if old_workspace_name,
        do: Application.put_env(:compos_core, :workspace_name, old_workspace_name),
        else: Application.delete_env(:compos_core, :workspace_name)
    end)

    {:ok, view, _html} = live(conn, "/")

    assert count(view, ".workspace-bar") == 1
    assert has_element?(view, ".workspace-bar .workspace-bar-kind", "WORKTREE")
    assert has_element?(view, ".workspace-bar strong", "compos / workspace prompts")
    assert has_element?(view, ".workspace-bar .workspace-bar-port", "PORT 4046")
    assert has_element?(view, ".workspace-bar .workspace-bar-root", "/tmp/compos-worktrees/a1")
  end

  test "a raw buffer publishes visual-line mode to the client", %{conn: conn} do
    buf = Compos.Core.Editor.current_buffer()

    {:ok, _} =
      Compos.Core.Session.eval(~s{(buffer-set-local! "#{buf}" 'visual-line-mode #t)})

    {:ok, view, _html} = live(conn, "/")

    assert has_element?(view, ~s(.window .buf[data-visual-lines="true"]))
  end

  test "typing renders into the buffer", %{conn: conn} do
    {:ok, view, _} = live(conn, "/")
    type(view, "hello")
    assert has_element?(view, ".window.active .buf", "hello")
    assert has_element?(view, ~s(.window.active .ml-pos[line="1"][column="5"]))
  end

  test "markdown preview updates a stable iframe without navigating srcdoc", %{conn: conn} do
    buf = Compos.Core.Editor.current_buffer()
    Compos.Core.Buffer.append(buf, "# Stable preview\n", source: :editor)
    {:ok, _} = Compos.Core.Session.eval(~s{(buffer-set-local! "#{buf}" 'render-mode "markdown")})

    {:ok, view, _} = live(conn, "/")

    assert has_element?(view, ~s(iframe.html-preview[id^="prev-"][data-doc]))
    refute has_element?(view, "iframe[srcdoc]")
    assert preview_has?(view, "h1", "Stable preview")
  end

  test "inline code is monospaced in the in-place Markdown preview", %{conn: conn} do
    buf = "ui-preview-code-#{System.unique_integer([:positive])}.md"
    Compos.Core.Editor.set_window_buffer(buf)
    Compos.Core.Buffer.append(buf, "Use `group-add` here.\n", source: :editor)

    {:ok, _} =
      Compos.Core.Session.eval(
        ~s{(begin (set-mode! "morg-mode") (enable-minor-mode! "#{buf}" "preview-mode"))}
      )

    {:ok, view, _} = live(conn, "/")

    assert has_element?(view, ".window .buf .f-morg-code", "group-add")
    # one face, once: the source view's own code face is off while preview paints
    assert has_element?(view, ~s(.window .buf c-text[class="f-morg-code"]), "group-add")

    # the face stylesheet is what makes it monospaced
    faces = view |> texts("#editor > style") |> Enum.join("\n")
    assert faces =~ "--morg-code-family:'IBM Plex Mono',ui-monospace,Menlo,monospace;"
    assert faces =~ "font-family:var(--morg-code-family);"
  end

  test "TAB folds a Morg block in preview mode", %{conn: conn} do
    buf = Compos.Core.Editor.current_buffer()
    text = "before\n\n```scheme\nsecret body\n```\n\nafter\n"
    Compos.Core.Buffer.append(buf, text, source: :editor)

    {:ok, _} =
      Compos.Core.Session.eval(
        ~s{(begin (set-mode! "morg-mode") (buffer-set-local! "#{buf}" 'preview-renderer "markdown") (enable-minor-mode! "#{buf}" "preview-mode"))}
      )

    :ok = Compos.Core.Buffer.goto(buf, :binary.match(text, "secret body") |> elem(0))
    {:ok, view, _html} = live(conn, "/")
    frame = frame_id(view)

    assert preview_shows?(view, "secret body")

    keys(view, ["TAB"])
    assert Compos.Core.Buffer.hidden(buf) != []
    leaf = Compos.Core.Editor.render_state(frame).tree
    assert leaf.hidden_lines != MapSet.new()
    refute preview_shows?(view, "secret body")
    refute preview_has?(view, "pre[data-src]")
    assert preview_shows?(view, "after")

    keys(view, ["TAB"])
    assert Compos.Core.Buffer.hidden(buf) == []
    assert preview_shows?(view, "secret body")
  end

  test "a preview point update lets TAB fold a Morg heading", %{conn: conn} do
    buf = Compos.Core.Editor.current_buffer()
    text = "# top\ntop section prose\n## child\nchild section prose\n# next\n"
    Compos.Core.Buffer.append(buf, text, source: :editor)

    {:ok, _} =
      Compos.Core.Session.eval(
        ~s{(begin (set-mode! "morg-mode") (buffer-set-local! "#{buf}" 'preview-renderer "markdown") (enable-minor-mode! "#{buf}" "preview-mode"))}
      )

    {:ok, view, _html} = live(conn, "/")
    assert preview_shows?(view, "child section prose")

    win = Compos.Core.Editor.render_state().tree.id

    view
    |> element("#editor")
    |> render_hook("preview_goto_pos", %{"win" => win, "pos" => 2})

    assert Compos.Core.Buffer.point(buf) == 2
    keys(view, ["TAB"])

    assert Compos.Core.Buffer.hidden(buf) != []
    refute preview_shows?(view, "top section prose")
    refute preview_shows?(view, "child section prose")
    assert preview_shows?(view, "next")
  end

  test "an HTML preview click maps to source and the normal key path edits it", %{conn: conn} do
    buf = Compos.Core.Editor.current_buffer()
    Compos.Core.Buffer.insert(buf, "<p>alpha beta</p>", source: :editor)
    Compos.Core.Buffer.set_local(buf, "render-mode", "html")

    {:ok, view, _html} = live(conn, "/")
    frame = frame_id(view)
    win = Compos.Core.Editor.render_state(frame) |> Map.get(:tree) |> Map.get(:id)

    view
    |> element("#editor")
    |> render_hook("preview_goto", %{
      "win" => win,
      "before" => "alpha ",
      "after" => "beta",
      "wb" => "",
      "wa" => "beta",
      "nth" => 0,
      "wn" => 0,
      "dir" => 0
    })

    assert Compos.Core.Buffer.point(buf) == 9
    keys(view, ["X"])
    assert Compos.Core.Buffer.text(buf) == "<p>alpha Xbeta</p>"

    Compos.Core.Buffer.set_read_only(buf, true)
    keys(view, ["Y"])
    assert Compos.Core.Buffer.text(buf) == "<p>alpha Xbeta</p>"
    assert Compos.Core.Buffer.get_local(buf, "render-mode") == "html"
  end

  test "a Morg CSV source preview does not read its tangle file", %{conn: conn} do
    dir = Path.join(System.tmp_dir!(), "compos-csv-preview-#{System.unique_integer([:positive])}")
    document = Path.join(dir, "notes.md")
    csv = Path.join(dir, "data.csv")
    File.mkdir_p!(dir)
    File.write!(document, "```csv :tangle data.csv\nstale_header,value\nstale_row,1\n```\n")
    File.write!(csv, "fresh_header,value\nfresh_row,2\n")
    {:ok, ^document} = Compos.Core.open_file(document)

    on_exit(fn ->
      Compos.Core.kill_buffer(document)
      File.rm_rf!(dir)
    end)

    Compos.Core.Editor.set_window_buffer(document)
    Compos.Core.Buffer.set_local(document, "render-mode", "markdown")
    Compos.Core.Buffer.set_local(document, "preview-engine", "earmark")

    {:ok, view, _} = live(conn, "/")
    assert preview_shows?(view, "stale_header")
    assert preview_shows?(view, "stale_row")
    refute preview_shows?(view, "fresh_header")
    refute preview_shows?(view, "fresh_row")
  end

  test "a plain input prompt renders as the minibuffer panel", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/")

    assert {:ok, _} =
             Compos.Core.Session.eval(
               ~S|(read-string "Reply: " (lambda (value) value))|
             )

    assert has_element?(
             view,
             ".mb-modal-layer .mb-panel:not(.palette)[role=dialog][aria-modal=true]"
           )

    assert has_element?(view, ".mb-panel .mb-input-row .prompt", "Reply:")
    refute has_element?(view, ".window .mb-panel")
    keys(view, ["C-g"])
  end

  test "a prompt with 'anchor #t renders inside the active window and submits", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/")

    assert {:ok, _} =
             Compos.Core.Session.eval(
               ~S|(begin (define t--mb-reply #f) (read-string "Reply: " (lambda (value) (set! t--mb-reply value)) 'anchor #t))|
             )

    assert has_element?(
             view,
             ".window.active .mb-panel.mb-geom-window:not(.palette)[role=dialog][aria-modal=true]"
           )

    assert has_element?(view, ".window.active .mb-panel.mb-geom-window .mb-input-row .prompt", "Reply:")
    refute has_element?(view, ".mb-modal-layer .mb-panel")
    refute has_element?(view, ".window.active .mb-panel.mb-geom-window #mb-label-row")

    type(view, "hello")
    keys(view, ["RET"])
    refute has_element?(view, ".mb-panel")
    assert Compos.Core.Session.eval("t--mb-reply") == {:ok, ~s("hello")}
  end

  test "a window-anchored prompt renders only in its split window and cycles to the frame", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/")
    assert {:ok, _} = Compos.Core.Session.eval(~S|(split-window! 'h 0.5)|)

    assert {:ok, _} =
             Compos.Core.Session.eval(
               ~S|(read-string "Note: " (lambda (value) value) 'anchor (window-buffer (active-window)))|
             )

    assert has_element?(view, ".window.active .mb-panel.mb-geom-window .prompt", "Note:")
    refute has_element?(view, ".window.inactive .mb-panel")
    refute has_element?(view, ".mb-modal-layer .mb-panel")

    assert {:ok, _} = Compos.Core.Session.eval(~S|(run-command "minibuffer-cycle-shape")|)
    assert has_element?(view, ".mb-modal-layer .mb-panel.mb-geom-minibuffer .prompt", "Note:")
    refute has_element?(view, ".window .mb-panel")

    keys(view, ["C-g"])
  end
  test "a prompt draws point in the window it came from", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/")

    # the server always owns the caret and marks the current row
    assert has_element?(view, ".window.active .buf .line.hl-line")

    assert {:ok, _} =
             Compos.Core.Session.eval(
               ~S|(read-string "Reply: " (lambda (value) value))|
             )

    # the browser stops syncing the caret while a prompt owns the keyboard
    # (layouts.ex syncEditable), so the server draws point again — without
    # this a preview that moves point (imenu) lands invisibly
    assert has_element?(view, ".window.active .buf .line.hl-line")
    keys(view, ["C-g"])
  end

  test "imenu draws the definition the highlight is on", %{conn: conn} do
    buf = "zz-imenu-ui-#{System.unique_integer([:positive])}.py"
    Compos.Core.Editor.set_window_buffer(buf)
    Compos.Core.Buffer.append(buf, "def alpha():\n    return 1\n\ndef beta():\n    return 2\n")
    Compos.Core.Buffer.goto(buf, 0)

    {:ok, view, _html} = live(conn, "/")

    assert {:ok, _} = Compos.Core.Session.eval(~S|(run-command "imenu")|)
    assert has_element?(view, ".mb-panel .mb-input-row .prompt", "Imenu:")

    # stepping the highlight is the preview: point lands on the definition
    # in the window the prompt came from, and the row it marks is the one
    # the reader is looking at
    keys(view, ["C-n", "C-n"])
    assert has_element?(view, ".window.active .buf .line.hl-line", "def beta")

    keys(view, ["C-g"])
    Compos.Core.Session.eval(~s|(buffer-kill! "#{buf}")|)
  end

  test "minibuffer shows on M-x with selectable candidates", %{conn: conn} do
    {:ok, view, _} = live(conn, "/")
    keys(view, ["M-x"])
    assert has_element?(view, ".mb-input-row .prompt", "M-x")
    assert has_element?(view, ".mb-cand.selected")
    refute has_element?(view, "#mb-label-row [data-pick]")
    refute has_element?(view, ".mb-tabs-hint")

    # candidate order is recency-first, so filter before asserting a name
    type(view, "backwardchar")
    assert has_element?(view, ".mb-cand", "backward-char")
    keys(view, ["C-g"])
  end

  test "a click on a minibuffer row takes that row", %{conn: conn} do
    {:ok, view, _} = live(conn, "/")

    open = fn opts ->
      assert {:ok, _} =
               Compos.Core.Session.eval("""
               (begin (define t--mb-clicked #f)
                 (minibuffer-read* "Choose: " '("one" ("rest" "" "separator") "two" "three")
                   (list (list 'confirm (lambda (v) (set! t--mb-clicked v))) #{opts})))
               """)
    end

    for label <- ["three", "one"] do
      open.("")
      view |> element(".mb-cand", label) |> render_click()
      refute has_element?(view, ".mb-panel")
      assert Compos.Core.Session.eval("t--mb-clicked") == {:ok, inspect(label)}
    end

    # the prompt line holds the selection: a click still takes the row
    open.("(list 'preselect 'prompt) (list 'complete (lambda (input sel) (list sel '())))")
    refute has_element?(view, ".mb-cand.selected")
    view |> element(".mb-cand", "one") |> render_click()
    assert Compos.Core.Session.eval("t--mb-clicked") == {:ok, inspect("one")}
  end

  test "a click on a minibuffer tab goes to that tab", %{conn: conn} do
    {:ok, view, _} = live(conn, "/")

    assert {:ok, _} =
             Compos.Core.Session.eval("""
             (begin (define t--mb-tab #f)
               (minibuffer-read-preview "Choose: " '("one") (lambda (s) s) (lambda (v) v) (lambda () #f))
               (minibuffer-tabbed! '((a "Alpha") (sep "") (b "Beta") (c "Gamma")) 'a
                 (lambda (id) (set! t--mb-tab (symbol->string id)))))
             """)

    assert has_element?(view, "#mb-label-row[phx-hook='MbHtml'] .c-tab-on[data-pick='Alpha']")
    view |> element("#mb-label-row") |> render_hook("mb_tab", %{"label" => "Gamma"})
    assert Compos.Core.Session.eval("t--mb-tab") == {:ok, inspect("c")}
    assert has_element?(view, ".c-tab-on[data-pick='Gamma']")
    keys(view, ["C-g"])
  end

  test "minibuffer styles select their declared geometry", %{conn: conn} do
    {:ok, view, _} = live(conn, "/")

    assert {:ok, _} =
             Compos.Core.Session.eval(
               ~S|(minibuffer-read* "Choose: " '("one") (list (list 'style "modal")))|
             )

    assert has_element?(view, ".mb-panel.palette.mb-geom-modal")
    keys(view, ["C-g"])

    assert {:ok, _} =
             Compos.Core.Session.eval(
               ~S|(minibuffer-read* "Choose: " '("one") (list (list 'style "popup")))|
             )

    assert has_element?(view, ".mb-panel.mb-geom-panel:not(.palette)")
    keys(view, ["C-g"])
  end

  test "which-key renders on C-x, after the idle delay", %{conn: conn} do
    {:ok, view, _} = live(conn, "/")
    # what it must show is A PANEL after the delay, never a particular
    # binding: a binding is a preference and moves.
    which_key(view, ["C-x"])
    assert which_key_up?(view)

    keys(view, ["C-g"])
  end

  # show-keys.scm labels what the page casts; the page draws it as given.
  test "show-keys-mode casts labelled keys and the pending prefix", %{conn: conn} do
    {:ok, _} = Compos.Core.Session.eval("(require 'show-keys)")
    {:ok, _} = Compos.Core.Session.eval("(customize-set! 'show-keys-mode #t)")
    on_exit(fn -> Compos.Core.Session.eval("(begin (customize-set! 'show-keys-mode #f) (show-keys--clear! #f))") end)
    {:ok, view, _} = live(conn, "/")

    keys(view, ["C-f"])
    assert has_element?(view, ".keycast-entry .keycast-keys", "⌃F")

    keys(view, ["C-x"])
    assert has_element?(view, ".keycast-pending .keycast-keys", "⌃X")

    # a prefix that ends draws no pending label, whatever the chrome holds
    Compos.Core.Editor.set_pending([])
    refute has_element?(view, ".keycast-pending")
  end

  # The debounce is what makes a fast chord free. Hiding the panel with CSS
  # after rendering it was not one: the browser still built its rows on the
  # first key of every chord, so C-x b drew the whole C-x panel and threw it
  # away. The first render after a prefix must carry no panel at all.
  test "a prefix key draws no which-key panel until the delay passes", %{conn: conn} do
    {:ok, view, _} = live(conn, "/")

    keys(view, ["C-x"])
    refute which_key_up?(view), "the panel must not be built before the delay"

    keys(view, ["C-g"])
  end

  test "a completed chord never draws the panel", %{conn: conn} do
    {:ok, view, _} = live(conn, "/")

    # C-x b is the chord this cost was paid on every time
    keys(view, ["C-x", "b"])
    refute which_key_up?(view), "a completed chord draws no panel"
    # long enough that a timer armed by C-x would have fired
    Process.sleep(700)
    refute which_key_up?(view), "and the armed timer must not draw one later"

    keys(view, ["C-g"])
  end

  test "which-key renders ordered modifier groups with filter metadata", %{conn: conn} do
    # the keys go in the buffer the page's own frame shows: the panel reads
    # that frame, and the last active frame may be another test's
    {:ok, view, _} = live(conn, "/")
    {:ok, quoted} = Compos.Core.Session.eval("(current-buffer)", frame_id(view))
    buf = String.trim(quoted, ~s{"})

    {:ok, _} =
      Compos.Core.Session.eval("""
      (begin
        (local-set-key* "#{buf}" "<f9> z" "forward-char")
        (local-set-key* "#{buf}" "<f9> a" "backward-char")
        (local-set-key* "#{buf}" "<f9> C-z" "forward-char")
        (local-set-key* "#{buf}" "<f9> C-a" "backward-char")
        (local-set-key* "#{buf}" "<f9> M-a" "backward-char"))
      """)

    which_key(view, ["<f9>"])

    assert has_element?(view, ".which-key .wk-filter")
    # the groups in order: unmodified, Control, Meta
    assert attrs(view, ".which-key .wk-group", "data-modifiers") == ["", "C", "M"]
    assert has_element?(view, ~s(.wk-item[data-command="forward-char"]))
    assert has_element?(view, ~s(.wk-item[data-command="backward-char"]))
    assert has_element?(view, ".wk-empty[hidden]")
    [total] = attrs(view, ".wk-count", "data-total")
    assert String.to_integer(total) > 0

    # the keys inside a group in order
    # other suites may bind more keys under <f9>; read only this test's own
    ours = fn group, keys -> view |> texts(".wk-group[data-modifiers=\"#{group}\"] .wk-key") |> Enum.filter(&(&1 in keys)) end
    assert ours.("", ["a", "z"]) == ["a", "z"]
    assert ours.("C", ["C-a", "C-z"]) == ["C-a", "C-z"]
    keys(view, ["C-g"])
  end

  test "window splits render as a tree", %{conn: conn} do
    {:ok, view, _} = live(conn, "/")
    keys(view, ["C-x", "3"])
    assert has_element?(view, ".split.h")
    keys(view, ["C-x", "1"])
    refute has_element?(view, ".split.h")
  end

  test "horizontal splits render a resize handle and commit dragged column shares", %{conn: conn} do
    {:ok, view, _} = live(conn, "/")
    frame = frame_id(view)
    base = Compos.Core.Editor.render_state(frame).tree.buffer
    other = "ui-drag-other-#{System.unique_integer([:positive])}"
    Compos.Core.create_buffer(other)

    on_exit(fn ->
      {:ok, _} = Compos.Core.Session.eval("(test-one-window!)")
      if Compos.Core.Buffer.exists?(other), do: Compos.Core.kill_buffer(other)
    end)

    Compos.Core.Input.run(frame, fn ->
      Compos.Core.Session.eval("""
      (begin
        (panes-tile! 'columns (list "#{base}" "#{other}"))
        (select-window! (window-showing "#{other}")))
      """)
    end)

    assert eventually(fn -> has_element?(view, ".split.h > .split-child + .split-child > .split-handle[data-split-handle='h']") end)

    state = Compos.Core.Editor.render_state(frame)
    assert %{type: :split, dir: :h, children: [%{id: left_id}, %{id: right_id}]} = state.tree
    assert state.active == right_id

    render_hook(view, "window_resize_drag", %{
      "columns" => [[left_id, 0.3], [right_id, 0.7]],
      "left" => left_id,
      "right" => right_id
    })

    after_state = Compos.Core.Editor.render_state(frame)
    assert_in_delta after_state.tree.ratio, 0.3, 0.01
    assert after_state.active == right_id
    assert has_element?(view, ~s(.split-child[style*="flex: 0.3"]))

    # Malformed payloads are ignored safely
    render_hook(view, "window_resize_drag", %{"columns" => [["bad", -1]]})
    assert_in_delta Compos.Core.Editor.render_state(frame).tree.ratio, 0.3, 0.01

    # Vertical splits do not render a horizontal width drag handle
    Compos.Core.Input.run(frame, fn ->
      Compos.Core.Session.eval("(begin (run-command \"delete-other-windows\") (run-command \"split-window-below\"))")
    end)

    assert eventually(fn -> has_element?(view, ".split.v") end)
    refute has_element?(view, ".split-handle[data-split-handle='h']")

    assert conn |> get("/split-resize.js") |> response(200) =~ "window.splitResize"
  end

  # a LiveView mount attaches its own frame, so the float is shown in that
  # frame (Input.run), not in the session's default one
  test "a side popup renders at the frame edge outside the work layout", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/")
    frame = frame_id(view)
    base = Compos.Core.Editor.render_state(frame).tree.buffer
    other = "ui-popup-other-#{System.unique_integer([:positive])}"
    popup = "ui-popup-#{System.unique_integer([:positive])}"
    Compos.Core.create_buffer(other)
    Compos.Core.create_buffer(popup)

    on_exit(fn ->
      {:ok, _} = Compos.Core.Session.eval("(test-one-window!)")

      for name <- [other, popup] do
        if Compos.Core.Buffer.exists?(name), do: Compos.Core.kill_buffer(name)
      end
    end)

    shown =
      Compos.Core.Input.run(frame, fn ->
        Compos.Core.Session.eval("""
        (begin
          (panes-tile! 'columns (list "#{base}" "#{other}"))
          (select-window! (window-showing "#{base}"))
          (float-show! "#{popup}" 'right (/ 1 3))
          (if (member "#{popup}" (panes-shown-buffers)) #t #f))
        """)
      end)

    # the float is a frame window outside the panes model
    assert {:ok, "#f"} = shown

    assert eventually(fn -> has_element?(view, ".window.popup.popup-right") end)
    assert has_element?(view, ~s(.window.popup-right[style*="--popup-size:33.33333333333333%"]))

    # the placement rules live in the static stylesheet since 85cd4ca04
    css = File.read!(Application.app_dir(:compos_ui, "priv/static/editor.css"))
    assert css =~ ".split-child:has(> .window.popup)"
    assert css =~ ".window.popup-right { right: 0; }"
    assert css =~ "width: var(--popup-size, 33.333%);"
    assert css =~ ".window.popup-bottom { bottom: 0; }"
  end

  test "undo works through the window", %{conn: conn} do
    {:ok, view, _} = live(conn, "/")
    type(view, "xy")
    assert has_element?(view, ".window.active .buf", "xy")
    keys(view, ["C-/"])
    refute has_element?(view, ".window.active .buf", "xy")
  end

  # An overlay range is bytes. A range that ends inside a multi-byte
  # character used to cut the segment mid-character, and Jason killed the
  # socket on the reply: the window went blank and no client could
  # reconnect. The segments now snap to character boundaries.
  test "an overlay that ends inside a multi-byte character still renders",
       %{conn: conn} do
    {:ok, view, _} = live(conn, "/")
    buf = Compos.Core.Editor.current_buffer()
    Compos.Core.Buffer.append(buf, "    —     — a command", source: {:agent, "test"})

    # the em dash occupies bytes 4..6; end the overlay on byte 5, inside it
    {:ok, _} =
      Compos.Core.Session.eval(~s{(overlay-set! "#{buf}" 'zz-utf8 (list (list 0 5 "region")))})

    assert has_element?(view, ".window .buf", "a command")
    # the reply is valid UTF-8, or the socket dies on it
    assert String.valid?(render(view))
  end

  test "a select overlay paints every touched line as one full-width row",
       %{conn: conn} do
    buf = Compos.Core.Editor.current_buffer()
    Compos.Core.Buffer.append(buf, "subject\nauthor\nnext", source: {:agent, "test"})
    selected_end = byte_size("subject\nauthor\n")

    {:ok, _} =
      Compos.Core.Session.eval(
        ~s{(overlay-set! "#{buf}" 'zz-row (list (list 0 #{selected_end} "select")))}
      )

    {:ok, view, _} = live(conn, "/")

    assert count(view, ".window .line.selected-line") == 2
  end

  test "an avatar image keeps its layout class and clean source", %{conn: conn} do
    buf = Compos.Core.Editor.current_buffer()
    url = "https://images.example/avatar.jpeg"

    Compos.Core.Buffer.append(
      buf,
      url <> "#compos-avatar Alice · Aug 3",
      source: {:agent, "test"}
    )

    {:ok, _} =
      Compos.Core.Session.eval(
        ~s{(overlay-set! "#{buf}" 'zz-avatar (list (list 0 #{byte_size(url <> "#compos-avatar")} "img-embed")))}
      )

    # Point at byte zero used to split the image URL into a cursor-wrapped
    # "h" and visible "ttps://...", so the image component never ran.
    {:ok, _} = Compos.Core.Session.eval(~s{(buffer-goto! "#{buf}" 0)})

    {:ok, view, _} = live(conn, "/")
    assert has_element?(view, ~s(img.img-embed.img-avatar[src="#{url}"]))
    # the stylesheet lays out a line whose content holds the avatar directly
    assert has_element?(view, ".line-content > img.img-avatar")
    refute has_element?(view, ".window .buf", "#compos-avatar")
    assert has_element?(view, ".window .buf", "Alice · Aug 3")
  end

  # Every dired test read the buffer text, so all of them passed while the
  # window showed nothing. The buffer kept 'render-mode "blocks" from the
  # mode before it, and a leaf that says "blocks" draws cards, not lines.
  # This test reads the window, which is where the listing went missing.
  test "a dired window renders its listing, stale render-mode or not", %{conn: conn} do
    root = Path.join(System.tmp_dir!(), "ui-dired-#{System.unique_integer([:positive])}")
    File.mkdir_p!(root)
    File.write!(Path.join(root, "gamma.txt"), "G")
    on_exit(fn -> File.rm_rf!(root) end)

    {:ok, view, _} = live(conn, "/")
    {:ok, _} = Compos.Core.Session.eval(~s{(dired-open "#{root}")})
    assert has_element?(view, ".window", "gamma.txt")

    # the local a previous mode left behind must not empty the window
    {:ok, _} = Compos.Core.Session.eval(~s{(buffer-set-local! "#{root}" 'render-mode "blocks")})
    assert has_element?(view, ".window", "gamma.txt")
    # the card view draws one element per window, id blocks-WIN
    refute has_element?(view, ~s(.window [id^="blocks-"]))
  end

  test "rpc/agent edits to a visible buffer appear live", %{conn: conn} do
    {:ok, view, _} = live(conn, "/")
    render(view)
    buf = Compos.Core.Editor.current_buffer()
    Compos.Core.Buffer.append(buf, "pushed from outside", source: {:agent, "test"})
    # event-driven re-render
    assert has_element?(view, ".window", "pushed from outside")
  end

  test "a completed rich chat accepts the next input through the UI", %{conn: conn} do
    before = MapSet.new(Compos.Core.Agent.list())

    # the script rides a CONNECTOR, not one call's opts: the second turn
    # re-attaches, and a chat that only remembers a connector name would
    # come back on the default backend and hang
    {:ok, _} =
      Compos.Core.Session.eval("""
      (define-connector! "zz-ui-stub" '(backend "stub" script
        (((type tool-call id "tc1" title "Large completed edit" kind "other" status "pending")
          (type tool-update id "tc1" status "completed" text "#{String.duplicate("changed line", 2_000)}"))
         ((type chunk text "Accepted next input.")))))
      """)

    {:ok, _} = Compos.Core.Session.eval(~s{(execute* "first" '(connector "zz-ui-stub"))})

    [slug] = MapSet.difference(MapSet.new(Compos.Core.Agent.list()), before) |> MapSet.to_list()
    on_exit(fn -> Compos.Core.Agent.kill(slug) end)

    assert eventually(fn -> Compos.Core.Agent.info(slug).status == :idle end)
    buf = Compos.Core.Agent.info(slug).buffer

    {:ok, view, _} = live(conn, "/b/" <> URI.encode_www_form(buf))
    keys(view, String.graphemes("done?") ++ ["RET"])

    assert eventually(fn -> has_element?(view, ".window", "Accepted next input.") end)
  end

  test "the activity row shows work in progress and clears at turn end", %{conn: conn} do
    before = MapSet.new(Compos.Core.Agent.list())

    {:ok, _} =
      Compos.Core.Session.eval("""
      (execute* "first" '(backend "stub" script (((type chunk text "done.")))))
      """)

    [slug] = MapSet.difference(MapSet.new(Compos.Core.Agent.list()), before) |> MapSet.to_list()
    on_exit(fn -> Compos.Core.Agent.kill(slug) end)

    assert eventually(fn -> Compos.Core.Agent.info(slug).status == :idle end)
    buf = Compos.Core.Agent.info(slug).buffer

    # the row is always drawn, blank and ag-idle while the chat waits, so a
    # row that comes and goes never moves the input (agent-transcript.scm)
    {:ok, view, _} = live(conn, "/b/" <> URI.encode_www_form(buf))
    assert has_element?(view, "c-activity.ag-activity.ag-idle")

    # the event path sets the activity word, but the runtime wins: a chunk
    # that reaches an idle runtime (a lost turn-end) must not advertise work,
    # so the row stays blank (agent-transcript.scm, *chat-activity-statuses*)
    {:ok, _} =
      Compos.Core.Session.eval("(agent-handle-event \"#{slug}\" '(type chunk text \"more \"))")

    assert eventually(fn ->
             Compos.Core.Session.eval(~s{(buffer-local-value 'chat-activity "#{buf}")}) in [
               {:ok, "streaming"},
               {:ok, ~s("streaming")}
             ]
           end)

    assert has_element?(view, "c-activity.ag-activity.ag-idle")
    refute has_element?(view, ".ag-activity-text", "streaming")

    # while the runtime works the same word is shown
    assert {:ok, "#t"} =
             Compos.Core.Session.eval(
               ~s{(if (equal? (chat-activity-shown "streaming" 'running) "streaming") #t #f)}
             )

    {:ok, _} =
      Compos.Core.Session.eval(
        "(agent-handle-event \"#{slug}\" '(type turn-end stop-reason \"end_turn\"))"
      )

    assert eventually(fn -> has_element?(view, "c-activity.ag-activity.ag-idle") end)
  end

  # a minor mode is visible where it runs: the modeline names it, a click on
  # the name toggles it, and the echo area states the new state
  # the modeline names the major mode alone; the expanded modeline (C-x ?)
  # names the minor modes, and a click on one toggles it
  test "the expanded modeline names a minor mode and a click toggles it", %{conn: conn} do
    buf = Compos.Core.Editor.current_buffer()
    chip_on = ~s(.dash-chip-on[phx-value-id="dash-mode:visual-line-mode"])

    # enable, not toggle: the mode may already be on by default
    {:ok, _} =
      Compos.Core.Session.eval(
        ~s{(with-current-buffer "#{buf}" (lambda () (enable-minor-mode! "#{buf}" "visual-line-mode")))}
      )

    {:ok, view, _html} = live(conn, "/")
    refute has_element?(view, ~s([phx-value-id="dash-mode:visual-line-mode"]))

    {:ok, _} =
      Compos.Core.Session.eval(~s{(with-current-buffer "#{buf}" (lambda () (run-command "modeline-expand")))})

    {:ok, view, _html} = live(conn, "/")
    assert has_element?(view, chip_on)

    view |> element(chip_on) |> render_click()
    refute has_element?(view, chip_on)
    # the echo area states the new state
    assert has_element?(view, ".echo-area .echo", "visual-line-mode disabled")
    assert {:ok, off} = Compos.Core.Session.eval(~s{(minor-mode-on? "#{buf}" "visual-line-mode")})
    assert off in [false, "#f"]

    # a mode turned on by another road (Scheme, M-x) shows in the open panel
    {:ok, _} = Compos.Core.Session.eval(~s{(enable-minor-mode! "#{buf}" "visual-line-mode")})
    assert has_element?(view, chip_on)

    {:ok, _} =
      Compos.Core.Session.eval(~s{(with-current-buffer "#{buf}" (lambda () (run-command "modeline-expand")))})
  end

  # the major mode toggles from the modeline too: a view mode (a rendered
  # help page) leaves the buffer as plain text, and the next click restores it
  test "a click on the major mode name leaves it for Fundamental",
       %{conn: conn} do
    buf = Compos.Core.Editor.current_buffer()

    {:ok, _} =
      Compos.Core.Session.eval(
        ~s{(with-current-buffer "#{buf}" (lambda () (begin (buffer-set-local! "#{buf}" 'render-mode "markdown") (set-mode! "html-mode") (run-command "modeline-expand"))))}
      )

    # the mode name is the headline control of the expanded panel (C-x ?),
    # a block_click on dash-mode:NAME since the panel moved into the dash
    {:ok, view, _html} = live(conn, "/")
    assert has_element?(view, ~s(.dash-toggle[phx-value-id="dash-mode:html-mode"]))

    view |> element(~s([phx-value-id="dash-mode:html-mode"])) |> render_click()
    assert has_element?(view, ".echo-area .echo", "html-mode off")
    # no mode at all: the panel names that Fundamental
    assert has_element?(view, ~s(.dash-toggle[phx-value-id="dash-mode:Fundamental"]))
    assert {:ok, off} = Compos.Core.Session.eval(~s{(buffer-local "#{buf}" 'mode-name)})
    assert off in [false, "#f"]
    assert {:ok, render} = Compos.Core.Session.eval(~s{(buffer-local "#{buf}" 'render-mode)})
    assert render in [false, "#f"]
    # the grammar belongs to the mode: no mode, no highlighting
    assert {:ok, lang} = Compos.Core.Session.eval(~s{(buffer-local "#{buf}" 'ts-lang)})
    assert lang in [false, "#f"]

    # this buffer visits no file, so there is no mode to read back
    view |> element(~s([phx-value-id="dash-mode:Fundamental"])) |> render_click()
    assert has_element?(view, ".echo-area .echo", "no mode for this buffer")
  end

  test "tapping a keyless preset in llm-configure selects it and footer closes to apply", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/")
    frame = frame_id(view)
    buf = Compos.Core.Editor.current_buffer()

    {:ok, _} =
      Compos.Core.Session.eval(
        ~s"""
        (begin
          (define zz-saved-bundles *llm-bundles*)
          (set! *llm-bundles*
            (list '(name "Alpha" connector "codex-app-server" model "gpt-alpha" effort "low")
                  '(name "Neon" connector "antigravity" model "gemini-neon" effort "high")))
          (llm-config-apply! "#{buf}" "codex-app-server" "gpt-alpha" "low")
          (run-command "llm-configure"))
        """,
        frame
      )

    on_exit(fn ->
      Compos.Core.Session.eval("(when (transient--active) (run-command \"transient-quit-all\"))", frame)
      Compos.Core.Session.eval("(when (boundp 'zz-saved-bundles) (set! *llm-bundles* zz-saved-bundles))", frame)
    end)

    render(view)
    assert has_element?(view, ".transient-panel .transient-item[phx-click='transient_pick']", "Neon")

    view |> element(".transient-panel .transient-item", "Neon") |> render_click()
    assert has_element?(view, ".transient-panel .transient-subtitle", "selected: Neon")
    assert has_element?(view, ".transient-panel .transient-group-title", "Neon · config")

    view |> element(".transient-panel .transient-legend[phx-click='key']", "apply and close") |> render_click()
    refute has_element?(view, ".transient-panel")
    assert {:ok, "\"gemini-neon\""} = Compos.Core.Session.eval(~s{(buffer-local-value 'llm-model "#{buf}")}, frame)
  end

  test "app-mode iframe src uses the browser's tailnet host and ignores untrusted origins", %{conn: conn} do
    name = "*zz-app-tailnet-#{System.unique_integer([:positive])}*"
    {:ok, _} = Compos.Core.create_buffer(name)
    Compos.Core.Buffer.append(name, "<html><body>tailnet app</body></html>", source: :editor)
    Compos.Core.Buffer.set_local(name, "render-mode", "app")
    on_exit(fn -> Compos.Core.kill_buffer(name) end)

    tailnet_conn = %{conn | host: "100.93.101.79", port: 4004}
    {:ok, view, _html} = live(tailnet_conn, "/b/#{URI.encode(name, &URI.char_unreserved?/1)}")
    [src] = attrs(view, "iframe.app-preview", "src")
    assert String.starts_with?(src, "http://100.93.101.79:")
    assert src =~ Compos.Ui.AppServer.token()

    https_conn =
      conn
      |> put_connect_params(%{"origin" => "https://100.93.101.79"})

    {:ok, https_view, _html} = live(https_conn, "/b/#{URI.encode(name, &URI.char_unreserved?/1)}")
    [https_src] = attrs(https_view, "iframe.app-preview", "src")
    assert String.starts_with?(https_src, "https://100.93.101.79:")

    evil_conn =
      conn
      |> put_connect_params(%{"origin" => "https://evil.example"})

    {:ok, evil_view, _html} = live(evil_conn, "/b/#{URI.encode(name, &URI.char_unreserved?/1)}")
    [evil_src] = attrs(evil_view, "iframe.app-preview", "src")
    assert String.starts_with?(evil_src, "http://127.0.0.1:")
    refute evil_src =~ "evil.example"
  end

  defp eventually(fun, tries \\ 60) do
    cond do
      fun.() ->
        true

      tries == 0 ->
        false

      true ->
        Process.sleep(25)
        eventually(fun, tries - 1)
    end
  end
end
