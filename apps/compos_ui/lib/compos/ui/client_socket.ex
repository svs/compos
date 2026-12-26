defmodule Compos.Ui.ClientSocket do
  @moduledoc """
  Raw JSON WebSocket transport for native and mobile compos clients.

  Mounted at `/client` in `Compos.Ui.Endpoint`. Enforces `Compos.Ui.Reach`
  on peer IP in `connect/1`, then delegates all messages and core PubSub
  updates to `Compos.Ui.ClientProtocol`.
  """

  @behaviour Phoenix.Socket.Transport

  alias Compos.Core.Pairing
  alias Compos.Ui.{ClientProtocol, Reach}

  @doc """
  Admit local/tailnet origins plus this machine's own interface IPs (iOS
  WebSocket clients stamp Origin: http://<host-ip>:<port> when connecting
  over LAN with a pairing token). Paired token or Reach IP is still
  enforced in `connect/1`.
  """
  def origin_ok?(%URI{host: host} = uri) when is_binary(host) do
    Reach.local_origin?(uri) or own_interface_ip?(host)
  end

  def origin_ok?(_), do: false

  defp own_interface_ip?(host) do
    host = host |> String.trim_leading("[") |> String.trim_trailing("]")

    with {:ok, ip} <- :inet.parse_address(String.to_charlist(host)),
         {:ok, ifs} <- :inet.getifaddrs() do
      Enum.any?(ifs, fn {_, opts} -> {:addr, ip} in opts end)
    else
      _ -> false
    end
  end

  @impl true
  def child_spec(_opts), do: :ignore

  @impl true
  def connect(%{connect_info: %{peer_data: %{address: ip}}} = info) do
    token = get_in(info, [:params, "token"])

    if Reach.allowed_ip?(ip) or Pairing.valid_token?(token) do
      {:ok, ClientProtocol.new()}
    else
      :error
    end
  end

  def connect(%{params: %{"token" => token}}) do
    if Pairing.valid_token?(token), do: {:ok, ClientProtocol.new()}, else: :error
  end

  def connect(_state), do: :error

  @impl true
  def init(state) do
    {:ok, state}
  end

  @impl true
  def handle_in({text, _opts}, state) do
    case Jason.decode(text) do
      {:ok, msg} when is_map(msg) ->
        {outgoing, next_state} = ClientProtocol.handle(msg, state)
        push_all(outgoing, next_state)

      _ ->
        push_all([%{type: "error", message: "invalid json"}], state)
    end
  end

  @impl true
  def handle_info({:client_push, text}, state), do: {:push, {:text, text}, state}
  def handle_info({:frame_change, _}, state), do: refresh(state)
  def handle_info({:editor_change, _}, state), do: refresh(state)
  def handle_info({:buffer_display, _}, state), do: refresh(state)
  def handle_info({:buffer_change, _, _}, state), do: refresh(state)
  def handle_info(_msg, state), do: {:ok, state}

  @impl true
  def terminate(_reason, state) do
    ClientProtocol.cleanup(state)
    :ok
  end

  defp refresh(state) do
    {outgoing, next_state} = ClientProtocol.on_change(state)
    push_all(outgoing, next_state)
  end

  defp push_all([], state), do: {:ok, state}

  defp push_all([first | rest], state) do
    Enum.each(rest, fn m -> send(self(), {:client_push, Jason.encode!(m)}) end)
    {:push, {:text, Jason.encode!(first)}, state}
  end
end
