defmodule Compos.Ui.ClientProtocolTest do
  use ExUnit.Case, async: false

  alias Compos.Core.{Buffer, Session}
  alias Compos.Ui.{ClientProtocol, ClientSocket, Reach}

  setup do
    st = ClientProtocol.new()
    on_exit(fn -> :ok end)
    {:ok, st: st}
  end

  test "ClientSocket enforces Reach IP boundary and paired tokens" do
    assert {:ok, _} = ClientSocket.connect(%{connect_info: %{peer_data: %{address: {127, 0, 0, 1}}}})
    assert {:ok, _} = ClientSocket.connect(%{connect_info: %{peer_data: %{address: {100, 64, 10, 20}}}})
    assert :error = ClientSocket.connect(%{connect_info: %{peer_data: %{address: {192, 168, 1, 50}}}})
    assert :error = ClientSocket.connect(%{connect_info: %{peer_data: %{address: {8, 8, 8, 8}}}})
    assert :error = ClientSocket.connect(%{})

    token = Compos.Core.Pairing.create_token()
    assert {:ok, _} = ClientSocket.connect(%{connect_info: %{peer_data: %{address: {192, 168, 1, 50}}}, params: %{"token" => token}})
    assert :error = ClientSocket.connect(%{connect_info: %{peer_data: %{address: {192, 168, 1, 50}}}, params: %{"token" => "bad-token-1234567890"}})
    refute ClientSocket.origin_ok?(URI.parse("https://evil.example.com"))
    assert ClientSocket.origin_ok?(URI.parse("http://127.0.0.1:4104"))
    Compos.Core.Pairing.revoke_all()
  end

  test "Reach.local_origin? accepts mixed-case localhost" do
    assert Reach.local_origin?(URI.parse("http://LOCALHOST:4004"))
    assert Reach.local_origin?(URI.parse("https://compos.LOCALHOST"))
    refute Reach.local_origin?(URI.parse("https://evil.example.com"))
  end

  test "hello attaches frame and emits JSON-encodable state with faces", %{st: st} do
    {[msg | _], st} = ClientProtocol.handle(%{"type" => "hello", "rows" => 30}, st)
    assert msg.type == "state"
    assert is_binary(msg.frame)
    assert is_map(msg.header)
    assert is_map(msg.faces)
    assert is_binary(Jason.encode!(msg))

    # Subsequent refresh omits unchanged faces to save mobile bandwidth
    {[next | _], st} = ClientProtocol.on_change(st)
    assert next.type == "state"
    refute Map.has_key?(next, :faces)

    ClientProtocol.cleanup(st)
  end

  test "sheets return chats, apps, buffers, and groups", %{st: st} do
    {_, st} = ClientProtocol.handle(%{"type" => "hello"}, st)

    for sheet <- ["chats", "apps", "buffers", "groups"] do
      {[resp], _} = ClientProtocol.handle(%{"type" => "sheet_open", "sheet" => sheet, "filter" => "", "id" => sheet}, st)
      assert resp.type == "sheet"
      assert resp.sheet == sheet
      assert resp.id == sheet
      assert is_list(resp.sections)
      assert is_binary(Jason.encode!(resp))
    end

    ClientProtocol.cleanup(st)
  end

  test "block buffer includes header_blocks, footer_blocks, and handles block_click", %{st: st} do
    {_, st} = ClientProtocol.handle(%{"type" => "hello"}, st)
    buf = "*client-protocol-test-blocks*"

    {:ok, _} =
      Session.eval("""
      (begin
        (buffer-create "#{buf}")
        (buffer-set-local! "#{buf}" 'render-mode "blocks")
        (buffer-set-local! "#{buf}" 'render-blocks
          (list (list 'tag "c-actions" 'children
                      (list (list 'tag "button" 'class "c-action" 'text "Approve" 'click "test:approve")))))
        (buffer-set-local! "#{buf}" 'header-line-blocks
          (list (list 'tag "c-tabs" 'children
                      (list (list 'tag "c-tab" 'class "c-tab-on" 'text "Approvals" 'click "tab:approvals")))))
        (buffer-set-local! "#{buf}" 'footer-line-blocks
          (list (list 'tag "c-action" 'text "Refresh" 'click "act:refresh"))))
      """)

    {[msg | _], st} =
      ClientProtocol.handle(%{"type" => "sheet_pick", "sheet" => "buffers", "id" => buf}, st)

    assert msg.type == "state"
    assert msg.render_mode == "blocks"
    assert msg.header.buffer == buf
    assert [%{tag: "c-actions", children: [%{tag: "button", text: "Approve", click: "test:approve"}]}] = msg.blocks
    assert [%{tag: "c-tabs", children: [%{tag: "c-tab", text: "Approvals", click: "tab:approvals"}]}] = msg.header_blocks
    assert [%{tag: "c-action", text: "Refresh", click: "act:refresh"}] = msg.footer_blocks
    assert is_binary(Jason.encode!(msg))

    Session.eval(~s{(buffer-kill! "#{buf}")})
    ClientProtocol.cleanup(st)
  end

  test "editable text buffer exposes text and accepts buffer_set_text", %{st: st} do
    {_, st} = ClientProtocol.handle(%{"type" => "hello"}, st)
    buf = "*client-protocol-draft*"
    {:ok, _} = Session.eval(~s{(begin (buffer-create "#{buf}") (buffer-set-text! "#{buf}" "hello draft" #f) (buffer-set-read-only! "#{buf}" #f))})

    {[msg | _], st} =
      ClientProtocol.handle(%{"type" => "sheet_pick", "sheet" => "buffers", "id" => buf}, st)

    assert msg.render_mode == "text"
    assert msg.header.read_only == false
    assert msg.text == "hello draft"

    {[ack, next | _], st} =
      ClientProtocol.handle(
        %{"type" => "buffer_set_text", "buf" => buf, "text" => "updated draft", "id" => "d1"},
        st
      )

    assert ack == %{type: "ack", ok: true, id: "d1"}
    assert next.text == "updated draft"
    assert Buffer.text(buf) == "updated draft"

    Session.eval(~s{(buffer-kill! "#{buf}")})
    ClientProtocol.cleanup(st)
  end

  test "minibuffer prompt opens via mx and cancels via C-g", %{st: st} do
    {_, st} = ClientProtocol.handle(%{"type" => "hello"}, st)
    {[msg | _], st} = ClientProtocol.handle(%{"type" => "nav", "to" => "mx"}, st)
    assert is_map(msg.minibuffer)
    assert is_list(msg.minibuffer.candidates)
    assert is_binary(Jason.encode!(msg))

    {[after_cancel | _], st} = ClientProtocol.handle(%{"type" => "key", "k" => "C-g"}, st)
    assert after_cancel.minibuffer == nil

    ClientProtocol.cleanup(st)
  end
end
