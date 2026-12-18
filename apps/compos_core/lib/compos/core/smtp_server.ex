defmodule Compos.Core.SmtpServer do
  @moduledoc """
  Programmable SMTP servers and client delivery owned by Scheme callers.

  Each named server has its own gen_smtp listener and one Scheme handler.
  gen_smtp owns sockets and the RFC 5321 wire protocol. Scheme owns
  addresses, peer rules, storage, and routing policy.
  """

  use GenServer, restart: :temporary

  alias Compos.Core.{Roots, Session}

  @registry Compos.Core.SmtpServerRegistry
  @supervisor Compos.Core.SmtpServerSupervisor
  @default_max_body 10_485_760
  @default_timeout 15_000
  @default_max_sessions 40

  defmodule Handler do
    @moduledoc false
    @behaviour :gen_smtp_server_session

    @impl true
    def init(hostname, session_count, address, options) do
      max_sessions = Keyword.get(options, :max_sessions, 40)

      if session_count > max_sessions do
        {:stop, :normal, ["421 ", hostname, " too busy"]}
      else
        state = %{
          name: Keyword.fetch!(options, :name),
          max_body: Keyword.fetch!(options, :max_body),
          peer: address |> :inet.ntoa() |> to_string(),
          helo: ""
        }

        {:ok, [hostname, " ESMTP compos"], state}
      end
    end

    @impl true
    def handle_HELO(hostname, state) do
      {:ok, state.max_body, %{state | helo: to_string(hostname)}}
    end

    @impl true
    def handle_EHLO(hostname, extensions, state) do
      exts = [
        {~c"SIZE", Integer.to_charlist(state.max_body)}
        | Enum.reject(extensions, fn {k, _} -> to_string(k) == "SIZE" end)
      ]

      {:ok, exts, %{state | helo: to_string(hostname)}}
    end

    @impl true
    def handle_MAIL(_from, state), do: {:ok, state}

    @impl true
    def handle_MAIL_extension(_ext, state), do: {:ok, state}

    @impl true
    def handle_RCPT(_to, state), do: {:ok, state}

    @impl true
    def handle_RCPT_extension(_ext, state), do: {:ok, state}

    @impl true
    def handle_DATA(_from, _to, data, state) when byte_size(data) > state.max_body do
      {:error, "552 message exceeds size limit", state}
    end

    def handle_DATA(from, to, data, state) do
      request = [
        {:sym, "from"},
        to_string(from),
        {:sym, "to"},
        Enum.map(to, &to_string/1),
        {:sym, "raw"},
        to_string(data),
        {:sym, "peer"},
        state.peer,
        {:sym, "helo"},
        state.helo,
        {:sym, "server"},
        state.name
      ]

      case Compos.Core.SmtpServer.dispatch(state.name, request) do
        {:ok, message} -> {:ok, message, state}
        {:error, message} -> {:error, message, state}
      end
    end

    @impl true
    def handle_RSET(state), do: state

    @impl true
    def handle_STARTTLS(state), do: state

    @impl true
    def handle_VRFY(_address, state), do: {:error, "252 VRFY disabled", state}

    @impl true
    def handle_other(verb, _args, state),
      do: {["500 unrecognized command: ", verb], state}

    @impl true
    def handle_info(_info, state), do: {:noreply, state}

    @impl true
    def code_change(_old_vsn, state, _extra), do: {:ok, state}

    @impl true
    def terminate(reason, state), do: {:ok, reason, state}
  end

  @doc "Start one named SMTP server. Port zero asks the OS for an unused port."
  def start(name, spec, handler) when is_binary(name) and is_map(spec) do
    handler = Compos.Scheme.Eval.keep_principal(handler)

    cond do
      not Regex.match?(~r/^[a-z0-9._@-]+$/, name) ->
        {:error, "smtp server names are [a-z0-9._@-]: #{name}"}

      whereis(name) != nil ->
        {:error, "smtp server already exists: #{name}"}

      true ->
        lane = {:smtp_server, name}

        child = %{
          id: {__MODULE__, name},
          start: {__MODULE__, :start_link, [{name, spec, handler, lane}]},
          restart: :temporary
        }

        case DynamicSupervisor.start_child(@supervisor, child) do
          {:ok, pid} -> {:ok, detail(pid)}
          {:error, reason} -> {:error, start_error(reason)}
        end
    end
  end

  def start_link({name, spec, handler, lane}) do
    GenServer.start_link(__MODULE__, {name, spec, handler, lane},
      name: {:via, Registry, {@registry, name}}
    )
  end

  @doc "Stop one SMTP server. Stopping a missing server succeeds."
  def stop(name) do
    result =
      case whereis(name) do
        nil -> :ok
        pid -> DynamicSupervisor.terminate_child(@supervisor, pid)
      end

    stop_ranch({__MODULE__, name})
    Roots.drop({:smtp_server_handler, name})
    result
  end

  def whereis(name) do
    case Registry.lookup(@registry, name) do
      [{pid, _}] -> pid
      [] -> nil
    end
  end

  @doc "Return all running SMTP servers in name order."
  def servers do
    Registry.select(@registry, [{{:"$1", :"$2", :_}, [], [{{:"$1", :"$2"}}]}])
    |> Enum.flat_map(fn {_name, pid} -> if d = safe_detail(pid), do: [d], else: [] end)
    |> Enum.sort_by(& &1.name)
  end

  def detail(name) when is_binary(name) do
    case whereis(name) do
      nil -> nil
      pid -> safe_detail(pid)
    end
  end

  def detail(pid) when is_pid(pid), do: GenServer.call(pid, :detail)

  defp safe_detail(pid) do
    GenServer.call(pid, :detail)
  catch
    :exit, _reason -> nil
  end

  @doc "Send one RFC 5322 message via SMTP."
  def send_mail(spec, from, to, raw) when is_map(spec) and is_binary(from) and is_binary(raw) do
    with {:ok, recipients} <- normalize_recipients(to),
         {:ok, opts} <- client_options(spec, recipients) do
      email = {to_charlist(from), Enum.map(recipients, &to_charlist/1), raw}

      case :gen_smtp_client.send_blocking(email, opts) do
        receipt when is_binary(receipt) ->
          {:ok, String.trim(receipt)}

        {:error, type, message} ->
          {:error, format_client_error(type, message)}

        {:error, reason} ->
          {:error, format_client_error(:error, reason)}

        other ->
          {:error, inspect(other)}
      end
    end
  rescue
    error -> {:error, Exception.message(error)}
  catch
    :exit, reason -> {:error, inspect(reason)}
  end

  @doc false
  def dispatch(name, request) do
    with pid when is_pid(pid) <- whereis(name),
         %{handler: handler, lane: lane} <- GenServer.call(pid, :handler),
         {:ok, value} <- Session.call_fn(handler, [request], nil, lane, "smtp server #{name}") do
      smtp_response(value)
    else
      nil -> {:error, "421 smtp server stopped"}
      {:error, reason} -> {:error, "451 #{clean_line(to_string(reason))}"}
    end
  rescue
    error -> {:error, "451 smtp handler failed: #{clean_line(Exception.message(error))}"}
  catch
    :exit, reason -> {:error, "451 smtp handler failed: #{clean_line(inspect(reason))}"}
  end

  @impl true
  def init({name, spec, handler, lane}) do
    Process.flag(:trap_exit, true)
    with {:ok, ip, host, family} <- bind_address(Map.get(spec, "host", "127.0.0.1")),
         {:ok, port} <- port(Map.get(spec, "port", 0)),
         {:ok, max_body} <- max_body(Map.get(spec, "max-body", @default_max_body)),
         {:ok, domain} <- domain(Map.get(spec, "domain", default_domain())),
         ranch_ref <- {__MODULE__, name},
         {:ok, _listener} <-
           :gen_smtp_server.start(ranch_ref, Handler, [
             {:domain, to_charlist(domain)},
             {:address, ip},
             {:family, family},
             {:port, port},
             {:sessionoptions,
              [
                {:callbackoptions,
                 [name: name, max_body: max_body, max_sessions: @default_max_sessions]}
              ]}
           ]),
         bound_port when is_integer(bound_port) <- :ranch.get_port(ranch_ref) do
      Roots.hold({:smtp_server_handler, name}, handler)

      {:ok,
       %{
         name: name,
         host: host,
         port: bound_port,
         domain: domain,
         max_body: max_body,
         handler: handler,
         lane: lane,
         ranch_ref: ranch_ref
       }}
    else
      {:error, reason} -> {:stop, reason}
      other -> {:stop, "could not start smtp server: #{inspect(other)}"}
    end
  end

  @impl true
  def handle_call(:detail, _from, state) do
    {:reply, Map.take(state, [:name, :host, :port, :domain, :max_body]), state}
  end

  def handle_call(:handler, _from, state) do
    {:reply, Map.take(state, [:handler, :lane]), state}
  end

  @impl true
  def terminate(_reason, state) do
    stop_ranch(state.ranch_ref)
    Roots.drop({:smtp_server_handler, state.name})
    :ok
  end

  defp stop_ranch(ref) do
    try do
      :gen_smtp_server.stop(ref)
    catch
      _, _ -> :ok
    end
  end

  defp smtp_response(true), do: {:ok, "ok"}
  defp smtp_response(false), do: {:error, "550 message rejected"}
  defp smtp_response(msg) when is_binary(msg), do: {:ok, clean_line(msg)}

  defp smtp_response([{:sym, "error"}, msg]),
    do: {:error, ensure_code(550, to_string(msg))}

  defp smtp_response([{:sym, "ok"}, msg]),
    do: {:ok, clean_line(to_string(msg))}

  defp smtp_response(plist) when is_list(plist) do
    values =
      plist
      |> Enum.chunk_every(2)
      |> Map.new(fn
        [{:sym, key}, value] -> {key, value}
        [key, value] -> {to_string(key), value}
      end)

    status = Map.get(values, "status", 250)
    body = to_string(Map.get(values, "body", if(status >= 400, do: "rejected", else: "ok")))

    cond do
      not (is_integer(status) and status in 200..599) ->
        {:error, "451 smtp handler returned invalid status"}

      status >= 400 ->
        {:error, ensure_code(status, body)}

      true ->
        {:ok, clean_line(body)}
    end
  end

  defp smtp_response(_), do: {:ok, "ok"}

  defp ensure_code(code, msg) do
    clean = clean_line(msg)
    if Regex.match?(~r/^[45][0-9]{2}\b/, clean), do: clean, else: "#{code} #{clean}"
  end

  defp clean_line(str) do
    str
    |> String.replace(~r/[\r\n]+/, " ")
    |> String.trim()
  end

  defp normalize_recipients(to) when is_binary(to) and byte_size(to) > 0, do: {:ok, [to]}

  defp normalize_recipients(to) when is_list(to) and to != [] do
    if Enum.all?(to, &(is_binary(&1) and byte_size(&1) > 0)),
      do: {:ok, to},
      else: {:error, "recipients must be non-empty email address strings"}
  end

  defp normalize_recipients(_), do: {:error, "at least one recipient is required"}

  defp client_options(spec, [first_to | _]) do
    relay_given = Map.get(spec, "relay")

    with {:ok, relay, default_no_mx} <- resolve_relay(relay_given, first_to),
         {:ok, tls} <- atom_option(Map.get(spec, "tls", "if_available"), [:if_available, :never, :always], "tls"),
         {:ok, auth} <- atom_option(Map.get(spec, "auth", "if_available"), [:if_available, :never, :always], "auth"),
         {:ok, timeout} <- positive_int(Map.get(spec, "timeout", @default_timeout), "timeout"),
         {:ok, retries} <- non_neg_int(Map.get(spec, "retries", 0), "retries") do
      no_mx =
        case Map.fetch(spec, "no-mx-lookups") do
          {:ok, v} when is_boolean(v) -> v
          _ -> default_no_mx
        end

      opts = [
        {:relay, relay},
        {:no_mx_lookups, no_mx},
        {:tls, tls},
        {:ssl, Map.get(spec, "ssl", false) == true},
        {:auth, auth},
        {:retries, retries},
        {:timeout, timeout}
      ]

      opts =
        case Map.get(spec, "port") do
          nil -> opts
          p when is_integer(p) and p in 1..65_535 -> [{:port, p} | opts]
          _ -> opts
        end

      opts =
        case Map.get(spec, "hostname") do
          h when is_binary(h) and h != "" -> [{:hostname, to_charlist(h)} | opts]
          _ -> opts
        end

      opts =
        case {Map.get(spec, "username"), Map.get(spec, "password")} do
          {u, p} when is_binary(u) and is_binary(p) ->
            [{:username, to_charlist(u)}, {:password, to_charlist(p)} | opts]

          _ ->
            opts
        end

      {:ok, opts}
    end
  end

  defp resolve_relay(relay, _first_to) when is_binary(relay) and relay != "" do
    {:ok, to_charlist(relay), true}
  end

  defp resolve_relay(_, first_to) do
    case String.split(first_to, "@", parts: 2) do
      [_local, host] when host != "" -> {:ok, to_charlist(host), false}
      _ -> {:error, "cannot infer relay domain from recipient: #{first_to}"}
    end
  end

  defp atom_option(v, allowed, label) when is_binary(v) do
    case Enum.find(allowed, &(Atom.to_string(&1) == v)) do
      nil -> {:error, "invalid #{label}: #{v}"}
      atom -> {:ok, atom}
    end
  end

  defp atom_option({:sym, v}, allowed, label), do: atom_option(v, allowed, label)
  defp atom_option(v, allowed, label) when is_atom(v) do
    if v in allowed, do: {:ok, v}, else: {:error, "invalid #{label}: #{v}"}
  end
  defp atom_option(_, _allowed, label), do: {:error, "invalid #{label}"}

  defp positive_int(n, _label) when is_integer(n) and n > 0, do: {:ok, n}
  defp positive_int(_, label), do: {:error, "#{label} must be a positive integer"}

  defp non_neg_int(n, _label) when is_integer(n) and n >= 0, do: {:ok, n}
  defp non_neg_int(_, label), do: {:error, "#{label} must be a non-negative integer"}

  defp format_client_error(type, message) when is_binary(message),
    do: "#{type}: #{String.trim(message)}"

  defp format_client_error(type, {reason, detail}) when is_binary(detail),
    do: "#{type}: #{reason} #{String.trim(detail)}"

  defp format_client_error(type, message),
    do: "#{type}: #{inspect(message)}"

  defp bind_address("127.0.0.1"), do: {:ok, {127, 0, 0, 1}, "127.0.0.1", :inet}
  defp bind_address("localhost"), do: {:ok, {127, 0, 0, 1}, "127.0.0.1", :inet}
  defp bind_address("loopback"), do: {:ok, {127, 0, 0, 1}, "127.0.0.1", :inet}
  defp bind_address("0.0.0.0"), do: {:ok, {0, 0, 0, 0}, "0.0.0.0", :inet}
  defp bind_address("any"), do: {:ok, {0, 0, 0, 0}, "0.0.0.0", :inet}

  defp bind_address(host) when is_binary(host) do
    case :inet.parse_address(to_charlist(host)) do
      {:ok, ip} when tuple_size(ip) == 4 ->
        {:ok, ip, host, :inet}

      {:ok, ip} when tuple_size(ip) == 8 ->
        {:ok, ip, host, :inet6}

      {:error, _} ->
        {:error, "smtp server host must be an IP address, localhost, loopback, or any"}
    end
  end

  defp bind_address(_), do: {:error, "smtp server host must be a string"}

  defp port(port) when is_integer(port) and port in 0..65_535, do: {:ok, port}
  defp port(_), do: {:error, "smtp server port must be an integer from 0 through 65535"}

  defp max_body(bytes) when is_integer(bytes) and bytes > 0, do: {:ok, bytes}
  defp max_body(_), do: {:error, "smtp server max-body must be a positive integer"}

  defp domain(d) when is_binary(d) and d != "", do: {:ok, d}
  defp domain(_), do: {:error, "smtp server domain must be a non-empty string"}

  defp default_domain do
    case :inet.gethostname() do
      {:ok, name} -> to_string(name)
      _ -> "compos.local"
    end
  end

  defp start_error({:shutdown, reason}), do: start_error(reason)
  defp start_error({:failed_to_start_child, _child, reason}), do: start_error(reason)
  defp start_error(reason) when is_binary(reason), do: reason
  defp start_error(reason), do: inspect(reason)
end
