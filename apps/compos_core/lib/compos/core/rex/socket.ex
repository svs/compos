defmodule Compos.Core.Rex.Socket do
  @moduledoc """
  A WebSocket client over a Unix socket, as a Rex server speaks it: one
  HTTP upgrade to a resource and a subprotocol, then frames. Rex's control
  connection (`/api/control`, `rex.control.v1`) carries JSON text frames;
  a block's data connection (`/api/data`, `rex.data.terminal.v1`) binary
  ones. Only the client side, so every frame it sends is masked.
  """

  @timeout 5_000

  @doc """
  Open PATH, upgrade to RESOURCE with PROTOCOL. Answers `{:ok, socket,
  leftover}`, the socket passive; LEFTOVER is what came after the upgrade,
  the start of the first frames.
  """
  def open(path, resource, protocol) do
    with {:ok, socket} <-
           :gen_tcp.connect({:local, path}, 0, [:binary, active: false, packet: :raw], @timeout),
         :ok <- :gen_tcp.send(socket, upgrade(resource, protocol)),
         {:ok, head, rest} <- read_head(socket, "") do
      if String.starts_with?(head, "HTTP/1.1 101") do
        {:ok, socket, rest}
      else
        :gen_tcp.close(socket)
        {:error, "upgrade refused: " <> (head |> String.split("\r\n") |> hd())}
      end
    end
  end

  defp upgrade(resource, protocol) do
    key = Base.encode64(:crypto.strong_rand_bytes(16))

    "GET #{resource} HTTP/1.1\r\nHost: localhost\r\nUpgrade: websocket\r\n" <>
      "Connection: Upgrade\r\nSec-WebSocket-Key: #{key}\r\nSec-WebSocket-Version: 13\r\n" <>
      "Sec-WebSocket-Protocol: #{protocol}\r\n\r\n"
  end

  defp read_head(socket, acc) do
    case :binary.split(acc, "\r\n\r\n") do
      [head, rest] ->
        {:ok, head, rest}

      [_] ->
        case :gen_tcp.recv(socket, 0, @timeout) do
          {:ok, data} -> read_head(socket, acc <> data)
          error -> error
        end
    end
  end

  @doc "Send TEXT as one text frame."
  def send_text(socket, text), do: :gen_tcp.send(socket, frame(0x1, text))

  @doc "Send BYTES as one binary frame."
  def send_binary(socket, bytes), do: :gen_tcp.send(socket, frame(0x2, bytes))

  @doc "A masked client frame of OPCODE and PAYLOAD, as iodata."
  def frame(opcode, payload) do
    length = byte_size(payload)
    mask = :crypto.strong_rand_bytes(4)

    head =
      cond do
        length < 126 -> <<1::1, 0::3, opcode::4, 1::1, length::7>>
        length < 65_536 -> <<1::1, 0::3, opcode::4, 1::1, 126::7, length::16>>
        true -> <<1::1, 0::3, opcode::4, 1::1, 127::7, length::64>>
      end

    [head, mask, masked(payload, mask)]
  end

  defp masked("", _mask), do: ""

  defp masked(payload, mask) do
    length = byte_size(payload)
    key = :binary.copy(mask, div(length, 4) + 1) |> binary_part(0, length)
    :crypto.exor(payload, key)
  end

  @doc "A decoder with nothing in it yet."
  def decoder, do: %{buffer: "", fragments: nil}

  @doc """
  Feed DATA to DECODER. Answers `{messages, decoder}`: each message is
  `{:text, t}`, `{:binary, b}`, `{:ping, p}`, `{:pong, p}` or `{:close,
  code, reason}`, in order. Fragments are joined into their message.
  """
  def decode(decoder, data), do: decode_frames(%{decoder | buffer: decoder.buffer <> data}, [])

  defp decode_frames(decoder, acc) do
    case take_frame(decoder.buffer) do
      {:ok, fin, opcode, payload, rest} ->
        {messages, decoder} = message(%{decoder | buffer: rest}, fin, opcode, payload)
        decode_frames(decoder, Enum.reverse(messages, acc))

      :more ->
        {Enum.reverse(acc), decoder}
    end
  end

  defp take_frame(<<fin::1, _::3, opcode::4, masked::1, 126::7, length::16, rest::binary>>),
    do: payload(fin, opcode, masked, length, rest)

  defp take_frame(<<fin::1, _::3, opcode::4, masked::1, 127::7, length::64, rest::binary>>),
    do: payload(fin, opcode, masked, length, rest)

  defp take_frame(<<fin::1, _::3, opcode::4, masked::1, length::7, rest::binary>>)
       when length < 126,
       do: payload(fin, opcode, masked, length, rest)

  defp take_frame(_), do: :more

  defp payload(fin, opcode, 0, length, rest) do
    case rest do
      <<payload::binary-size(length), rest::binary>> -> {:ok, fin, opcode, payload, rest}
      _ -> :more
    end
  end

  defp payload(fin, opcode, 1, length, rest) do
    case rest do
      <<mask::binary-size(4), payload::binary-size(length), rest::binary>> ->
        {:ok, fin, opcode, masked(payload, mask), rest}

      _ ->
        :more
    end
  end

  # control frames are never fragmented and may come between fragments
  defp message(decoder, _fin, 0x8, payload) do
    case payload do
      <<code::16, reason::binary>> -> {[{:close, code, reason}], decoder}
      _ -> {[{:close, 1005, ""}], decoder}
    end
  end

  defp message(decoder, _fin, 0x9, payload), do: {[{:ping, payload}], decoder}
  defp message(decoder, _fin, 0xA, payload), do: {[{:pong, payload}], decoder}

  defp message(%{fragments: nil} = decoder, 1, opcode, payload) when opcode in [0x1, 0x2],
    do: {[{kind(opcode), payload}], decoder}

  defp message(%{fragments: nil} = decoder, 0, opcode, payload) when opcode in [0x1, 0x2],
    do: {[], %{decoder | fragments: {opcode, [payload]}}}

  defp message(%{fragments: {opcode, parts}} = decoder, fin, 0x0, payload) do
    parts = [payload | parts]

    if fin == 1 do
      whole = parts |> Enum.reverse() |> IO.iodata_to_binary()
      {[{kind(opcode), whole}], %{decoder | fragments: nil}}
    else
      {[], %{decoder | fragments: {opcode, parts}}}
    end
  end

  defp message(decoder, _fin, _opcode, _payload), do: {[], decoder}

  defp kind(0x1), do: :text
  defp kind(0x2), do: :binary

  @doc "Answer a ping with its pong."
  def pong(socket, payload), do: :gen_tcp.send(socket, frame(0xA, payload))

  @doc "Close SOCKET, saying so first."
  def close(socket) do
    :gen_tcp.send(socket, frame(0x8, <<1000::16>>))
    :gen_tcp.close(socket)
  end
end
