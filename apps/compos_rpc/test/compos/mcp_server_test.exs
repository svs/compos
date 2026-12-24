defmodule Compos.McpServerTest do
  @moduledoc """
  The MCP socket end to end through compos-mcp-shim: a real subprocess
  speaking MCP on stdio, copied to this node's MCP socket. This is what an
  ACP adapter starts.
  """

  use ExUnit.Case

  test "initialize, tools/list, and a live tools/call against the registry" do
    slug = "proxy-ask-#{System.unique_integer([:positive])}"

    {:ok, _} =
      Compos.Core.Agent.start(slug, %{
        "backend" => "stub",
        "buffer" => "*agent: #{slug}*"
      })

    on_exit(fn ->
      Compos.Core.Agent.kill(slug)
      Compos.Core.kill_buffer("*agent: #{slug}*")
    end)

    Compos.Core.create_buffer("*proxy-doc*")
    on_exit(fn -> Compos.Core.kill_buffer("*proxy-doc*") end)
    {:ok, _} = Compos.Core.Session.eval(~s{(buffer-append! "*proxy-doc*" "hello from compos")})

    port =
      Port.open({:spawn_executable, Compos.Core.McpShim.path()}, [
        :binary,
        :exit_status,
        env: [
          {~c"COMPOS_MCP_SOCK", String.to_charlist(Compos.Rpc.McpServer.default_socket_path())},
          {~c"COMPOS_AGENT", String.to_charlist(slug)}
        ]
      ])

    send_msg(port, %{
      jsonrpc: "2.0",
      id: 1,
      method: "initialize",
      params: %{protocolVersion: "2025-06-18"}
    })

    assert %{"id" => 1, "result" => %{"serverInfo" => %{"name" => "compos"}}} = recv(port)

    send_msg(port, %{jsonrpc: "2.0", id: 2, method: "tools/list", params: %{}})
    assert %{"id" => 2, "result" => %{"tools" => tools}} = recv(port)
    assert "eval-scheme" in Enum.map(tools, & &1["name"])
    assert "ask" in Enum.map(tools, & &1["name"])

    send_msg(port, %{
      jsonrpc: "2.0",
      id: 3,
      method: "tools/call",
      params: %{name: "eval-scheme", arguments: %{code: ~s{(buffer-text "*proxy-doc*")}}}
    })

    # eval-scheme returns the printed value, quotes included
    assert %{"id" => 3, "result" => %{"content" => [%{"text" => ~s{"hello from compos"}}]}} =
             recv(port)

    # A response can exceed one socket read. Both ends must assemble the
    # newline-delimited frame instead of decoding the first received chunk.
    large = String.duplicate("large response line\n", 2_000)
    Compos.Core.create_buffer("*proxy-large*", text: large)
    on_exit(fn -> Compos.Core.kill_buffer("*proxy-large*") end)

    send_msg(port, %{
      jsonrpc: "2.0",
      id: 4,
      method: "tools/call",
      params: %{name: "eval-scheme", arguments: %{code: ~s{(buffer-text "*proxy-large*")}}}
    })

    assert %{"id" => 4, "result" => %{"content" => [%{"text" => returned}]}} = recv(port)
    assert returned == Jason.encode!(large)

    send_msg(port, %{
      jsonrpc: "2.0",
      id: 5,
      method: "tools/call",
      params: %{
        name: "ask",
        arguments: %{
          question: "Create a workspace?",
          answers: ["Yes", "No", "Show diff", "Explain"]
        }
      }
    })

    assert eventually(fn ->
             match?(
               %{question: %{question: "Create a workspace?", answers: [_, _, _, _]}},
               Compos.Core.Agent.info(slug)
             )
           end)

    %{question: %{id: question_id}} = Compos.Core.Agent.info(slug)

    assert :ok =
             Compos.Core.Principal.with(:user, fn ->
               Compos.Core.Agent.respond_question(slug, question_id, "Show diff")
             end)

    assert %{"id" => 5, "result" => %{"content" => [%{"text" => "Show diff"}]}} = recv(port)

    # An image file arrives as MCP image content. Its raw bytes are not
    # UTF-8, and a text reply with them killed the call with no answer.
    dir = Path.join(System.tmp_dir!(), "proxy-image-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)
    png = <<0x89, "PNG\r\n", 0x1A, "\n", 0, 0, 0, 13, 0xFF, 0xFE>>
    File.write!(Path.join(dir, "shot.png"), png)
    File.write!(Path.join(dir, "blob.bin"), png)

    send_msg(port, %{
      jsonrpc: "2.0",
      id: 6,
      method: "tools/call",
      params: %{name: "read-file", arguments: %{path: Path.join(dir, "shot.png")}}
    })

    assert %{"id" => 6, "result" => %{"content" => [%{"type" => "text"}, image]}} = recv(port)
    assert image["type"] == "image"
    assert image["mimeType"] == "image/png"
    assert Base.decode64!(image["data"]) == png

    send_msg(port, %{
      jsonrpc: "2.0",
      id: 7,
      method: "tools/call",
      params: %{name: "read-file", arguments: %{path: Path.join(dir, "blob.bin")}}
    })

    assert %{"id" => 7, "result" => %{"content" => [%{"text" => text}]}} = recv(port)
    assert text =~ "is a binary file"

    Port.close(port)
  end

  test "a large request frame arrives whole, and a half-close ends the connection" do
    {:ok, sock} =
      :gen_tcp.connect(
        {:local, String.to_charlist(Compos.Rpc.McpServer.default_socket_path())},
        0,
        [:binary, active: false, packet: :raw],
        5_000
      )

    big = String.duplicate("x", 300_000)
    code = ~s{(string-length "#{big}")}

    frame =
      Jason.encode!(%{
        jsonrpc: "2.0",
        id: 1,
        method: "tools/call",
        params: %{name: "eval-scheme", arguments: %{code: code}}
      })

    # no slug: an empty first line names no agent
    :ok = :gen_tcp.send(sock, "\n" <> frame <> "\n")
    :ok = :gen_tcp.shutdown(sock, :write)

    {:ok, reply} = recv_all(sock, "")
    assert %{"id" => 1, "result" => %{"content" => [%{"text" => "300000"}]}} = Jason.decode!(reply)
  end

  describe "who a socket call acts for" do
    test "an agent's eval-scheme and eval-scheme-read act for that agent, on the audit log too" do
      slug = "mcp-principal-#{System.unique_integer([:positive])}"
      sock = mcp_connect(slug)

      # tools/list first: it tells the server which tools are reads, and a
      # read runs in a process of its own
      assert %{"result" => %{"tools" => _}} = call(sock, "tools/list", %{})

      for tool <- ["eval-scheme", "eval-scheme-read"] do
        assert tool_text(sock, tool, "(current-principal)") == ~s("agent:#{slug}")
      end

      var = "MCP_PRINCIPAL_#{System.unique_integer([:positive])}"
      tool_text(sock, "eval-scheme", ~s{(getenv "#{var}")})
      assert [row] = audit_rows(&(&1.target == var))
      assert row.principal == {:agent, slug}
      assert row.chat == slug

      # the read tool's own rows: the lane verdict and the eval primitive
      mark = "mcp-read-#{System.unique_integer([:positive])}"
      tool_text(sock, "eval-scheme-read", ~s{(string-length "#{mark}")})
      rows = audit_rows(&(is_binary(&1.target) and &1.target =~ mark))
      assert rows != []
      assert Enum.uniq(Enum.map(rows, &{&1.principal, &1.chat})) == [{{:agent, slug}, slug}]

      :gen_tcp.close(sock)
    end

    test "a connection that names no agent, and the CLI socket, act for nobody" do
      sock = mcp_connect("")
      assert tool_text(sock, "eval-scheme", "(current-principal)") == ~s("nobody")
      :gen_tcp.close(sock)

      sock = connect(Compos.Rpc.Server.default_socket_path())
      assert %{"result" => ~s("nobody")} = call(sock, "eval", %{code: "(current-principal)"})
      :gen_tcp.close(sock)
    end

    # The accept loops start at boot. They once kept the boot version of
    # their module after a hot reload, so agents ran without a principal.
    test "a connection made after a hot reload runs the reloaded code" do
      # each reloaded version answers ping in its own way
      reloaded(Compos.Rpc.McpServer, "reply(st, id, %{})", ~s|reply(st, id, %{v: "new"})|, fn ->
        sock = mcp_connect("reload-agent")
        assert %{"result" => %{"v" => "new"}} = call(sock, "ping", %{})
        :gen_tcp.close(sock)
      end)

      reloaded(Compos.Rpc.Server, ~s("pong"), ~s("new pong"), fn ->
        sock = connect(Compos.Rpc.Server.default_socket_path())
        assert %{"result" => "new pong"} = call(sock, "ping", %{})
        :gen_tcp.close(sock)
      end)
    end
  end

  # run FUN with MOD hot-reloaded from its source, OLD replaced by NEW,
  # and load the real version again after it
  defp reloaded(mod, old, new, fun) do
    {^mod, beam, file} = :code.get_object_code(mod)
    path = to_string(mod.module_info(:compile)[:source])
    source = File.read!(path)
    assert String.contains?(source, old)

    # the compile loads the new version; the running one becomes the old
    ExUnit.CaptureIO.capture_io(:stderr, fn ->
      [{^mod, _}] = source |> String.replace(old, new) |> Code.compile_string(path)
    end)

    try do
      fun.()
    after
      :code.purge(mod)
      {:module, ^mod} = :code.load_binary(mod, file, beam)
    end
  end

  defp audit_rows(fun),
    do: Compos.Core.Door.Audit.recent(nil, Compos.Core.Door.Audit.cap()) |> Enum.filter(fun)

  defp connect(path) do
    opts = [:binary, active: false, packet: :raw]
    {:ok, sock} = :gen_tcp.connect({:local, String.to_charlist(path)}, 0, opts, 5_000)
    sock
  end

  # the first line names the agent, as the shim sends it
  defp mcp_connect(slug) do
    sock = connect(Compos.Rpc.McpServer.default_socket_path())
    :ok = :gen_tcp.send(sock, slug <> "\n")
    sock
  end

  defp call(sock, method, params) do
    msg = %{jsonrpc: "2.0", id: 1, method: method, params: params}
    :ok = :gen_tcp.send(sock, Jason.encode!(msg) <> "\n")
    sock |> recv_frame("") |> Jason.decode!()
  end

  defp tool_text(sock, tool, code) do
    params = %{name: tool, arguments: %{code: code}}
    %{"result" => %{"content" => [%{"text" => text}]}} = call(sock, "tools/call", params)
    text
  end

  defp recv_frame(sock, acc) do
    {:ok, chunk} = :gen_tcp.recv(sock, 0, 15_000)
    acc = acc <> chunk
    if String.ends_with?(acc, "\n"), do: acc, else: recv_frame(sock, acc)
  end

  # the server closes after it answers the last call; read until it does
  defp recv_all(sock, acc) do
    case :gen_tcp.recv(sock, 0, 15_000) do
      {:ok, chunk} -> recv_all(sock, acc <> chunk)
      {:error, :closed} -> {:ok, String.trim(acc)}
      error -> error
    end
  end

  defp eventually(fun, tries \\ 40) do
    cond do
      fun.() -> true
      tries == 0 -> false
      true -> Process.sleep(25) && eventually(fun, tries - 1)
    end
  end

  defp send_msg(port, msg), do: Port.command(port, Jason.encode!(msg) <> "\n")

  # skip non-JSON stdout chatter (elixir boot warnings etc.)
  defp recv(port, acc \\ "") do
    receive do
      {^port, {:data, data}} ->
        acc = acc <> data

        case String.split(acc, "\n", parts: 2) do
          [line, rest] ->
            case Jason.decode(line) do
              {:ok, msg} -> msg
              {:error, _} -> recv(port, rest)
            end

          [_] ->
            recv(port, acc)
        end

      {^port, {:exit_status, s}} ->
        flunk("proxy exited: #{s}")
    after
      15_000 -> flunk("no proxy response")
    end
  end
end
