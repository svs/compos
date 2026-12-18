defmodule Compos.Core.Rex.Prims do
  @moduledoc "The Scheme primitives of the Rex connection; the policy is in Scheme (`rex.scm`)."

  import Compos.Core.Prims

  alias Compos.Core.{Rex, Roots, Session}

  @doc "Every primitive under its {name, doc} key."
  def entries do
    %{
      {"rex-default-socket",
       "(rex-default-socket) — the Unix socket of this machine's Rex server."} => fn [] ->
        Rex.default_socket()
      end,
      {"rex-connect!",
       "(rex-connect! NAME PATH) — connect to the Rex server at the socket PATH as NAME; #t."} =>
        fn [name, path] ->
          case Rex.start(s(name), s(path)) do
            {:ok, _} -> true
            {:error, reason} -> raise_scheme("rex-connect!: #{inspect(reason)}")
          end
        end,
      {"rex-on-event!",
       "(rex-on-event! HANDLER) — set the one handler of every Rex connection's events: (HANDLER NAME JSON), in order; #f clears it."} =>
        fn [handler] ->
          if handler == false,
            do: Roots.drop({:on_event, "rex"}),
            else: Roots.put({:on_event, "rex"}, handler)

          :void
        end,
      {"rex-disconnect!", "(rex-disconnect! NAME) — close the Rex connection NAME."} =>
        fn [name] ->
          Rex.stop(s(name))
          :void
        end,
      {"rex-connections", "(rex-connections) — the names of the open Rex connections."} =>
        fn [] -> Rex.names() end,
      {"rex-info",
       "(rex-info NAME) — plist name path status client-id server-revision error, or #f."} =>
        fn [name] ->
          case Rex.info(s(name)) do
            nil -> false
            info -> Compos.Core.Events.scheme(info)
          end
        end,
      {"rex-log", "(rex-log NAME) — ((time dir text) ...), the frames of connection NAME, oldest first."} =>
        fn [name] ->
          Enum.map(Rex.log(s(name)), fn e -> [e.at, Atom.to_string(e.dir), e.text] end)
        end,
      {"rex-call",
       "(rex-call NAME METHOD JSON CB) — send METHOD with the JSON payload; CB gets (OK? JSON-OR-MESSAGE)."} =>
        fn [name, method, json, callback] ->
          payload =
            case Jason.decode(s(json)) do
              {:ok, map} when is_map(map) -> map
              _ -> raise_scheme("rex-call: the payload is not a JSON object")
            end

          Rex.request(s(name), s(method), payload, rex_cb(callback))
          :void
        end,
      {"rex-block-open!",
       "(rex-block-open! BUF NAME SESSION BLOCK) — show BLOCK of SESSION on connection NAME in BUF as a terminal; #t."} =>
        fn [buffer, name, session, block] ->
          case Rex.Block.start(s(buffer), s(name), s(session), s(block)) do
            {:ok, _} -> true
            {:error, {:already_started, _}} -> true
            {:error, reason} -> raise_scheme("rex-block-open!: #{inspect(reason)}")
          end
        end,
      {"rex-block-of",
       "(rex-block-of BUF) — (NAME SESSION BLOCK) of the Rex block BUF shows, or #f."} =>
        fn [buffer] ->
          case Rex.Block.of(s(buffer)) do
            {name, session, block} -> [name, session, block]
            _ -> false
          end
        end
    }
  end

  # A GC-rooted result callback: it fires from the connection's process,
  # so the Scheme apply moves to a task.
  defp rex_cb(callback) do
    callback = Compos.Scheme.Eval.keep_principal(callback)
    refkey = {:rex_call, make_ref()}
    Roots.hold(refkey, callback)
    {fid, buffer} = {Compos.Core.Frame.current(), Compos.Core.Frame.buffer_context()}

    fn result ->
      Task.Supervisor.start_child(Compos.Core.TaskSupervisor, fn ->
        try do
          Session.apply_callback(callback, args(result), fid, nil, buffer)
        after
          Roots.drop(refkey)
        end
      end)
    end
  end

  defp args({:ok, payload}), do: [true, Jason.encode!(payload)]
  defp args({:error, message}), do: [false, to_string(message)]
end
