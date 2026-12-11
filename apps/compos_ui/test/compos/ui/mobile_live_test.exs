defmodule Compos.Ui.MobileLiveTest do
  @moduledoc """
  The phone client, driven the way the phone drives it: every tap
  arrives as a named event, and the page is read back by what it names.
  The selectors are ComposML's domain elements and their state
  attributes, never a style class.
  """

  use ExUnit.Case

  import Phoenix.ConnTest
  import Phoenix.LiveViewTest

  @endpoint Compos.Ui.Endpoint

  # The page is a projection of what phone.scm answers, so the test
  # answers for it: fixed rows, and taps that leave a message to read.
  @policy ~S"""
  (begin
    (define (phone-attach!) (set-frame-local! 'phone #t) #t)
    (define (phone-view buf) (list "ph-test-group" (and buf (string-prefix? "ph-chat" buf) #t) #f))
    (define (phone-chats q cur)
      (let ((keep (lambda (rows) (filter (lambda (r) (string-contains? (cadr r) q)) rows))))
        (list (list "this group" (keep '(("ph-chat-1" "First chat" "g · idle" #f))))
              (list "other groups" (keep '(("ph-chat-2" "Second chat" "h · working" #f)))))))
    (define (phone-buffers q cur)
      (list (list "this group" (list (list cur cur "g" #t)))))
    (define (phone-groups q)
      (filter (lambda (r) (string-contains? (cadr r) q))
              '(("ph-g1" "First" "" #t) ("ph-g2" "Second" "" #f))))
    (define (phone-apps q)
      (filter (lambda (s) (pair? (cadr s)))
              (list (list "yours" (filter (lambda (r) (string-contains? (cadr r) q))
                                          '(("ph-mail" "mail" "Open the mail" #f) ("ph-trips" "trips" "Open the trips" #f)))))))
    (define (phone-app! entry) (message (string-append "app " entry)))
    (define (phone-show! name) (message (string-append "show " name)))
    (define (phone-group! id) (message (string-append "group " id)))
    (define (phone-new-group!)
      (minibuffer-read "New group: " '() (lambda (s) (message (string-append "made " s)))))
    (define (phone-new-chat!) (message "new chat"))
    (define (phone-send! chat text) (message (string-append "sent " text)))
    #t)
  """

  defp hook(view, event, payload) do
    view |> element("#hh") |> render_hook(event, payload)
  end

  setup do
    Compos.Core.Editor.minibuffer_close()
    Compos.Core.Editor.completion_dismiss()
    Compos.Core.Editor.set_pending([])
    Compos.Core.Editor.set_total_rows(40)
    {:ok, _} = Compos.Core.Session.eval(@policy)
    {:ok, _} = Compos.Core.Session.eval("(test-one-window!)")
    Compos.Core.Editor.set_window_buffer("ph-test-#{System.unique_integer([:positive])}")
    {:ok, conn: build_conn()}
  end

  test "the page names its header, its one window and the five places of the bar", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/m")
    buf = Compos.Core.Editor.current_buffer()

    assert has_element?(view, "c-frame#hh > c-modeline c-field[name='group']", "ph-test-group")
    assert has_element?(view, "c-frame#hh > c-modeline c-buffer-name", buf)
    assert has_element?(view, ~s(c-frame#hh > c-window > c-buffer[buffer="#{buf}"]))

    for tab <- ~w(chats apps buffers groups mx) do
      assert has_element?(view, "c-frame#hh > c-tabs > c-tab[data-nav='#{tab}']")
    end

    # no chat on show: no composer, no star and no model
    refute has_element?(view, "c-field[name='llm']")
    refute has_element?(view, "textarea#composer")
    refute has_element?(view, "c-modeline c-action")
    refute has_element?(view, "c-list")
  end

  test "the chats place lists the chats, narrows them, and a tap shows one", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/m")

    hook(view, "nav", %{"to" => "chats"})
    assert has_element?(view, "c-tabs > c-tab[data-nav='chats'][selected='true']")
    assert has_element?(view, "c-list[data-sheet='chats'] c-item c-label", "First chat")
    assert has_element?(view, "c-list[data-sheet='chats'] c-item c-hint", "h · working")
    assert has_element?(view, "c-list[data-sheet='chats'] c-headline", "this group")
    assert has_element?(view, "c-list[data-sheet='chats'] c-headline", "other groups")

    hook(view, "sheet_filter", %{"value" => "Second"})
    refute has_element?(view, "c-list[data-sheet='chats'] c-item c-label", "First chat")

    hook(view, "pick", %{"id" => "ph-chat-2"})
    refute has_element?(view, "c-list")
    assert has_element?(view, "c-echo", "show ph-chat-2")
  end

  test "New chat heads the chats and starts one at once", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/m")
    refute has_element?(view, "c-tabs > c-tab[data-nav='new']")
    hook(view, "nav", %{"to" => "chats"})
    assert has_element?(view, "c-list[data-sheet='chats'] c-item[data-nav='new']", "New chat")
    hook(view, "nav", %{"to" => "new"})
    refute has_element?(view, "c-list")
    assert has_element?(view, "c-echo", "new chat")
  end

  test "LLM config sits next to New chat in the chats sheet and opens llm-configure", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/m")
    frame = view |> render() |> LazyHTML.from_fragment() |> LazyHTML.query("#hh") |> LazyHTML.attribute("data-frame") |> hd()

    on_exit(fn ->
      Compos.Core.Session.eval("(when (transient--active) (run-command \"transient-quit-all\"))", frame)
    end)

    hook(view, "nav", %{"to" => "chats"})
    assert has_element?(view, "c-list[data-sheet='chats'] .hh-row-actions c-item[data-nav='new']", "New chat")
    assert has_element?(view, "c-list[data-sheet='chats'] .hh-row-actions c-item[data-nav='llm-configure']", "LLM config")

    view |> element("c-list[data-sheet='chats'] c-item[data-nav='llm-configure']") |> render_click()
    refute has_element?(view, "c-list[data-sheet='chats']")
    assert has_element?(view, "c-list[kind='menu'] c-headline", "LLM setup")
  end

  test "the buffers place marks the shown buffer; its place closes it again", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/m")
    buf = Compos.Core.Editor.current_buffer()

    hook(view, "nav", %{"to" => "buffers"})
    assert has_element?(view, "c-list[data-sheet='buffers'] c-headline", "this group")
    assert has_element?(view, "c-list[data-sheet='buffers'] c-item[current='true'] c-label", buf)

    hook(view, "nav", %{"to" => "buffers"})
    refute has_element?(view, "c-list")
  end

  test "the groups place: RET in the filter takes the first group it leaves", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/m")

    hook(view, "nav", %{"to" => "groups"})
    assert has_element?(view, "c-list[data-sheet='groups'] c-item[current='true'] c-label", "First")

    hook(view, "sheet_filter", %{"key" => "Enter", "value" => "Sec"})
    refute has_element?(view, "c-list")
    assert has_element?(view, "c-echo", "group ph-g2")
  end

  test "New group heads the groups and asks for a name", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/m")

    hook(view, "nav", %{"to" => "groups"})
    view |> element("c-list[data-sheet='groups'] c-item[data-nav='new-group']", "New group") |> render_click()
    refute has_element?(view, "c-list")
    assert has_element?(view, "c-minibuffer c-headline", "New group")

    hook(view, "keys", %{"ks" => ["a", "b"]})
    hook(view, "key", %{"k" => "RET"})
    refute has_element?(view, "c-minibuffer")
    assert has_element?(view, "c-echo", "made ab")
  end

  test "the apps place lists the apps by section, narrows them, and a tap opens one", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/m")

    hook(view, "nav", %{"to" => "apps"})
    assert has_element?(view, "c-tabs > c-tab[data-nav='apps'][selected='true']")
    assert has_element?(view, "c-list[data-sheet='apps'] c-headline", "yours")
    assert has_element?(view, "c-list[data-sheet='apps'] c-item c-hint", "Open the mail")

    hook(view, "sheet_filter", %{"value" => "trips"})
    refute has_element?(view, "c-list[data-sheet='apps'] c-item c-label", "mail")

    hook(view, "pick", %{"id" => "ph-trips"})
    refute has_element?(view, "c-list")
    assert has_element?(view, "c-echo", "app ph-trips")
  end

  test "a chat on show has the composer, and it sends to the chat", %{conn: conn} do
    # the page's own frame may show any buffer: here every buffer is a chat
    {:ok, _} = Compos.Core.Session.eval(~S{(define (phone-view buf) (list "ph-test-group" #t #f "review · zz-opus"))})
    {:ok, view, _html} = live(conn, "/m")

    assert has_element?(view, "c-frame#hh > c-modeline c-field[name='llm']", "review · zz-opus")

    assert has_element?(view, "c-frame#hh > c-prompt textarea#composer")
    assert has_element?(view, "c-tabs > c-tab[data-nav='chats'][selected='true']")
    hook(view, "compose", %{"text" => "hello"})
    assert has_element?(view, "c-echo", "sent hello")

    # the second tap on Send
    {:ok, _} = Compos.Core.Session.eval(~S{(define (phone-steer! chat) (message "steered"))})
    hook(view, "steer", %{})
    assert has_element?(view, "c-echo", "steered")
  end

  test "a prompt's tabs are drawn, and a tap goes to one", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/m")
    hook(view, "nav", %{"to" => "mx"})
    assert has_element?(view, "c-minibuffer c-tab[selected='true']", "Apps")

    view |> element("c-minibuffer c-tab", "Commands") |> render_click()
    assert has_element?(view, "c-minibuffer c-tab[selected='true']", "Commands")

    hook(view, "key", %{"k" => "C-g"})
    refute has_element?(view, "c-minibuffer")
  end

  test "the header of a chat has its star, and a tap toggles it", %{conn: conn} do
    {:ok, _} =
      Compos.Core.Session.eval(~S"""
      (begin
        (define *ph-star* #f)
        (define (phone-view buf) (list "ph-test-group" #t *ph-star*))
        (define (phone-star! chat on?) (set! *ph-star* on?) on?))
      """)

    {:ok, view, _html} = live(conn, "/m")
    star = "c-frame#hh > c-modeline c-action[phx-click='star']"
    assert has_element?(view, star <> "[aria-pressed='false']")

    view |> element(star) |> render_click()
    assert has_element?(view, star <> "[aria-pressed='true']")

    view |> element(star) |> render_click()
    assert has_element?(view, star <> "[aria-pressed='false']")
  end

  test "a list's page has an x, and a tap goes back to the list", %{conn: conn} do
    {:ok, _} =
      Compos.Core.Session.eval(~S"""
      (begin
        (define *ph-detail* #t)
        (define (phone-view buf) (list "ph-test-group" #f #f #f *ph-detail*))
        (define (phone-close-detail! buf) (message "back to the list")))
      """)

    {:ok, view, _html} = live(conn, "/m")
    x = "c-frame#hh > c-modeline c-action[phx-click='detail_close']"
    assert has_element?(view, x)
    refute has_element?(view, "c-action[phx-click='star']")

    view |> element(x) |> render_click()
    assert has_element?(view, "c-echo", "back to the list")
  end

  test "Back closes what lies over the buffer, then Scheme says where it goes", %{conn: conn} do
    {:ok, _} =
      Compos.Core.Session.eval(~S"""
      (begin
        (define (phone-view buf) (list "ph-test-group" #f #f #f "ph-list"))
        (define (phone-back! buf target) (message (string-append "back to " target))))
      """)

    {:ok, view, _html} = live(conn, "/m")
    assert has_element?(view, "#hh[data-list='ph-list'][data-layer='']")

    hook(view, "nav", %{"to" => "chats"})
    assert has_element?(view, "#hh[data-layer='sheet']")
    hook(view, "back", %{"buf" => "ph-before", "forward" => false})
    assert has_element?(view, "#hh[data-layer='']")
    refute has_element?(view, "c-echo", "back to ph-before")

    hook(view, "nav", %{"to" => "mx"})
    assert has_element?(view, "#hh[data-layer='prompt']")
    hook(view, "back", %{"buf" => "ph-before", "forward" => false})
    refute has_element?(view, "c-minibuffer")

    hook(view, "back", %{"buf" => "ph-before", "forward" => false})
    assert has_element?(view, "c-echo", "back to ph-before")
    hook(view, "back", %{"buf" => "ph-after", "forward" => true})
    assert has_element?(view, "c-echo", "show ph-after")
  end

  test "a chat at work or asking shows its state in color", %{conn: conn} do
    {:ok, _} =
      Compos.Core.Session.eval(~S"""
      (define (phone-chats q cur)
        (list (list "g" '(("ph-chat-1" "One" "g · streaming" #f "streaming" "working")
                          ("ph-chat-2" "Two" "g · your turn" #f "your turn" "asking")
                          ("ph-chat-3" "Three" "g · idle" #f "idle" "")))))
      """)

    {:ok, view, _html} = live(conn, "/m")
    hook(view, "nav", %{"to" => "chats"})
    assert has_element?(view, "c-item[phx-value-id='ph-chat-1'] .hh-row-state[data-activity='working']", "streaming")
    assert has_element?(view, "c-item[phx-value-id='ph-chat-2'] .hh-row-state[data-activity='asking']", "your turn")
    assert has_element?(view, "c-item[phx-value-id='ph-chat-1'] c-hint", "g · streaming")
    refute has_element?(view, "c-item[phx-value-id='ph-chat-3'] .hh-row-state")
    assert has_element?(view, "c-item[phx-value-id='ph-chat-3'] c-hint", "g · idle")
  end

  test "a chat's row has an x that closes the chat and leaves the list open", %{conn: conn} do
    {:ok, _} =
      Compos.Core.Session.eval(~S"""
      (begin
        (define *ph-chats* '("ph-chat-1" "ph-chat-2"))
        (define (phone-chats q cur) (list (list "g" (map (lambda (c) (list c c "" #f)) *ph-chats*))))
        (define (phone-close-chat! c) (set! *ph-chats* (remove (lambda (x) (equal? x c)) *ph-chats*)) c))
      """)

    {:ok, view, _html} = live(conn, "/m")
    hook(view, "nav", %{"to" => "buffers"})
    refute has_element?(view, "c-action[phx-click='chat_close']")

    hook(view, "nav", %{"to" => "chats"})
    x = "c-action[phx-click='chat_close'][phx-value-id='ph-chat-1']"
    view |> element(x) |> render_click()
    refute has_element?(view, x)
    assert has_element?(view, "c-list[data-sheet='chats'] c-item[phx-value-id='ph-chat-2']")
  end

  test "a prompt is a sheet of rows, and a tap on one accepts it", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/m")

    {:ok, _} =
      Compos.Core.Session.eval(
        ~s{(minibuffer-read "Pick: " (list "alpha" "beta" "gamma") (lambda (s) (message (string-append "picked " s))))}
      )

    render(view)
    assert has_element?(view, "c-minibuffer c-headline", "Pick")
    assert has_element?(view, "c-minibuffer c-completion[selected='true'] c-label", "alpha")

    hook(view, "cand", %{"i" => 2})
    refute has_element?(view, "c-minibuffer")
    assert has_element?(view, "c-echo", "picked gamma")
  end

  test "a transient menu row without a key responds to a tap and applies on close", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/m")
    buf = Compos.Core.Editor.current_buffer()
    frame = view |> render() |> LazyHTML.from_fragment() |> LazyHTML.query("#hh") |> LazyHTML.attribute("data-frame") |> hd()

    {:ok, _} =
      Compos.Core.Session.eval(
        ~s"""
        (begin
          (define zz-mob-bundles *llm-bundles*)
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
      Compos.Core.Session.eval("(when (boundp 'zz-mob-bundles) (set! *llm-bundles* zz-mob-bundles))", frame)
    end)

    render(view)
    assert has_element?(view, "c-list[kind='menu'] c-item[phx-click='transient_pick']", "Neon")

    view |> element("c-list[kind='menu'] c-item", "Neon") |> render_click()
    assert has_element?(view, "c-list[kind='menu'] c-headline", "Neon · config")

    view |> element("c-list[kind='menu'] .hh-sheet-quit") |> render_click()
    refute has_element?(view, "c-list[kind='menu']")
    assert {:ok, "\"gemini-neon\""} = Compos.Core.Session.eval(~s{(buffer-local-value 'llm-model "#{buf}")}, frame)
  end
end
