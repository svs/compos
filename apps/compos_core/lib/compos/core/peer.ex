defmodule Compos.Core.Peer do
  @moduledoc """
  Another replica, reached over its own JSON-RPC socket. Mechanism only: what
  to sync, when, and with whom is Scheme (`scheme/packages/peers.scm`).

  A peer is a home, so it is named by the socket that home listens on. A local
  path reaches a daemon on this machine; `host:/path` reaches one over ssh,
  through the same `~/.ssh/config` that remote buffers already use.

  The call is `eval`, because eval is the API. Nothing here knows what a
  buffer is: it sends Scheme and returns what came back.
  """

  require Logger

  alias Compos.Core.{JsonRpc, Remote}

  @connect_timeout 5_000
  @call_timeout 30_000

  @doc """
  Evaluate `code` on the peer and return its printed result.

  `{:ok, printed}` when the peer answered, `{:error, reason}` when it could not
  be reached or refused. A peer that is off is an ordinary error, not a crash:
  replicas go away, and the ones still here keep working.
  """
  def eval(peer, code) when is_binary(code) do
    request = JsonRpc.request(1, "eval", %{code: code})

    with {:ok, line} <- send_line(peer, IO.iodata_to_binary(JsonRpc.encode(request))),
         {:ok, %{"result" => result}} <- decode(line) do
      {:ok, result}
    else
      {:ok, %{"error" => %{"message" => message}}} -> {:error, message}
      {:error, reason} -> {:error, reason}
      other -> {:error, other}
    end
  end

  # A local socket: talk to it directly.
  defp send_line(path, line) when is_binary(path) do
    if String.contains?(path, ":"), do: send_over_ssh(path, line), else: send_local(path, line)
  end

  defp send_local(path, line) do
    case :gen_tcp.connect(
           {:local, path},
           0,
           [:binary, active: false, packet: :line],
           @connect_timeout
         ) do
      {:ok, sock} ->
        try do
          with :ok <- :gen_tcp.send(sock, line),
               {:ok, reply} <- :gen_tcp.recv(sock, 0, @call_timeout) do
            {:ok, reply}
          end
        after
          :gen_tcp.close(sock)
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  # `host:/path`: the remote daemon's socket, reached the way remote buffers
  # already are. Its own `nc -U` does the talking on the far side.
  # nc -N -U in python3: stdin to the socket, close our side, the reply to stdout.
  @py_bridge "import socket,sys\ns=socket.socket(socket.AF_UNIX)\ns.connect(sys.argv[1])\ns.sendall(sys.stdin.buffer.read())\ns.shutdown(socket.SHUT_WR)\nwhile True:\n d=s.recv(65536)\n if not d: break\n sys.stdout.buffer.write(d)\n"

  defp send_over_ssh(spec, line) do
    [host, path] = String.split(spec, ":", parts: 2)

    # One request line, then -N closes our side so nc exits once the reply is in;
    # without it nc holds the socket open and the call never returns. A host
    # without nc (a fresh Arch or minimal image) talks through python3 instead.
    request = String.trim_trailing(line, "\n")
    q = shell_quote(path)

    Remote.sh_out(
      host,
      "printf '%s\\n' " <> shell_quote(request) <>
        " | if command -v nc >/dev/null 2>&1; then nc -N -U " <> q <>
        "; else python3 -c " <> shell_quote(@py_bridge) <> " " <> q <> "; fi"
    )
  end

  defp shell_quote(s), do: "'" <> String.replace(s, "'", "'\\''") <> "'"

  defp decode(line) do
    case Jason.decode(String.trim(line)) do
      {:ok, %{} = map} -> {:ok, map}
      _ -> {:error, :unreadable_reply}
    end
  end
end
