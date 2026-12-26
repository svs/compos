defmodule Compos.Core.SchemeAPI do
  @moduledoc """
  The complete primitive surface exposed to Scheme. Deliberately small: raw
  buffer/point mutations, window-tree mutations, minibuffer activation, keymap
  table entry, kill-ring access. Everything with *policy* — what C-k kills,
  what find-file prompts, what M-x lists — is Scheme (priv/editor.scm).

  Conventions: predicates `?`, mutators `!`.
  """

  alias Compos.Core
  alias Compos.Scheme.Prim
  alias Compos.Core.{Buffer, Editor, Git}
  alias Compos.Core.SchemeOpts, as: Opts

  @commands :compos_commands

  alias Compos.Core.Roots

  def commands_table, do: @commands

  def primitives, do: Prim.funs(entries())

  @doc "Every primitive under its {name, doc} key, raw names included."
  def entries do
    buffer_primitives()
    |> Map.merge(editor_primitives())
    |> Map.merge(git_primitives())
    |> Map.merge(watch_primitives())
    |> Map.merge(telemetry_primitives())
    |> Map.merge(event_log_primitives())
    |> Map.merge(workflow_primitives())
    |> Map.merge(Compos.Core.EventListeners.primitives())
    |> Map.merge(sysmon_primitives())
    |> Map.merge(frozen_primitives())
    |> Map.merge(profiler_primitives())
    |> Map.merge(discovery_primitives())
    |> Map.merge(http_primitives())
    |> Map.merge(Compos.Core.Cron.primitives())
    |> Map.merge(Compos.Core.Pairing.primitives())
    |> Compos.Core.SchemeRawNames.add()
  end

  # A buffer that cannot start is a Scheme error that names it, never a
  # fresh empty buffer under its name.
  defp started!({:error, {:unrestorable, name, reason}}),
    do: raise(Buffer.Unrestorable, name: name, reason: reason)

  defp started!(_), do: :ok

  # one whole-buffer rewrite: five packages wrote create, unlock, clear,
  # append, relock around every render
  defp set_text(name, text) do
    unless Buffer.exists?(name), do: Compos.Core.create_buffer(name)
    :ok = Buffer.replace_range(name, 0, Buffer.byte_size(name), text, source: :editor)
  end

  defp write_private(path, bytes) do
    File.mkdir_p!(Path.dirname(path))
    tmp = path <> "." <> Base.url_encode64(:crypto.strong_rand_bytes(12), padding: false)

    try do
      File.open!(tmp, [:write, :binary, :exclusive], fn file ->
        File.chmod!(tmp, 0o600)
        :ok = IO.binwrite(file, bytes)
        :ok = :file.sync(file)
      end)

      File.rename!(tmp, path)
      true
    after
      File.rm(tmp)
    end
  end

  # Every HTTP request in the editor is its own curl command line.
  # graphql.scm, sentry.scm, feeds.scm, notmuch.scm and package.scm each
  # wrote their own quoting, their own timeout, and their own way of digging
  # the status code out of the output. This is one door instead, through Req,
  # which is already a dependency. No shell means no quoting to get wrong and
  # no token in a command line, so a header can carry a secret directly.
  # Those five still shell out: they move over one at a time.
  #
  # Scheme asks in a plist and reads a plist back:
  #
  #   (http-request "https://api.example.com/v1/people"
  #                 '(method "POST" headers (authorization "Bearer t")
  #                   json (name "ada")))
  #   => (ok #t status 201 headers (content-type "application/json")
  #       body "{...}" json (id 7))
  #
  # Without a callback this holds the calling lane, like the inline form of
  # shell-command->string, and carries the same short limit for the same
  # reason: the caller is often the Session. With a callback the request
  # runs in a Task and may wait much longer.
  defp http_primitives do
    %{
      {"http-request",
       "(http-request URL [OPTS] [CALLBACK]) — make one HTTP request and return (ok BOOL status N headers PLIST body STRING [json VALUE] [error TEXT]). OPTS is a plist of method, headers, params, body, json, form, timeout, connect-timeout, redirect and max-bytes; http.scm fills in the method, the waits and redirect. Without CALLBACK it holds the lane; with CALLBACK it runs in a Task and CALLBACK gets the answer."} =>
        fn
          [url, opts] -> http_call(url, opts)
          [url, opts, callback] -> async_dispatch(callback, fn -> http_call(url, opts) end)
        end
    }
  end

  @http_methods %{
    "get" => :get,
    "post" => :post,
    "put" => :put,
    "patch" => :patch,
    "delete" => :delete,
    "head" => :head,
    "options" => :options
  }

  defp http_call(url, opts) do
    case http_url(url) do
      {:ok, url} -> http_send(url, http_opts(opts), http_json_body(opts))
      {:error, message} -> http_failure(message)
    end
  end

  defp http_opts(opts) when is_list(opts) do
    case Compos.Core.Plist.to_json(opts) do
      map when is_map(map) -> map
      _ -> %{}
    end
  end

  defp http_opts(_), do: %{}

  # #f in a JSON body means null, not the boolean false, so the body is
  # converted on its own. Everywhere else in OPTS, #f means off.
  defp http_json_body(opts) when is_list(opts) do
    opts
    |> Enum.chunk_every(2)
    |> Enum.find_value(fn
      [{:sym, "json"}, value] -> {:ok, Compos.Core.Plist.to_json(value, :null)}
      _ -> nil
    end)
  end

  defp http_json_body(_), do: nil

  # A relative URL has nowhere to go, and a scheme we do not speak reaches a
  # different part of Req entirely: say so here instead of raising there.
  defp http_url(url) when is_binary(url) do
    case URI.parse(url) do
      %URI{scheme: scheme, host: host}
      when scheme in ["http", "https"] and is_binary(host) and host != "" ->
        {:ok, url}

      _ ->
        {:error, "Use an absolute http:// or https:// URL: " <> url}
    end
  end

  defp http_url(_), do: {:error, "The URL must be a string."}

  defp http_send(url, o, json) do
    req =
      [
        method: Map.fetch!(@http_methods, o["method"]),
        url: url,
        decode_body: false,
        retry: false,
        redirect: o["redirect"] != false,
        receive_timeout: o["timeout"],
        connect_options: [timeout: o["connect-timeout"]]
      ]
      |> http_option(:headers, Opts.pairs(Map.get(o, "headers")))
      |> http_option(:params, Opts.pairs(Map.get(o, "params")))
      |> http_body(o, json)

    case http_perform(req) do
      {:ok, %{status: status, headers: headers, body: body}} ->
        http_reply(status, headers, body, o)

      other ->
        http_failure(http_reason(other))
    end
  rescue
    e -> http_failure(http_reason(e))
  end

  defp http_option(req, _key, []), do: req
  defp http_option(req, key, value), do: Keyword.put(req, key, value)

  # Scheme writes a header set as a plist, (authorization "Bearer t"), and as
  # a list of pairs when a name is not a symbol: (("X-Trace-Id" "7")).
  # Three ways to say what to send, tried in the order a caller means them:
  # json encodes and sets the content type, form url-encodes, body is the
  # bytes verbatim.
  defp http_body(req, o, json) do
    cond do
      match?({:ok, _}, json) ->
        {:ok, value} = json
        Keyword.put(req, :json, value)

      Map.get(o, "form", false) != false ->
        Keyword.put(req, :form, Opts.pairs(Map.get(o, "form")))

      is_binary(Map.get(o, "body")) ->
        Keyword.put(req, :body, Map.get(o, "body"))

      true ->
        req
    end
  end

  # The seam lets a test answer a request with no network.
  defp http_perform(req) do
    case Application.get_env(:compos_core, :http_request) do
      nil -> Req.request(req)
      adapter -> adapter.(req)
    end
  end

  # One shape for every answer, reached or not. graphql.scm had to tell a
  # transport failure from an HTTP status by whether the last line of curl's
  # output parsed as a number; a caller here reads ok, then status.
  defp http_reply(status, headers, body, o) do
    body = if is_binary(body), do: body, else: IO.iodata_to_binary(body)
    {body, truncated?} = http_truncate(body, Map.get(o, "max-bytes"))

    reply = %{
      "ok" => status in 200..299,
      "status" => status,
      "headers" => http_reply_headers(headers),
      "body" => body
    }

    reply = if truncated?, do: Map.put(reply, "truncated", true), else: reply

    # The body stays the bytes that arrived. A JSON answer is parsed as well,
    # under its own key, so no caller parses it a second time.
    reply =
      case Jason.decode(body) do
        {:ok, value} when is_map(value) or is_list(value) -> Map.put(reply, "json", value)
        _ -> reply
      end

    Compos.Core.LLM.json_to_scheme(reply)
  end

  defp http_reply_headers(headers) when is_map(headers) or is_list(headers) do
    Map.new(headers, fn {name, value} -> {to_string(name), http_header_value(value)} end)
  rescue
    _ -> %{}
  end

  defp http_reply_headers(_), do: %{}

  defp http_header_value(value) when is_list(value), do: Enum.join(value, ", ")
  defp http_header_value(value), do: to_string(value)

  # max-bytes counts bytes, not characters: the point is a ceiling on what a
  # buffer has to hold when a URL answers with a gigabyte.
  defp http_truncate(body, max) when is_integer(max) and max > 0 and byte_size(body) > max,
    do: {binary_part(body, 0, max), true}

  defp http_truncate(body, _max), do: {body, false}

  defp http_failure(message) do
    Compos.Core.LLM.json_to_scheme(%{
      "ok" => false,
      "status" => false,
      "headers" => %{},
      "body" => "",
      "error" => message
    })
  end

  defp http_reason(%{__exception__: true} = e), do: Exception.message(e)
  defp http_reason({:error, reason}), do: http_reason(reason)
  defp http_reason(reason) when is_atom(reason), do: "the request failed: " <> to_string(reason)
  defp http_reason(reason), do: "the request failed: " <> inspect(reason)

  @doc "One-line doc for every primitive: signature, then an em dash, then one sentence."
  def docs, do: Prim.docs(entries())

  # The durable event log (Compos.Core.Events.Log). events.scm wraps these
  # in event-publish!, event-subscribe! and the views; nothing else should
  # need them.
  defp event_log_primitives do
    alias Compos.Core.Events.Log

    %{
      {"event-log-append!",
       "(event-log-append! TOPIC KIND DATA) — write one event to the durable log and return its seq. Use event-publish!."} =>
        fn [topic, kind, data] -> Log.append(topic, kind, data) end,
      {"event-log-read",
       "(event-log-read AFTER PATTERN LIMIT) — at most LIMIT events after seq AFTER whose topic PATTERN matches (#f: every topic), oldest first."} =>
        fn [after_seq, pattern, limit] ->
          Log.read(trunc(after_seq || 0), pattern, trunc(limit)) |> Enum.map(&event_plist/1)
        end,
      {"event-log-newest",
       "(event-log-newest PATTERN LIMIT) — at most LIMIT events whose topic PATTERN matches (#f: every topic), newest first."} =>
        fn [pattern, limit] -> Log.newest(pattern, trunc(limit)) |> Enum.map(&event_plist/1) end,
      {"event-log-daily",
       "(event-log-daily FAMILY) — daily counts of pruned events of topic FAMILY (\"chat\", \"llm\"; #f: every family), newest day first, as (DAY FAMILY KIND N)."} =>
        fn [family] ->
          for {day, fam, kind, n} <- Log.daily(family || nil), do: [day, fam, kind, n]
        end,
      {"event-log-seq", "(event-log-seq) — the seq of the newest event in the durable log, or 0."} =>
        fn [] -> Log.seq() end,
      {"event-log-position",
       "(event-log-position NAME) — the saved seq of the subscriber NAME, or #f."} =>
        fn [name] -> Log.position(name) || false end,
      {"event-log-position-set!",
       "(event-log-position-set! NAME SEQ) — save the seq of the last event the subscriber NAME took."} =>
        fn [name, seq] ->
          :ok = Log.set_position(name, trunc(seq))
          :void
        end,
      {"event-log-forget!", "(event-log-forget! NAME) — drop the saved position of NAME."} =>
        fn [name] ->
          :ok = Log.forget(name)
          :void
        end,
      {"event-log-import!",
       "(event-log-import! EVENTS POSITIONS) — load EVENTS, plists with seq topic kind data at, and POSITIONS, an alist of name and seq, into an empty log; return how many events went in."} =>
        fn [events, positions] ->
          events =
            for e <- events do
              m = Opts.map(e, & &1)
              %{seq: m["seq"], topic: m["topic"], kind: m["kind"], data: m["data"], at: m["at"] || 0}
            end

          positions = for [name | seq] <- positions, do: {name, Opts.seq(seq)}
          Log.import(events, positions)
        end
    }
  end

  # Workflows (Compos.Core.Workflow): supervised consumers of the log whose
  # handlers are Scheme. workflows.scm wraps these in define-workflow!,
  # emit! and once!. Inside a workflow's batch, emit! and once! collect in
  # the lane process instead of writing, and the batch commits them with
  # its new position in one transaction.
  # the workflow spec keys Scheme may pass, named here so the atoms exist
  # whatever else is loaded (String.to_existing_atom failed after a restart)
  @workflow_fields %{
    "listen" => :listen,
    "quiet-ms" => :quiet_ms,
    "max-wait-ms" => :max_wait_ms,
    "batch" => :batch,
    "max-attempts" => :max_attempts,
    "backoff-ms" => :backoff_ms,
    "max-backoff-ms" => :max_backoff_ms,
    "timeout-ms" => :timeout_ms,
    "from" => :from
  }

  defp workflow_primitives do
    alias Compos.Core.{Workflow, Workflows}
    alias Compos.Core.Events.Log

    %{
      {"workflow-define!",
       "(workflow-define! NAME SPEC) — start or reconfigure the workflow NAME. SPEC is a plist: listen (patterns), quiet-ms, max-wait-ms, batch, max-attempts, backoff-ms, max-backoff-ms, timeout-ms, from."} =>
        fn [name, spec] ->
          # workflows.scm picks the fields and makes them whole numbers
          opts =
            for {key, value} <- Opts.map(spec, & &1),
                field = @workflow_fields[key],
                into: %{},
                do: {field, value}

          case Workflows.define(Map.merge(opts, %{name: name, listen: opts[:listen] || []})) do
            :ok -> true
            {:error, reason} -> raise "workflow-define!: " <> to_string(reason)
          end
        end,
      {"workflow-stop!", "(workflow-stop! NAME) — stop the workflow NAME; its position stays."} =>
        fn [name] ->
          Workflows.stop(name)
          :void
        end,
      {"workflow-pause!", "(workflow-pause! NAME) — pause NAME after the batch it runs, if any."} =>
        fn [name] -> Workflow.pause(name) == :ok end,
      {"workflow-resume!", "(workflow-resume! NAME) — let NAME run again."} =>
        fn [name] -> Workflow.resume(name) == :ok end,
      {"workflow-step!", "(workflow-step! NAME) — run one batch of NAME, then pause it."} =>
        fn [name] -> Workflow.step(name) == :ok end,
      {"workflow-rewind!", "(workflow-rewind! NAME SEQ) — move NAME back to SEQ; it takes every event after SEQ again."} =>
        fn [name, seq] -> Workflow.rewind(name, trunc(seq)) == :ok end,
      {"workflow-status",
       "(workflow-status NAME) — a plist: status, position, head, behind, runs, handled, failed, parked, attempts, last-error, running-ms; #f when NAME does not run."} =>
        fn [name] ->
          case Workflow.status(name) do
            %{} = s -> Compos.Core.Events.scheme(s)
            _ -> false
          end
        end,
      {"workflow-names", "(workflow-names) — the names of the running workflows."} =>
        fn [] -> Workflows.names() end,
      {"workflow-in-batch?", "(workflow-in-batch?) — #t inside a workflow's batch, where emit! and once! wait for the commit."} =>
        fn [] -> Process.get(:compos_workflow_txn) != nil end,
      {"workflow-emit!",
       "(workflow-emit! TOPIC KIND DATA) — write an event: now, answering its seq, or inside a batch at its commit, answering #f."} =>
        fn [topic, kind, data] ->
          case Process.get(:compos_workflow_txn) do
            nil ->
              Log.append(topic, kind, data)

            txn ->
              Process.put(:compos_workflow_txn, %{txn | emits: [{topic, kind, data} | txn.emits]})
              false
          end
        end,
      {"workflow-once",
       "(workflow-once KEY) — (VALUE) when once! has recorded KEY, in the log or in this batch, else #f."} =>
        fn [key] ->
          pending =
            case Process.get(:compos_workflow_txn) do
              nil -> nil
              txn -> List.keyfind(txn.onces, key, 0)
            end

          case pending do
            {_, value} ->
              [value]

            nil ->
              case Log.once(key) do
                {:ok, value} -> [value]
                :none -> false
              end
          end
        end,
      {"workflow-once-record!",
       "(workflow-once-record! KEY VALUE) — record VALUE under KEY: now, or inside a batch at its commit."} =>
        fn [key, value] ->
          case Process.get(:compos_workflow_txn) do
            nil ->
              Log.put_once(key, value)

            txn ->
              Process.put(:compos_workflow_txn, %{txn | onces: [{key, value} | txn.onces]})
              value
          end
        end
    }
  end

  defp event_plist(e), do: Opts.plist(e, [:seq, :topic, :kind, :data, :at])

  defp telemetry_primitives do
    %{
      {"telemetry-snapshot",
       "(telemetry-snapshot [LIMIT]) — return recent telemetry events of every layer, newest first."} =>
        fn
          [] -> telemetry_events(200)
          [limit] -> telemetry_events(trunc(limit))
        end,
      {"telemetry-slow-keys",
       "(telemetry-slow-keys [LIMIT]) — return retained slow key events (>= 250ms), newest first."} =>
        fn
          [] -> telemetry_slow_keys(200)
          [limit] -> telemetry_slow_keys(trunc(limit))
        end,
      {"client-memory-samples",
       "(client-memory-samples) — the memory samples of every browser frame, oldest first: plists of owner, time-ms, heap-mb, total-mb, limit-mb, nodes, iframes, canvases."} =>
        fn [] ->
          for {owner, samples} <- Compos.Core.Telemetry.memory(), s <- samples do
            [
              {:sym, "owner"}, owner,
              {:sym, "time-ms"}, s.time_ms,
              {:sym, "heap-mb"}, s.heap_mb || false,
              {:sym, "total-mb"}, s.total_mb || false,
              {:sym, "limit-mb"}, s.limit_mb || false,
              {:sym, "nodes"}, s.nodes || false,
              {:sym, "iframes"}, s.iframes || false,
              {:sym, "canvases"}, s.canvases || false
            ]
          end
        end,
      {"telemetry-clear!", "(telemetry-clear!) — discard retained telemetry events."} => fn [] ->
        :ok = Compos.Core.Telemetry.clear()
        :void
      end,
      {"llm-catalog-info",
       "(llm-catalog-info) — the loaded model catalog: snapshot-id, captured-at, models, providers, stale-days, path."} =>
        fn [] -> catalog_plist(Compos.Core.ModelCatalog.snapshot_info()) end,
      {"llm-price",
       "(llm-price MODEL) — the catalog price of MODEL in dollars per million tokens: (input I output O cache-read R cache-write W), or #f when the catalog has none."} =>
        fn [model] ->
          case Compos.Core.ModelCatalog.price(to_string(model)) do
            nil ->
              false

            p ->
              [{:sym, "input"}, p.input || 0, {:sym, "output"}, p.output || 0,
               {:sym, "cache-read"}, p.cache_read, {:sym, "cache-write"}, p.cache_write]
          end
        end,
      {"llm-catalog-entries",
       "(llm-catalog-entries) — every model the loaded catalog carries, as (SPEC RAW-JSON); RAW-JSON holds its capabilities and extra."} =>
        fn [] ->
          # only the models the editor's catalog lookup reaches: those are the
          # only keys a reasoning lookup can ever read
          for m <- LLMDB.models(),
              spec = Atom.to_string(m.provider) <> ":" <> m.id,
              {:ok, found} <- [Compos.Core.ModelCatalog.lookup(spec)] do
            key = Atom.to_string(found.provider) <> ":" <> found.id
            raw = Jason.encode!(%{"capabilities" => found.capabilities || %{}, "extra" => found.extra || %{}})
            [key, raw]
          end
        end,
      {"model-rules-install!",
       "(model-rules-install! ANSWERS CAPTURED-AT CAPTURED-SECS) — install the catalog rule answers in the shared snapshot; ANSWERS is ((SPEC ANSWER) ...)."} =>
        fn [answers, captured_at, captured_secs] ->
          Compos.Core.SchemeTables.ensure_table(:compos_model_rules)
          Compos.Core.SchemeTables.reset(:compos_model_rules)

          Enum.each(answers, fn
            [spec, answer] ->
              :ets.insert(:compos_model_rules, {to_string(spec), Compos.Core.Plist.to_json(answer)})

            _ ->
              :ok
          end)

          captured = if captured_at in [false, nil], do: nil, else: to_string(captured_at)
          secs = if captured_secs in [false, nil], do: nil, else: captured_secs
          :ets.insert(:compos_model_rules, {:captured, captured, secs})
          :void
        end,
      {"llm-catalog-install!",
       "(llm-catalog-install! CALLBACK) — fetch the newest published model catalog, keep it, and load it. The callback gets one list: ok and then either the catalog info or an error message. It runs off the lane, being a network fetch of several megabytes."} =>
        fn [callback] ->
          async_dispatch(callback, fn ->
            result =
              case Compos.Core.ModelCatalog.refresh() do
                {:ok, info} -> [true, catalog_plist(info)]
                {:error, msg} -> [false, to_string(msg)]
              end

            # the snapshot answers from the catalog that just loaded
            Compos.Core.Session.call_named("model-rules-build!", [], nil, 120_000, {:system, :model_rules})
            result
          end)
        end,
      {"telemetry-reattach!",
       "(telemetry-reattach!) — attach the collector's handler again. A reload that adds an event needs this: the running collector attached the list it started with."} =>
        fn [] ->
          :ok = Compos.Core.Telemetry.reattach()
          :void
        end
    }
  end

  defp sysmon_primitives do
    alias Compos.Core.SysMon

    %{
      {"vm-sample",
       "(vm-sample) — one plist of VM and host counters: scheduler utilization, memory, rates since the previous sample, os_mon load, memory and disks."} =>
        fn [] -> SysMon.sample() end,
      # one value per running job: a lane job, a task and an eval each run
      # in their own process, so two lanes never see the other's value
      {"job-local",
       "(job-local KEY) — the value job-local-set! gave KEY in this job, or #f; another lane never sees it."} =>
        fn [key] -> Process.get({:compos_job_local, key}, false) end,
      {"job-local-set!",
       "(job-local-set! KEY VALUE) — keep VALUE under KEY for this job only; #f removes it. Return VALUE."} =>
        fn
          [key, false] ->
            Process.delete({:compos_job_local, key})
            false

          [key, value] ->
            Process.put({:compos_job_local, key}, value)
            value
        end,
      {"vm-fds",
       "(vm-fds) — (COUNT LIMIT): the descriptors the daemon holds, and the most it can hold."} =>
        fn [] ->
          {count, limit} = SysMon.fds()
          [count, limit]
        end,
      {"vm-ports",
       "(vm-ports [LIMIT]) — the open ports grouped by name, most first: a list of (NAME COUNT). A port is an external program, a socket, or a driver; each holds descriptors."} =>
        fn
          [] -> Enum.map(SysMon.ports(20), fn {name, n} -> [name, n] end)
          [limit] -> Enum.map(SysMon.ports(trunc(limit)), fn {name, n} -> [name, n] end)
        end,
      {"vm-processes",
       "(vm-processes LIMIT SORT FILTER) — plist (rows count matched): at most LIMIT process rows whose name or pid contains FILTER, sorted by \"reds\", \"memory\", \"queue\" or \"name\"."} =>
        fn
          [limit, sort, filter] ->
            SysMon.processes(trunc(limit), sysmon_text(sort), sysmon_text(filter))

          [limit, sort] ->
            SysMon.processes(trunc(limit), sysmon_text(sort), "")

          [limit] ->
            SysMon.processes(trunc(limit), "reds", "")
        end,
      {"vm-ets",
       "(vm-ets [LIMIT]) — the ETS tables that hold the most memory, largest first: a list of (NAME OWNER ROWS BYTES)."} =>
        fn
          [] -> Enum.map(SysMon.ets(), &Tuple.to_list/1)
          [limit] -> Enum.map(SysMon.ets(trunc(limit)), &Tuple.to_list/1)
        end,
      {"vm-ets-binaries",
       "(vm-ets-binaries [LIMIT]) — the off-heap binaries each ETS table points at, which vm-ets does not count: a list of (NAME ROWS BINARIES BYTES), largest first. Walks every row: a diagnostic."} =>
        fn
          [] -> Enum.map(SysMon.ets_binaries(), &Tuple.to_list/1)
          [limit] -> Enum.map(SysMon.ets_binaries(trunc(limit)), &Tuple.to_list/1)
        end,
      {"vm-allocators",
       "(vm-allocators) — BEAM alloc_util carrier usage and fragmentation, plus persistent_term and mseg cached segments, as a plist."} =>
        fn [] -> SysMon.allocators() end,
      {"vm-memory-breakdown",
       "(vm-memory-breakdown [LIMIT]) — top persistent_term entries, process-referenced refc binaries, and loaded BEAM modules by prefix."} =>
        fn
          [] -> SysMon.memory_breakdown(20)
          [limit] -> SysMon.memory_breakdown(trunc(limit))
        end,
      {"vm-scheme-env",
       "(vm-scheme-env [LIMIT]) — what the Scheme environment table holds: (FRAMES VARS GLOBAL-VARS ROWS); ROWS are the binding names that hold the most memory over every frame, as (NAME COUNT GLOBAL-COUNT BYTES). Copies every row: a diagnostic, not a sampler."} =>
        fn args ->
          limit = with [l] <- args, do: trunc(l), else: (_ -> 25)
          {frames, vars, globals, rows} = SysMon.scheme_env(limit)
          [frames, vars, globals, Enum.map(rows, &Tuple.to_list/1)]
        end,
      {"vm-collect!",
       "(vm-collect! [MIN-BYTES]) — collect the heap of each idle process above MIN-BYTES (default 1 MiB); (PROCESSES BYTES-FREED)."} =>
        fn
          [] -> SysMon.collect(1_048_576) |> Tuple.to_list()
          [min] -> SysMon.collect(trunc(min)) |> Tuple.to_list()
        end,
      {"vm-roots",
       "(vm-roots) — the Scheme values that Elixir holds as GC roots, grouped by kind, largest first: a list of (KIND COUNT BYTES LARGEST-KEY)."} =>
        fn [] ->
          Enum.map(Compos.Core.Roots.summary(), fn {kind, count, bytes, key} ->
            [kind, count, bytes, inspect(key, limit: 8, printable_limit: 80)]
          end)
        end,
      {"vm-process-info",
       "(vm-process-info PID) — a plist of one process's state, or #f when the pid is gone."} =>
        fn [pid] -> SysMon.process_info(sysmon_text(pid)) end,
      {"vm-process-state",
       "(vm-process-state PID [DEPTH] [MIN-BYTES]) — what a gen_server's state holds, split by key to DEPTH levels (default 3): (PATH BYTES) rows of at least MIN-BYTES (default 16 KiB), largest first; the first row is the whole state. Suspends the process for the copy: a diagnostic."} =>
        fn args ->
          {pid, rest} = List.pop_at(args, 0)

          opts =
            case rest do
              [] -> []
              [d] -> [trunc(d)]
              [d, m | _] -> [trunc(d), trunc(m)]
            end

          apply(SysMon, :state_sizes, [sysmon_text(pid) | opts])
          |> Enum.map(fn {path, bytes} -> [path, bytes] end)
        end,
      {"vm-process-kill!",
       "(vm-process-kill! PID) — exit the process with reason kill; #t when it was alive."} =>
        fn [pid] -> SysMon.kill(sysmon_text(pid)) end
    }
  end

  # Read-mostly Scheme data (the apropos index, rows and sources) lives in
  # :persistent_term, not in the environment table. A global in the table is
  # copied out on every read; a persistent term is read in place. A put copies
  # the value once and replacing it costs a global scan, so it suits data that
  # changes when the catalog changes, never per keystroke.
  @frozen :compos_scheme_frozen

  defp frozen_primitives do
    %{
      {"frozen",
       "(frozen KEY [DEFAULT]) — the value frozen-put! last kept under KEY, read in place without a copy; DEFAULT (#f) when there is none."} =>
        fn
          [key] -> :persistent_term.get({@frozen, key}, false)
          [key, default] -> :persistent_term.get({@frozen, key}, default)
        end,
      {"frozen-put!",
       "(frozen-put! KEY VALUE) — keep VALUE under KEY outside the environment table for zero-copy reads; #f erases it. Return VALUE. For read-mostly data only: each replacement scans every process."} =>
        fn
          [key, false] ->
            :persistent_term.erase({@frozen, key})
            false

          [key, value] ->
            :persistent_term.put({@frozen, key}, value)
            value
        end,
      {"frozen-keys",
       "(frozen-keys) — every KEY frozen-put! holds, with its size in words: a list of (KEY WORDS)."} =>
        fn [] ->
          for {{@frozen, key}, value} <- :persistent_term.get(),
              do: [key, :erts_debug.flat_size(value)]
        end
    }
  end

  defp sysmon_text(v) when is_binary(v), do: v
  defp sysmon_text({:sym, v}), do: v
  defp sysmon_text(false), do: ""
  defp sysmon_text(v), do: to_string(v)

  defp profiler_primitives do
    alias Compos.Core.Profiler

    %{
      {"profile-start!",
       "(profile-start! [PREFIXES]) — arm the call_time tracer over every loaded module whose name starts with one of PREFIXES (default \"Elixir.Compos.\"), and take the before snapshot of the processes and the VM."} =>
        fn
          [] -> Profiler.start()
          [prefixes] -> Profiler.start(profiler_prefixes(prefixes))
        end,
      {"profile-stop",
       "(profile-stop) — disarm and answer one profile as a plist: wall-us, at-ms, the hot functions, the busy processes, and the VM deltas; #f when nothing was armed."} =>
        fn [] -> Profiler.stop() end,
      {"profile-cancel!",
       "(profile-cancel!) — disarm the tracer and forget the snapshot; #t when a profile was armed."} =>
        fn [] -> Profiler.cancel() end
    }
  end

  defp profiler_prefixes(list) when is_list(list), do: Enum.map(list, &sysmon_text/1)
  defp profiler_prefixes(v), do: [sysmon_text(v)]

  defp telemetry_events(limit) do
    limit = max(0, min(limit, 1_000))
    Enum.map(Compos.Core.Telemetry.events(limit), &telemetry_row_plist/1)
  end

  defp telemetry_slow_keys(limit) do
    limit = max(0, min(limit, 500))
    Enum.map(Compos.Core.Telemetry.slow_keys(limit), &telemetry_row_plist/1)
  end

  defp telemetry_row_plist(event) do
    [
      {:sym, "kind"},
      event.kind,
      {:sym, "time-ms"},
      event.time_ms,
      {:sym, "duration-ms"},
      event.duration_ms,
      {:sym, "queue-ms"},
      event.queue_ms,
      {:sym, "backlog"},
      event.backlog,
      {:sym, "owner"},
      event.owner,
      {:sym, "label"},
      event.label,
      {:sym, "status"},
      event.status,
      {:sym, "layer"},
      Map.get(event, :layer, "scheme"),
      {:sym, "tid"},
      Map.get(event, :tid) || false,
      {:sym, "detail"},
      Map.get(event, :detail, "")
    ]
  end

  defp buffer_primitives do
    %{
      {"buffer-create",
       "(buffer-create NAME) — create an empty buffer NAME and return NAME. A NAME that is a file on disk loads that file instead."} =>
        fn [name] ->
          Core.create_buffer(name)
          name
        end,
      {"buffer-list", "(buffer-list) — return the names of all buffers."} => fn [] ->
        Core.list_buffers()
      end,
      {"buffer-list-mru",
       "(buffer-list-mru) — return buffer names in most-recently-used order, without internal buffers."} =>
        fn [] -> Compos.Core.Recent.buffers() end,
      {"buffer-bury!", "(buffer-bury! BUF) — move BUF to the end of the buffer list."} => fn [buf] ->
        Compos.Core.Recent.bury(Compos.Core.Prims.s(buf))
        :void
      end,
      # the whole history: ("buffer" NAME) and ("group" NAME) rows in
      # recency order — a group switch is an entry like a buffer visit
      {"mru-list",
       "(mru-list) — return (\"buffer\" NAME) and (\"group\" NAME) rows: the whole history in recency order."} =>
        fn [] -> Compos.Core.Recent.all() end,
      {"mru-groups",
       "(mru-groups) — return the groups in recency order, newest first: every group mark of the history, also the ones buffer visits pushed out."} =>
        fn [] -> Compos.Core.Recent.groups() end,
      {"mru-note-group!", "(mru-note-group! NAME) — record a group switch as a history entry."} =>
        fn [g] ->
          Compos.Core.Recent.bump({:group, g})
          :void
        end,
      {"mru-note-buffer!", "(mru-note-buffer! BUF) — record BUF as recently used without selecting a window."} =>
        fn [buf] ->
          name = Compos.Core.Prims.s(buf)
          Compos.Core.BufferStore.touch(name)
          Compos.Core.BufferView.note_used(name, System.system_time(:millisecond))
          if Buffer.exists?(name), do: Buffer.touch(name)
          Compos.Core.Recent.bump(name)
          :void
        end,
      {"buffer-exists?", "(buffer-exists? NAME) — return #t if the buffer NAME exists."} => fn [
                                                                                                 name
                                                                                               ] ->
        Buffer.exists?(name)
      end,
      {"buffer-ref",
       "(buffer-ref BUF) — return an immutable buffer handle for local reads and writes across renames, or #f if unknown."} =>
        fn [name] -> Buffer.ref(name) || false end,
      {"buffer-ref-name",
       "(buffer-ref-name BUF) — the current name of BUF, a buffer ref or a name; #f for a ref no buffer has."} =>
        fn
          [%Buffer.Ref{} = ref] -> Buffer.name(ref) || false
          [name] when is_binary(name) -> name
          [_] -> false
        end,
      # a holder of ids (the panes model) reads names through this: the
      # read model maps an id to its name now, live or dormant, across renames
      {"buffer-id",
       "(buffer-id BUF) — return the immutable persisted id of BUF, live or dormant, or #f if unknown."} =>
        fn [name] -> Buffer.id(name) || false end,
      {"buffer-ids->names",
       "(buffer-ids->names IDS) — the name of each buffer id in IDS, in order; #f for an id no buffer has. A rename keeps the id."} =>
        fn [ids] when is_list(ids) ->
          Enum.map(ids, fn id -> Compos.Core.BufferView.name_of_id(id) || false end)
        end,
      # the buffer list names dormant buffers too: they hold a checkpoint
      # and no process. A verb asks this, not exists?, or it refuses to act
      # on the rows it shows.
      {"buffer-known?",
       "(buffer-known? NAME) — return #t if the buffer NAME is live OR dormant in the store; a dormant buffer wakes when you visit or edit it."} =>
        fn [name] ->
          Buffer.exists?(name) or Compos.Core.BufferStore.known?(name)
        end,
      {"buffer-text", "(buffer-text BUF) — return the buffer's whole text as a string."} => fn [
                                                                                                 name
                                                                                               ] ->
        Buffer.text(name)
      end,
      {"buffer-size", "(buffer-size BUF) — return the buffer's size in bytes."} => fn [name] ->
        Buffer.byte_size(name)
      end,
      {"buffer-modified?",
       "(buffer-modified? BUF) — return #t if the buffer changed after its last save."} => fn [
                                                                                                name
                                                                                              ] ->
        Buffer.modified?(name)
      end,
      {"buffer-saved-version",
       "(buffer-saved-version BUF) — the version at BUF's last save; the edits in buffer-edit-log after it are unsaved."} =>
        fn [name] -> Buffer.saved_version(name) end,
      {"buffer-persistent?",
       "(buffer-persistent? BUF) — return #t if the buffer writes a checkpoint and comes back at the next boot."} =>
        fn [name] -> Buffer.persistent?(name) end,
      {"buffer-path", "(buffer-path BUF) — return the buffer's file path, or #f if it has none."} =>
        fn [name] -> Buffer.path(name) || false end,
      # named buffer ops are programmatic (:editor source) — they bypass
      # read-only, like Emacs' inhibit-read-only
      {"buffer-append!",
       "(buffer-append! BUF TEXT) — append TEXT to the buffer's end; ignores read-only."} => fn [
                                                                                                  name,
                                                                                                  text
                                                                                                ] ->
        :ok = Buffer.append(name, text, source: :editor)
        :void
      end,
      {"buffer-insert!",
       "(buffer-insert! BUF POS TEXT) — insert TEXT at byte POS; ignores read-only."} => fn [
                                                                                              name,
                                                                                              pos,
                                                                                              text
                                                                                            ] ->
        :ok = Buffer.insert_at(name, pos, text, source: :editor)
        :void
      end,
      {"buffer-insert-at-local!",
       "(buffer-insert-at-local! BUF LOCAL TEXT) — insert TEXT at the byte position the buffer-local LOCAL names and advance the local, atomically; return the advanced position."} =>
        fn [name, local, text] ->
          Buffer.insert_at_local(name, Opts.plain(local), to_string(text), source: :editor)
        end,
      {"buffer-marker-local!",
       "(buffer-marker-local! BUF LOCAL &optional TYPE) — declare LOCAL a marker: the buffer keeps the position current through every edit, as it keeps point. TYPE 'advance (default) moves it with text inserted exactly on it; 'stay does not."} =>
        fn
          [name, local] ->
            :ok = Buffer.declare_marker_local(name, Opts.plain(local))
            :void

          [name, local, type] ->
            :ok =
              Buffer.declare_marker_local(
                name,
                Opts.plain(local),
                if(Opts.plain(type) == "stay", do: :stay, else: :advance)
              )

            :void
        end,
      {"buffer-delete-range!",
       "(buffer-delete-range! BUF POS LEN) — delete LEN bytes at byte POS; ignores read-only."} =>
        fn [name, pos, len] ->
          :ok = Buffer.delete_range(name, pos, len, source: :editor)
          :void
        end,
      {"buffer-replace-range!",
       "(buffer-replace-range! BUF POS LEN TEXT [VERSION]) — replace LEN bytes at byte POS with TEXT as one undo step; ignores read-only. With VERSION, refuse without editing when the buffer moved past VERSION and return #f (else #t)."} =>
        fn
          [name, pos, len, text] ->
            :ok = Buffer.replace_range(name, pos, len, text, source: :editor)
            :void

          [name, pos, len, text, version] when is_integer(version) ->
            case Buffer.replace_range(name, pos, len, text,
                   source: :editor,
                   expected_version: version
                 ) do
              :ok -> true
              {:error, :conflict} -> false
            end
        end,
      {"buffer-set-text!",
       "(buffer-set-text! BUF TEXT [READ-ONLY?]) — make BUF (created when missing) hold TEXT alone, past read-only; with READ-ONLY? given, set the flag after."} =>
        fn
          [name, text] ->
            set_text(name, text)
            :void

          [name, text, read_only] ->
            set_text(name, text)
            Buffer.set_read_only(name, read_only == true)
            :void
        end,
      {"buffer-version-token",
       "(buffer-version-token BUF) — what this replica knows, as an opaque token to hand a peer; #f if the buffer records no history."} =>
        fn [name] ->
          case Buffer.version_token(name) do
            token when is_binary(token) -> Base.url_encode64(token, padding: false)
            _ -> false
          end
        end,
      {"buffer-updates-since",
       "(buffer-updates-since BUF TOKEN) — every change a replica at TOKEN has not seen, base64. Pass #f for a replica that knows nothing."} =>
        fn [name, token] ->
          from =
            case token do
              t when is_binary(t) -> Base.url_decode64!(t, padding: false)
              _ -> nil
            end

          case Buffer.updates_since(name, from) do
            bytes when is_binary(bytes) -> Base.url_encode64(bytes, padding: false)
            {:error, reason} -> raise Compos.Scheme.Eval.Error, message: inspect(reason)
          end
        end,
      {"buffer-merge!",
       "(buffer-merge! BUF UPDATES) — take base64 changes another replica made; the rope follows and the point stays put. #t when the text changed."} =>
        fn [name, updates] ->
          bytes = Base.url_decode64!(updates, padding: false)

          case Buffer.merge(name, bytes) do
            {:ok, changed?} -> changed?
            {:error, reason} -> raise Compos.Scheme.Eval.Error, message: inspect(reason)
          end
        end,
      {"peer-eval",
       "(peer-eval SOCKET CODE) — evaluate CODE on the daemon listening at SOCKET, a local path or host:/path over ssh. Returns its printed result, or raises when it cannot be reached."} =>
        fn [socket, code] ->
          case Compos.Core.Peer.eval(socket, code) do
            {:ok, printed} -> printed
            {:error, reason} -> raise Compos.Scheme.Eval.Error, message: inspect(reason)
          end
        end,
      {"buffer-anchor",
       "(buffer-anchor BUF POS) — an opaque anchor on byte POS that keeps naming the same place while the text around it changes; #f if the buffer records no history."} =>
        fn [name, pos] ->
          Buffer.anchor(name, pos) || false
        end,
      {"buffer-anchor-pos",
       "(buffer-anchor-pos BUF ANCHOR) — where an anchor from buffer-anchor points now, or #f if it cannot be resolved. Read a position now, edit at it later, and the edit still lands where you meant."} =>
        fn [name, anchor] ->
          Buffer.anchor_pos(name, anchor) || false
        end,
      {"buffer-authors",
       "(buffer-authors BUF) — return (START END AUTHOR) attribution spans for the current text."} =>
        fn [name] ->
          for {s, e, a} <- Buffer.authors(name), do: [s, e, a]
        end,
      {"buffer-author-lines",
       "(buffer-author-lines BUF) — return (LINE AUTHOR BYTES) attribution rows, 1-based, in line order; a line two actors touched appears once per actor."} =>
        fn [name] ->
          for {line, author, bytes} <- Buffer.author_lines(name), do: [line, author, bytes]
        end,
      {"buffer-edit-log",
       "(buffer-edit-log BUF) — return (VERSION AUTHOR POS INS DEL) edit records, newest first."} =>
        fn [name] ->
          for {v, a, pos, ins, del} <- Buffer.edit_log(name), do: [v, a || false, pos, ins, del]
        end,
      {"buffer-provenance-status",
       "(buffer-provenance-status BUF) — return the durable recording state and accepted head."} =>
        fn [name] ->
          Buffer.provenance(name) |> json_to_scheme_value()
        end,
      {"buffer-history",
       "(buffer-history BUF) — return every change to the buffer, oldest first: who made it, what it did, and when. A delete reports how many bytes it removed, not the text."} =>
        fn [name] ->
          Buffer.change_log(name) |> json_to_scheme_value()
        end,
      {"buffer-provenance-start!",
       "(buffer-provenance-start! BUF [ACTOR REASON POLICY]) — start or resume recording; bridges any gap."} =>
        fn
          [name] ->
            :ok = Buffer.provenance_start(name, source: :editor)
            :void

          [name, actor, reason, policy_source] ->
            :ok =
              Buffer.provenance_start(
                name,
                source: :editor,
                author: Opts.plain(actor),
                reason: Opts.plain(reason),
                policy_source: Opts.plain(policy_source)
              )

            :void
        end,
      {"buffer-provenance-stop!",
       "(buffer-provenance-stop! BUF [ACTOR REASON POLICY]) — stop recording; keeps all history."} =>
        fn
          [name] ->
            :ok = Buffer.provenance_stop(name, source: :editor)
            :void

          [name, actor, reason, policy_source] ->
            :ok =
              Buffer.provenance_stop(
                name,
                source: :editor,
                author: Opts.plain(actor),
                reason: Opts.plain(reason),
                policy_source: Opts.plain(policy_source)
              )

            :void
        end,
      {"buffer-provenance-discard!",
       "(buffer-provenance-discard! BUF [ACTOR REASON POLICY]) — stop recording and delete the history; the checkpoint carries the text. For a buffer that renders a record kept elsewhere."} =>
        fn
          [name] ->
            :ok = Buffer.provenance_discard(name, source: :editor)
            :void

          [name, actor, reason, policy_source] ->
            :ok =
              Buffer.provenance_discard(
                name,
                source: :editor,
                author: Opts.plain(actor),
                reason: Opts.plain(reason),
                policy_source: Opts.plain(policy_source)
              )

            :void
        end,
      {"buffer-store-sweep-graveyard!",
       "(buffer-store-sweep-graveyard! KEEP-DAYS) — delete graveyard checkpoints and logs buried more than KEEP-DAYS ago; the burial log stays. Returns the count."} =>
        fn [days] when is_integer(days) and days >= 0 ->
          Compos.Core.BufferStore.sweep_graveyard(days)
        end,
      {"buffer-store-sweep-redundant-history!",
       "(buffer-store-sweep-redundant-history!) — delete the history log of every dormant buffer whose checkpoint carries its text and whose mode opted out of recording. Returns the count."} =>
        fn [] -> Compos.Core.BufferStore.sweep_redundant_history() end,
      {"buffer-provenance-checkpoint!",
       "(buffer-provenance-checkpoint! BUF) — close the current changeset."} => fn [name] ->
        case Buffer.provenance_checkpoint(name, source: :editor) do
          :ok -> :void
          {:error, reason} -> [{:sym, "error"}, Atom.to_string(reason)]
        end
      end,
      # overlays: (overlay-set! buf 'org (list (list s e "org-todo") ...))
      # replaces the tag's whole range set — the fontification model is
      # "mode recomputes"; positions auto-adjust between recomputes
      {"overlay-set!",
       "(overlay-set! BUF TAG RANGES) — replace TAG's overlays with (START END FACE) byte ranges."} =>
        fn [name, tag, ranges] ->
          :ok =
            Buffer.set_overlays(
              name,
              Opts.plain(tag),
              Enum.map(ranges, fn [s, e, f] -> {s, e, Opts.plain(f)} end)
            )

          :void
        end,
      {"overlay-set-range!",
       "(overlay-set-range! BUF TAG START END RANGES [VERSION]) — replace TAG's overlays that start in START..END with RANGES; #f when BUF is no longer at VERSION."} =>
        fn args ->
          [name, tag, start, stop, ranges | rest] = args
          version = List.first(rest)

          Buffer.set_overlays_range(
            name,
            Opts.plain(tag),
            start,
            stop,
            Enum.map(ranges, fn [s, e, f] -> {s, e, Opts.plain(f)} end),
            if(is_integer(version), do: version)
          ) == :ok
        end,
      {"jit-lock-enable!",
       "(jit-lock-enable! ON) — ask Display for the lines it builds, and run fontification-functions on them."} =>
        fn [on] ->
          Compos.Core.JitLock.enable(on not in [false, nil])
          :void
        end,
      {"jit-lock-refontify!",
       "(jit-lock-refontify! BUF) — forget what BUF fontified, so the next draw runs fontification-functions again."} =>
        fn [name] ->
          if Buffer.exists?(name), do: Buffer.jit_reset(name)
          :void
        end,
      {"overlay-clear!",
       "(overlay-clear! BUF TAG) — remove TAG's overlays; the tag 'all removes every overlay."} =>
        fn [name, tag] ->
          :ok = Buffer.clear_overlays(name, if(Opts.plain(tag) == "all", do: :all, else: Opts.plain(tag)))
          :void
        end,
      {"buffer-overlays",
       "(buffer-overlays BUF [TAG]) — return all overlays, or TAG's alone, as (START END FACE) byte ranges."} =>
        fn
          [name] ->
            Enum.map(Buffer.overlays(name), fn {s, e, f} -> [s, e, f] end)

          [name, tag] ->
            Enum.map(Buffer.overlays(name, Opts.plain(tag)), fn {s, e, f} -> [s, e, f] end)
        end,
      # folding: ranges is a list of (start end) byte ranges to hide.
      # A buffer has several fold owners, so ranges are tagged and each
      # owner replaces only its own tag. The display hides the union.
      # The untagged pair below writes and reads the "default" tag.
      {"buffer-hidden",
       "(buffer-hidden BUF) — return the hidden (folded) byte ranges as (START END) pairs."} =>
        fn [name] ->
          Enum.map(Buffer.hidden(name), fn {s, e} -> [s, e] end)
        end,
      {"fold-set!",
       "(fold-set! BUF TAG RANGES) — replace TAG's hidden (START END) byte ranges; the display hides the union of all tags."} =>
        fn [name, tag, ranges] ->
          :ok = Buffer.set_hidden(name, Opts.plain(tag), Enum.map(ranges, fn [s, e] -> {s, e} end))
          :void
        end,
      {"fold-get",
       "(fold-get BUF [TAG]) — return TAG's hidden ranges; no TAG, or 'all, returns the union."} =>
        fn
          [name] -> Enum.map(Buffer.hidden(name), fn {s, e} -> [s, e] end)
          [name, tag] -> Enum.map(Buffer.hidden(name, fold_tag(tag)), fn {s, e} -> [s, e] end)
        end,
      {"fold-clear!",
       "(fold-clear! BUF [TAG]) — drop TAG's folds; no TAG, or 'all, drops every tag's."} => fn
        [name] ->
          :ok = Buffer.clear_hidden(name)
          :void

        [name, tag] ->
          :ok = Buffer.clear_hidden(name, fold_tag(tag))
          :void
      end,
      {"buffer-narrow!",
       "(buffer-narrow! BUF START END) — narrow visible text to the exclusive byte range without changing buffer access."} =>
        fn [name, start, stop] ->
          :ok = Buffer.narrow(name, start, stop)
          :void
        end,
      {"buffer-narrow-range",
       "(buffer-narrow-range BUF) — return the active (START END) narrowing, or #f."} => fn [name] ->
        case Buffer.narrow_range(name) do
          {start, stop} -> [start, stop]
          nil -> false
        end
      end,
      {"buffer-widen!", "(buffer-widen! BUF) — make the complete buffer visible."} => fn [name] ->
        :ok = Buffer.widen(name)
        :void
      end,
      # text properties: values on the text, moved by every edit, taken by
      # inserted text under the Emacs stickiness rules. The Emacs names,
      # with BUF first as every buffer primitive here takes it.
      {"put-text-property!",
       "(put-text-property! BUF START END PROP VALUE) — give the text START..END the property PROP with VALUE; #f removes it."} =>
        fn [name, start, stop, prop, value] ->
          :ok = Buffer.put_text_property(name, start, stop, Opts.plain(prop), value)
          :void
        end,
      {"remove-text-properties!",
       "(remove-text-properties! BUF START END PROPS) — take the properties PROPS, a list of names, off START..END."} =>
        fn [name, start, stop, props] ->
          :ok = Buffer.remove_text_properties(name, start, stop, Enum.map(props, &Opts.plain/1))
          :void
        end,
      {"get-text-property",
       "(get-text-property BUF POS PROP) — the value of PROP at POS, or #f."} =>
        fn [name, pos, prop] ->
          case Buffer.get_text_property(name, pos, Opts.plain(prop)) do
            nil -> false
            value -> value
          end
        end,
      {"text-properties-at",
       "(text-properties-at BUF POS) — every property at POS, as (PROP VALUE) pairs."} =>
        fn [name, pos] ->
          Enum.map(Buffer.text_properties_at(name, pos), fn {prop, value} -> [{:sym, prop}, value] end)
        end,
      {"next-single-property-change",
       "(next-single-property-change BUF POS PROP [LIMIT]) — the first position after POS where PROP changes; #f when it does not, LIMIT when not before LIMIT."} =>
        fn [name, pos, prop | rest] ->
          Buffer.next_single_property_change(name, pos, Opts.plain(prop), Opts.integer(rest)) || false
        end,
      {"previous-single-property-change",
       "(previous-single-property-change BUF POS PROP [LIMIT]) — the last position before POS where PROP changes; #f when it does not, LIMIT when not after LIMIT."} =>
        fn [name, pos, prop | rest] ->
          Buffer.previous_single_property_change(name, pos, Opts.plain(prop), Opts.integer(rest)) || false
        end,
      {"text-property-any",
       "(text-property-any BUF START END PROP VALUE) — the first position in START..END where PROP is VALUE, or #f."} =>
        fn [name, start, stop, prop, value] ->
          Buffer.text_property_any(name, start, stop, Opts.plain(prop), value) || false
        end,
      {"text-property-spans",
       "(text-property-spans BUF PROP) — every span of PROP as (START END VALUE), in order."} =>
        fn [name, prop] ->
          Enum.map(Buffer.text_property_spans(name, Opts.plain(prop)), fn {s, e, v} -> [s, e, v] end)
        end,
      {"text-property-default-nonsticky!",
       "(text-property-default-nonsticky! PROP ON) — with ON, text typed at the end of a PROP span takes no PROP; the Emacs variable of that name."} =>
        fn [prop, on] ->
          :ok = Compos.Core.TextProps.set_default_nonsticky(Opts.plain(prop), on not in [false, nil])
          :void
        end,
      {"text-property-default-nonsticky",
       "(text-property-default-nonsticky) — the property names that do not grow over text typed at their end."} =>
        fn [] -> Enum.map(Compos.Core.TextProps.default_nonsticky(), &{:sym, &1}) end,
      {"buffer-set-read-only!",
       "(buffer-set-read-only! BUF BOOL) — set the buffer's read-only flag."} => fn [name, bool] ->
        Buffer.set_read_only(name, bool == true)
        :void
      end,
      {"buffer-read-only?", "(buffer-read-only? BUF) — return #t if the buffer is read-only."} =>
        fn [name] -> Buffer.read_only?(name) end,
      {"buffer-kill!", "(buffer-kill! BUF) — kill the buffer and release its windows."} => fn [
                                                                                                name
                                                                                              ] ->
        Core.kill_buffer(name)
        :void
      end,
      # remote files: ssh transport only — /ssh: path syntax, remote buffers,
      # and save interception are Scheme (priv/editor.scm)
      {"ssh-command", "(ssh-command) — return the configured ssh command string."} => fn [] ->
        Compos.Core.Remote.ssh()
      end,
      {"remote-read",
       "(remote-read HOST PATH [CALLBACK]) — read a remote file; return text, 'directory, 'absent, or (error MSG). With CALLBACK, run in a Task and hand it the value."} =>
        fn [host, path | rest] ->
          work = fn ->
            case Compos.Core.Remote.read(host, path) do
              {:ok, text} -> text
              :directory -> {:sym, "directory"}
              :absent -> {:sym, "absent"}
              {:error, msg} -> [{:sym, "error"}, msg]
            end
          end

          case rest do
            [] -> work.()
            [callback] -> async_dispatch(callback, work)
          end
        end,
      {"remote-list-dir",
       "(remote-list-dir HOST DIR [CALLBACK]) — list a remote directory; return entries or (error MSG). With CALLBACK, run in a Task and hand it the value."} =>
        fn [host, dir | rest] ->
          work = fn ->
            case Compos.Core.Remote.list_dir(host, dir) do
              {:ok, entries} -> entries
              {:error, msg} -> [{:sym, "error"}, msg]
            end
          end

          case rest do
            [] -> work.()
            [callback] -> async_dispatch(callback, work)
          end
        end,
      {"remote-sh",
       "(remote-sh HOST CMD [CALLBACK]) — run CMD on HOST over ssh; return #t or (error MSG). With CALLBACK, run in a Task and hand it the value."} =>
        fn [host, cmd | rest] ->
          work = fn ->
            case Compos.Core.Remote.sh(host, cmd) do
              :ok -> true
              {:error, msg} -> [{:sym, "error"}, msg]
            end
          end

          case rest do
            [] -> work.()
            [callback] -> async_dispatch(callback, work)
          end
        end,
      {"remote-write",
       "(remote-write HOST PATH TEXT [CALLBACK]) — write TEXT to a remote file; return #t or (error MSG). With CALLBACK, run in a Task and hand it the value."} =>
        fn [host, path, text | rest] ->
          work = fn ->
            case Compos.Core.Remote.write(host, path, text) do
              :ok -> true
              {:error, msg} -> [{:sym, "error"}, msg]
            end
          end

          case rest do
            [] -> work.()
            [callback] -> async_dispatch(callback, work)
          end
        end,
      {"buffer-mark-saved!", "(buffer-mark-saved! BUF) — clear the buffer's modified flag."} =>
        fn [name] ->
          Buffer.mark_saved(name)
          :void
        end,
      {"find-file",
       "(find-file PATH [PERSISTENT?] [READ?]) — open the file PATH in a buffer and return the buffer name. PERSISTENT? #f opens it for this session only: no checkpoint, and no restore at the next boot. READ? #f binds the buffer to the file without reading it, for a file whose viewer reads it from disk."} =>
        fn
          [path] ->
            find_file(path, [])

          # A second argument of #f opens the file for this session only.
          # Scheme decides that: see large-file-warning-threshold.
          [path, persistent?] ->
            find_file(path, persistent: persistent? != false)

          # A third of #f never reads the file: the buffer is bound to the
          # path and its viewer reads the bytes from disk. Scheme decides
          # that too: see browser-file-mode.
          [path, persistent?, read?] ->
            find_file(path, persistent: persistent? != false, read: read? != false)
        end,
      # directory listing: names only, directories marked with trailing "/"
      {"list-dir",
       "(list-dir DIR) — return sorted entry names; directories carry a trailing slash."} => fn [
                                                                                                  dir
                                                                                                ] ->
        expanded = Path.expand(if dir == "", do: ".", else: dir)

        case File.ls(expanded) do
          {:ok, entries} ->
            entries
            |> Enum.sort()
            |> Enum.map(fn e ->
              if File.dir?(Path.join(expanded, e)), do: e <> "/", else: e
            end)

          {:error, _} ->
            []
        end
      end,
      # One read supplies Dired's row data. File.lstat/2 preserves links,
      # and exact bytes stay separate from the formatted display value.
      {"directory-entries",
       "(directory-entries DIR) — return sorted entry plists with name, type, exact bytes, mtime, size, date, and perms; return (error MSG) when DIR cannot be read."} =>
        fn [dir] ->
          expanded = Path.expand(if dir == "", do: ".", else: dir)

          case File.ls(expanded) do
            {:ok, names} ->
              names
              |> Enum.sort()
              |> Enum.map(&directory_entry(expanded, &1))

            {:error, reason} ->
              [{:sym, "error"}, file_error(reason, expanded)]
          end
        end,
      {"expand-path", "(expand-path PATH) — expand PATH to an absolute path."} => fn [p] ->
        Path.expand(p)
      end,
      # A write rule compares a path against a root directory. In development
      # _build/dev/lib/compos_core/priv is a symlink to apps/compos_core/priv,
      # so the same directory has two names and a text prefix test fails on one
      # of them. Scheme has no way to read a link, so this resolves them.
      {"file-realpath",
       "(file-realpath PATH) — expand PATH and resolve any symlink in it, so two names for one directory compare equal."} =>
        fn [p] -> realpath(Path.expand(p)) end,
      # The raw stat; tramp.scm makes the dired columns, as for directory-entries.
      {"file-stat", "(file-stat PATH) — return (PERMS SIZE DATE) strings in dired style."} => fn [p] ->
        case File.stat(Path.expand(p), time: :posix) do
          {:ok, s} -> [Atom.to_string(s.type), s.size, s.mtime, s.mode]
          {:error, _} -> false
        end
      end,
      # a sortable mtime (posix seconds), 0 when the file is gone — file-stat
      # formats for display and cannot be ordered
      {"file-mtime",
       "(file-mtime PATH) — return the file's mtime in posix seconds, or 0 if it is gone."} =>
        fn [p] ->
          case File.stat(Path.expand(p), time: :posix) do
            {:ok, stat} -> stat.mtime
            {:error, _} -> 0
          end
        end,
      # a comparable byte count, for the same reason file-mtime exists:
      # file-stat formats a size for display ("17.3M") and cannot be
      # compared. Local paths only, like file-mtime — a remote path fails
      # the stat and answers 0, so a caller sizing a file to decide how
      # much work to do treats a remote file as it did before.
      {"file-size",
       "(file-size PATH) — return the file's size in bytes, or 0 if it is gone or remote."} =>
        fn [p] ->
          case File.stat(Path.expand(p)) do
            {:ok, stat} -> stat.size
            {:error, _} -> 0
          end
        end,
      # Count lines in a regular UTF-8 text file up to max_bytes (default 2 MB).
      # Uses lstat so directories, symlinks, FIFOs, and oversized files answer false
      # without opening them. NUL bytes or invalid UTF-8 mark a file as binary.
      {"file-line-count",
       "(file-line-count PATH [MAX-BYTES]) — return the line count of a regular text file up to MAX-BYTES (default 2097152), or #f for directories, binaries, unreadable, or larger files."} =>
        fn
          [p] -> file_line_count(p, 2_097_152)
          [p, max] when is_integer(max) and max >= 0 -> file_line_count(p, max)
          [p, _] -> file_line_count(p, 2_097_152)
        end,
      # one segment, so a file buffer's slashes survive the round trip
      {"url-encode", "(url-encode S) — percent-encode S as one URL path segment."} => fn [s] ->
        URI.encode(s, &URI.char_unreserved?/1)
      end,
      {"url-decode", "(url-decode S) — decode a percent-encoded URL segment."} => fn [s] ->
        URI.decode(s)
      end,
      {"file-exists?", "(file-exists? PATH) — return #t if PATH exists."} => fn [p] ->
        File.exists?(Path.expand(p))
      end,
      # a file that is not there yet can be created, so it counts as writable
      {"file-writable?",
       "(file-writable? PATH) — return #t when the process can write PATH, or PATH does not exist yet."} =>
        fn [p] ->
          case File.stat(Path.expand(p)) do
            {:ok, stat} -> stat.access in [:write, :read_write]
            {:error, _} -> true
          end
        end,
      # A pattern walk in Scheme costs one call per folder; this is one call.
      {"file-glob",
       "(file-glob PATTERN [SKIP]) — return the local files PATTERN names; `*` matches within one name, `**` any depth of folders. A wildcard skips names that start with a dot, and `**` skips the folders named in the list SKIP."} =>
        fn
          [pattern] -> Compos.Core.Glob.files(pattern)
          [pattern, skip] -> Compos.Core.Glob.files(pattern, skip || [])
        end,
      {"file-directory?", "(file-directory? PATH) — return #t if PATH is a directory."} => fn [p] ->
        File.dir?(Path.expand(p))
      end,
      # (read-file PATH) -> contents, or #f if unreadable
      {"read-file", "(read-file PATH) — return the file's contents, or #f if unreadable."} => fn [
                                                                                                   p
                                                                                                 ] ->
        case File.read(Path.expand(p)) do
          {:ok, text} -> text
          {:error, _} -> false
        end
      end,
      # (autoload-cookies PATH) -> the forms under the ;;;###autoload cookies
      # of the file, in order. The reader is Elixir's; which of those forms
      # become stubs is Scheme's (autoload-install-form!).
      {"autoload-cookies",
       "(autoload-cookies PATH) — the form under each ;;;###autoload line of the file, in order; () when the file has none or does not read."} =>
        fn [p] ->
          case File.read(Path.expand(p)) do
            {:ok, text} -> autoload_cookie_forms(text)
            {:error, _} -> []
          end
        end,
      # (getenv NAME) — an unset OR empty variable is #f: a caller asking for
      # a key wants the next source in the chain, not the empty string
      {"getenv",
       "(getenv NAME) — return the environment variable NAME, or #f if it is unset or empty."} =>
        fn [name] ->
          case System.get_env(name) do
            v when v in [nil, ""] -> false
            v -> v
          end
        end,
      {"exec-path-from-shell!",
       "(exec-path-from-shell! [CALLBACK]) — read PATH from the user's login shell and put it before the daemon's own, for every program started after. Answers the directories added, or #f when the shell gave none in time. With CALLBACK, run in a Task and return :void at once; CALLBACK gets the answer."} =>
        fn
          [] -> exec_path_answer(Compos.Core.ExecPath.refresh())
          # off the lane, a slow profile gets a second and longer try
          [cb] -> async_dispatch(cb, fn -> exec_path_answer(Compos.Core.ExecPath.refresh(limits: [5, 20])) end)
        end,
      {"exec-path-add!",
       "(exec-path-add! DIRS) — put each directory of DIRS that exists at the end of the daemon's PATH; answer the ones added."} =>
        fn [dirs] -> Compos.Core.ExecPath.add(dirs) end,
      # This is mechanism, including for agent-attributed evals. Scheme's
      # permission policy is an overridable convenience, not an OS sandbox.
      {"shell-command->string",
       "(shell-command->string CMD [DIR] [CALLBACK]) — run CMD in a shell; stderr merges into the output. With CALLBACK, run in a Task and return :void at once; CALLBACK gets the output. Without CALLBACK, block up to the shell time limit, then kill CMD and return what it wrote."} =>
        fn
          [cmd] ->
            shell_to_string(cmd, File.cwd!())

          [cmd, dir_or_cb | rest] ->
            {dir, callback} =
              case {dir_or_cb, rest} do
                {cb, []} when not is_binary(cb) -> {File.cwd!(), cb}
                {dir, []} -> {Path.expand(dir), nil}
                {dir, [cb]} -> {Path.expand(dir), cb}
              end

            # a DIR that is not a directory is the caller's error: it comes
            # back here, at the call, before any Task starts
            spawn_dir!(dir)

            if callback do
              async_dispatch(callback, fn -> shell_to_string(cmd, dir, shell_async_limit()) end)
            else
              shell_to_string(cmd, dir)
            end
        end,
      {"scheme-read",
       "(scheme-read STR) — read STR as Scheme data; return the list of top-level forms, or #f when STR does not parse."} =>
        fn [src] ->
          try do
            Compos.Scheme.Reader.read_all(src)
          rescue
            _ -> false
          end
        end,
      # (json-parse STR) — objects become flat plists with symbol keys,
      # null becomes #f; #f on parse failure
      {"json-parse",
       "(json-parse STR) — parse JSON; objects become plists with symbol keys; #f on failure."} =>
        fn [s] ->
          case Jason.decode(s) do
            {:ok, v} -> Compos.Core.LLM.json_to_scheme(v)
            {:error, _} -> false
          end
        end,
      # (json-encode V [PRETTY]) — the inverse: a plist becomes an object,
      # any other list an array. Escaping is the encoder's job, so a value
      # survives a round trip through a file that the printer's own escapes
      # do not. A truthy PRETTY indents the output.
      {"json-encode",
       "(json-encode V [PRETTY]) — encode a Scheme value as a JSON string; a plist becomes an object. A truthy PRETTY indents the output."} =>
        fn
          [v] -> Jason.encode!(Compos.Core.Session.scheme_to_json(v))
          [v, false] -> Jason.encode!(Compos.Core.Session.scheme_to_json(v))
          [v, _pretty] -> Jason.encode!(Compos.Core.Session.scheme_to_json(v), pretty: true)
        end,
      # Formatting is lexical. A Scheme parse and encode cannot preserve JSON
      # null or object key order, so this narrow mechanism keeps the source
      # values intact while Scheme decides when a buffer uses it.
      {"json-format",
       "(json-format STR [SORTED]) — indent valid JSON without changing its values or object key order; return #f on invalid input. SORTED re-encodes the parsed value: a small object sorts its keys, and no newline ends it."} =>
        fn
          [text] ->
            case Jason.decode(text) do
              {:ok, _value} -> Jason.Formatter.pretty_print(text) <> "\n"
              {:error, _reason} -> false
            end

          [text, _sorted] ->
            case Jason.decode(text) do
              {:ok, value} -> Jason.encode!(value, pretty: true)
              {:error, _reason} -> false
            end
        end,
      {"write-file!",
       "(write-file! PATH TEXT) — write TEXT to PATH, create parent directories; return #t."} =>
        fn [p, text] ->
          path = Path.expand(p)
          File.mkdir_p!(Path.dirname(path))
          File.write!(path, text)
          true
        end,
      # a secret on disk: no other user can read it at any moment, and a crash
      # leaves the old file or the new one, never a part of one
      {"write-private-file!",
       "(write-private-file! PATH BYTES) — replace PATH with BYTES in one step, readable by its owner only, and create its parent directories; return #t."} =>
        fn [p, bytes] -> write_private(Path.expand(p), bytes) end,
      # one write in append mode: the bytes go on the end, and a crash never
      # leaves the file shorter than it was, as a rewrite of the whole can
      {"append-file!",
       "(append-file! PATH TEXT) — add TEXT at the end of PATH in one write, create PATH and its parent directories; return #t."} =>
        fn [p, text] ->
          path = Path.expand(p)
          File.mkdir_p!(Path.dirname(path))
          File.write!(path, text, [:append])
          true
        end,
      {"start-process!",
       "(start-process! BUF CMD) — start a shell process attached to BUF; return #t on success."} =>
        fn [buffer, cmd, env] ->
          case Compos.Core.Terminal.start(buffer, cmd, raw: false, env: pty_env(env)) do
            {:ok, _} -> true
            {:error, {:already_started, _}} -> true
            _ -> false
          end
        end,
      {"start-terminal!",
       "(start-terminal! BUF CMD) — start a raw PTY whose bounded plain transcript stays in BUF; return #t on success."} =>
        fn [buffer, cmd, env] ->
          case Compos.Core.Terminal.start(buffer, cmd, env: pty_env(env)) do
            {:ok, _} -> true
            {:error, {:already_started, _}} -> true
            _ -> false
          end
        end,
      {"process-send!",
       "(process-send! BUF TEXT) — send TEXT to the buffer's process; return #t on success."} =>
        fn [buffer, text] ->
          Compos.Core.Terminal.send_text(buffer, text) == :ok
        end,
      {"process-running?", "(process-running? BUF) — return #t if the buffer's process runs."} =>
        fn [buffer] ->
          Compos.Core.Terminal.running?(buffer)
        end,
      {"process-mark",
       "(process-mark BUF) — return the byte position just after the last process output."} =>
        fn [buffer] -> Compos.Core.Terminal.mark(buffer) end,
      {"buffer-substring",
       "(buffer-substring START END) — return the current buffer's text between byte START and END."} =>
        fn [s, e] -> Buffer.slice(Editor.current_buffer(), s, e) end,
      {"process-kill!", "(process-kill! BUF) — kill the buffer's process."} => fn [buffer] ->
        Compos.Core.Terminal.kill(buffer)
        :void
      end,
      {"terminal-status",
       "(terminal-status BUF) — what the program in BUF's terminal says it is doing (OSC 7501): a plist of state (idle working done blocked error), app, kind, msg and tty; #f before it says anything."} =>
        fn [buffer] ->
          case Compos.Core.Terminal.status(buffer) do
            nil -> false
            status -> Compos.Core.Events.scheme(Map.reject(status, fn {_, v} -> is_nil(v) end))
          end
        end,
      {"terminal-foreground",
       "(terminal-foreground BUF) — the command lines of the programs in the foreground of BUF's terminal, the shell first; () when it has none."} =>
        fn [buffer] -> Compos.Core.Terminal.foreground(buffer) end,
      {"terminal-tty",
       "(terminal-tty BUF) — the PTY device of BUF's terminal, such as /dev/ttys012, or #f."} =>
        fn [buffer] -> Compos.Core.Terminal.tty(buffer) || false end,
      {"process-list",
       "(process-list) — return ((BUF CMD) ...) for every running process buffer."} => fn [] ->
        for {name, cmd} <- Compos.Core.Terminal.list(), do: [name, cmd]
      end,
      {"process-restart!",
       "(process-restart! BUF) — kill the buffer's process and run its command again; return #t on success."} =>
        fn [buffer] ->
          case Compos.Core.Terminal.restart(buffer) do
            {:ok, _} -> true
            _ -> false
          end
        end,
      # current line's text (policy-free helper for comint & friends)
      {"line-text", "(line-text) — return the current line's text, without the newline."} =>
        fn [] ->
          buf = Editor.current_buffer()
          text = Buffer.text(buf)
          {bol, eol} = Compos.Core.Text.line_bounds(text, Buffer.point(buf))
          binary_part(text, bol, eol - bol)
        end
    }
  end

  defp discovery_primitives do
    %{
      {"embedding-cache-clear!",
       "(embedding-cache-clear!) — delete cached apropos vectors from disk and memory; return the cache path."} =>
        fn [] ->
          path = Compos.Core.EmbeddingIndex.cache_path()
          :ok = Compos.Core.EmbeddingIndex.clear(path)
          path
        end,
      {"embedding-sync!",
       "(embedding-sync! TEXTS KEY) — embed missing catalog TEXTS and persist their vectors by content hash. KEY is an OpenAI key, or (KEY ENDPOINT MODEL)."} =>
        fn [texts, key] ->
          {key, access} = embedding_access(key)

          case Compos.Core.EmbeddingIndex.sync(texts, key, access) do
            {:ok, count} -> count
            {:error, _reason} -> false
          end
        end,
      # GEN is the catalog generation the texts belong to: the index keeps
      # the vectors it gathered for that generation and rebuilds them for no
      # other. `false` for a query nobody asked before, which needs the
      # network — the caller decides whether to wait for one.
      {"embedding-search",
       "(embedding-search QUERY TEXTS KEY LIMIT ELIGIBLE GEN CACHED-ONLY) — eligible cosine scores for QUERY against the vectors of catalog generation GEN. CACHED-ONLY answers #f rather than embedding a query over the network."} =>
        fn [query, texts, key, limit, eligible, gen, cached_only] ->
          {key, access} = embedding_access(key)
          opts = [gen: gen, cached_only: cached_only == true] ++ access

          case Compos.Core.EmbeddingIndex.search(to_string(query), texts, key, opts) do
            {:ok, scores} ->
              # ELIGIBLE is #t when no filter narrows the answer. Building that
              # mask and handing it over was most of what a query cost, and
              # every entry in it said yes.
              scores
              |> then(fn scored ->
                if is_list(eligible) do
                  mask = List.to_tuple(eligible)

                  Enum.filter(scored, fn {index, _score} ->
                    index < tuple_size(mask) and elem(mask, index)
                  end)
                else
                  scored
                end
              end)
              |> Enum.take(max(0, limit))
              |> Enum.map(fn {index, score} -> [index, score] end)

            {:error, :absent} ->
              false

            # the caller withheld the texts for a generation the index has not
            # gathered yet; it retries with them
            {:error, :not_prepared} ->
              {:sym, "not-prepared"}

            {:error, _reason} ->
              []
          end
        end,
      # Embed QUERY for the next ask. It runs off the caller's lane, so the
      # ask that missed answers from the catalog now and the one after it
      # gets the semantic pass for free.
      {"embedding-warm!",
       "(embedding-warm! QUERY TEXTS KEY GEN) — embed QUERY off the caller's lane so the next ask scores without waiting."} =>
        fn [query, texts, key, gen] ->
          q = to_string(query)
          {k, access} = embedding_access(key)

          Task.Supervisor.start_child(Compos.Core.TaskSupervisor, fn ->
            Compos.Core.EmbeddingIndex.search(q, texts, k, [gen: gen] ++ access)
          end)

          :void
        end
    }
  end

  # The KEY of an embedding primitive: an OpenAI key, or the backend that
  # apropos chose as (KEY ENDPOINT MODEL).
  defp embedding_access([key, endpoint, model]),
    do: {to_string(key), [endpoint: to_string(endpoint), model: to_string(model)]}

  defp embedding_access(key), do: {to_string(key), []}

  defp editor_primitives do
    %{
      # point & motion — operate on the current (active window's) buffer
      {"current-buffer", "(current-buffer) — return the name of the current buffer."} => fn [] ->
        Editor.current_buffer()
      end,
      {"point", "(point) — return point in the current buffer as a byte offset."} => fn [] ->
        Buffer.point(Editor.current_buffer())
      end,
      {"buffer-point", "(buffer-point BUF) — return the buffer's point as a byte offset."} => fn [
                                                                                                   name
                                                                                                 ] ->
        Buffer.point(name)
      end,
      {"buffer-line-at-point",
       "(buffer-line-at-point BUF) — return (LINE TEXT) for the buffer's point."} => fn [name] ->
        {line, text} = Buffer.line_at_point(name)
        [line, text]
      end,
      # ~/.compos in real life, a tmp dir in tests — config and user packages
      {"compos-home", "(compos-home) — return the compos home directory path (~/.compos)."} =>
        fn [] -> Compos.Core.home() end,
      {"compos-cache-dir",
       "(compos-cache-dir) — the folder for files compos can make again: $XDG_CACHE_HOME/compos, or ~/.cache/compos; safe to delete. Write in it through cache-path or cache-put!"} =>
        fn [] -> Compos.Core.cache_dir() end,
      {"compos-cache-dir-set!",
       "(compos-cache-dir-set! DIR) — keep every cache in DIR from now on, Scheme and Elixir alike; #f goes back to the default. Call it in init.scm"} =>
        fn [dir] ->
          Application.put_env(:compos_core, :cache_dir, if(is_binary(dir), do: Path.expand(dir)))
          Compos.Core.cache_dir()
        end,
      {"compos-state-dir",
       "(compos-state-dir) — the folder for what compos keeps but never syncs: the desktop, buffer checkpoints, logs, the socket. ~/.local/state/compos, or state/ in a daemon's own home"} =>
        fn [] -> Compos.Core.state_dir() end,
      {"compos-priv-dir",
       "(compos-priv-dir) — return the bundled Scheme directory (the editor's priv dir)."} =>
        fn [] -> Application.app_dir(:compos_core, "priv") end,
      {"compos-project-dir",
       "(compos-project-dir) — the checkout this daemon runs from, or #f in a release."} =>
        fn [] -> Compos.Core.project_dir() || false end,
      {"compos-config-dir",
       "(compos-config-dir) — where user config reads from (COMPOS_CONFIG, else the home)."} =>
        fn [] -> Compos.Core.config_dir() end,
      # The socket THIS daemon listens on. A second daemon (COMPOS_HOME, or the
      # verify config) listens elsewhere, and anything it spawns must come back
      # to it rather than to the default path.
      {"compos-socket-path",
       "(compos-socket-path) — return the path of this daemon's JSON-RPC socket."} => fn [] ->
        Application.get_env(:compos_rpc, :socket_path, Path.join(Compos.Core.state_dir(), "sock"))
        |> Path.expand()
      end,
      {"socket-listeners",
       "(socket-listeners) — return ((NAME STATUS ADDRESS) ...) for the daemon's listen sockets."} =>
        fn [] ->
          for l <- Compos.Core.Daemon.listeners(), do: [l.name, l.status, l.address]
        end,
      {"listener-restart!",
       "(listener-restart! NAME) — stop and start the named listen socket; return #t."} => fn [
                                                                                                name
                                                                                              ] ->
        case Compos.Core.Daemon.restart_listener(name) do
          :ok ->
            true

          {:error, reason} ->
            raise Compos.Scheme.Eval.Error,
              message: "listener-restart!: #{name}: #{inspect(reason)}"
        end
      end,
      {"release-install-binary!",
       "(release-install-binary! SRC BIN) — install the release executable SRC at BIN, replacing it whole, and prune other builds' unpacked releases; return BIN. Restarting is separate."} =>
        fn [src, bin] ->
          case Compos.Core.Daemon.install_release(src, bin) do
            :ok ->
              Path.expand(bin)

            {:error, reason} ->
              raise Compos.Scheme.Eval.Error,
                message: "could not install #{src} at #{bin}: #{inspect(reason)}"
          end
        end,
      {"daemon-restart!",
       "(daemon-restart!) — save the desktop, restart the daemon, and reload Scheme; return #t."} =>
        fn [] ->
          case Compos.Core.Daemon.restart() do
            :ok ->
              true

            {:error, :desktop_save_failed} ->
              raise Compos.Scheme.Eval.Error, message: "desktop save failed; refusing to restart"

            {:error, {:spawn_failed, _code, out}} ->
              raise Compos.Scheme.Eval.Error,
                message: "could not respawn the daemon: #{inspect(out)}"

            {:error, {:compile_failed, out}} ->
              raise Compos.Scheme.Eval.Error,
                message: "the tree does not compile; staying up: #{out}"
          end
        end,
      # A reload changes what a render would produce, but nothing asks for
      # one: the client repaints on an editor event, and evaluating a
      # definition is not an event. Without this a reloaded modeline, face,
      # or fringe stays on screen exactly as it was until the next keystroke,
      # which reads as "the reload did nothing".
      {"redraw!", "(redraw!) — tell every connected client to re-render every frame; return #t."} =>
        fn [] ->
          Compos.Core.Events.broadcast_editor(:redraw)
          Enum.each(Editor.frame_list(), &Compos.Core.Events.broadcast_frame/1)
          true
        end,
      {"desktop-dirty!",
       "(desktop-dirty!) — schedule persistence after Scheme-owned desktop state changes; return #t."} =>
        fn [] ->
          Compos.Core.Events.broadcast_editor(:scheme_state)
          true
        end,
      # The way back from a boot that brought the windows back and lost the
      # groups. This only reads the file: desktop-globals! installs them,
      # because installing runs Scheme and the caller is already in it.
      {"desktop-file-globals",
       "(desktop-file-globals FILE) — return the globals a desktop file holds, as ((KEY VALUE) ...); the editor is not touched."} =>
        fn [file] ->
          case Compos.Core.Desktop.file_globals(file) do
            {:ok, globals} ->
              globals

            {:error, reason} ->
              raise Compos.Scheme.Eval.Error,
                message: "desktop globals not read from #{file}: #{inspect(reason)}"
          end
        end,
      # The incremental form reloader, which lives in the Session. Scheme
      # cannot reach it otherwise: the diff is over read forms, and the
      # manifest of what each file last held is the Session's state.
      {"reload-files!",
       "(reload-files! PATHS [WHOLE]) — evaluate the changed top-level forms of each .scm, or every form when WHOLE is true, and refresh the modes they redefine; return (FILES FORMS)."} =>
        fn [paths | whole] ->
          opts = if whole in [[], [false], [nil]], do: [], else: [whole: true]

          # the Session handler takes the options; its client takes none
          case GenServer.call(Compos.Core.Session, {:reload_files, List.wrap(paths), opts}, 30_000) do
            {:ok, %{files: files, forms: forms}} ->
              [files, forms]

            {:error, reason} ->
              raise Compos.Scheme.Eval.Error, message: "reload failed: #{inspect(reason)}"
          end
        end,
      # A primitive is an anonymous fun captured when the session booted.
      # Recompiling the module that holds it purges that version, and the
      # next call raises "points to an old version of the code". The dev
      # watcher rebinds after every recompile; this is the door to ask by
      # name when a daemon is already wedged.
      {"refresh-primitives!",
       "(refresh-primitives!) — rebind every Elixir primitive to the version now loaded; return #t."} =>
        fn [] ->
          :ok = Compos.Core.Session.refresh_primitives()
          true
        end,
      {"daemon-provision-workspace!",
       "(daemon-provision-workspace! PATH NAME) — start or reuse a daemon from PATH; return (URL HOME PORT), or #f when this editor starts no workspace daemons."} =>
        fn [workspace, name] ->
          case Compos.Core.Daemon.provision_workspace(workspace, name) do
            {:ok, %{url: url, home: home, port: port}} ->
              [url, home, port]

            {:error, :disabled} ->
              false

            {:error, reason} ->
              raise Compos.Scheme.Eval.Error,
                message: "workspace daemon failed: #{inspect(reason)}"
          end
        end,
      {"goto-char!", "(goto-char! POS) — move point to byte POS; return POS."} => fn [pos] ->
        Buffer.goto(Editor.current_buffer(), pos)
        pos
      end,
      # goto-char! in a named buffer: an async refresh restores point in the
      # buffer it rebuilt, which is not always the current one
      {"buffer-goto!", "(buffer-goto! BUF POS) — move the named buffer's point to byte POS."} =>
        fn [name, pos] ->
          Buffer.goto(name, pos)
          pos
        end,
      {"buffer-windows-follow-point!",
       "(buffer-windows-follow-point! BUF) — every window that shows BUF drops its scroll pin and follows point again; call it after a page replaces its text and places point."} =>
        fn [name] ->
          Editor.windows_follow_point(name) == :ok
        end,
      {"forward-char!",
       "(forward-char!) — move point one character forward; return the new point."} => fn [] ->
        Buffer.forward_char(Editor.current_buffer())
      end,
      {"backward-char!",
       "(backward-char!) — move point one character backward; return the new point."} => fn [] ->
        Buffer.backward_char(Editor.current_buffer())
      end,
      {"forward-word!",
       "(forward-word!) — move point to the end of the next word; return the new point."} =>
        fn [] -> Buffer.forward_word(Editor.current_buffer()) end,
      {"backward-word!",
       "(backward-word!) — move point to the start of the previous word; return the new point."} =>
        fn [] -> Buffer.backward_word(Editor.current_buffer()) end,
      {"next-line!",
       "(next-line!) — move point one line down, keep the goal column; return the new point."} =>
        fn [] -> Buffer.next_line(Editor.current_buffer()) end,
      {"previous-line!",
       "(previous-line!) — move point one line up, keep the goal column; return the new point."} =>
        fn [] -> Buffer.previous_line(Editor.current_buffer()) end,
      {"beginning-of-line!",
       "(beginning-of-line!) — move point to the line start; return the new point."} => fn [] ->
        Buffer.beginning_of_line(Editor.current_buffer())
      end,
      {"end-of-line!", "(end-of-line!) — move point to the line end; return the new point."} =>
        fn [] -> Buffer.end_of_line(Editor.current_buffer()) end,
      {"beginning-of-buffer!",
       "(beginning-of-buffer!) — move point to byte 0; return the new point."} => fn [] ->
        Buffer.beginning_of_buffer(Editor.current_buffer())
      end,
      {"end-of-buffer!",
       "(end-of-buffer!) — move point to the buffer's end; return the new point."} => fn [] ->
        Buffer.end_of_buffer(Editor.current_buffer())
      end,
      # 1-based line -> its start byte offset, O(log n) via the rope's own
      # line index (same lookup mouse-click position resolution already
      # uses) — for goto-line, never walk next-line! in a loop for this
      {"line-start-position",
       "(line-start-position LINE) — return the start byte offset of 1-based LINE."} => fn [line] ->
        {start, _text} = Buffer.line_at(Editor.current_buffer(), trunc(line))
        start
      end,
      {"line-number-at-pos",
       "(line-number-at-pos POS) — return the 1-based line byte offset POS is on."} => fn [pos] ->
        Buffer.line_of(Editor.current_buffer(), trunc(pos))
      end,

      # editing (user-sourced: respects read-only)
      {"insert!", "(insert! TEXT) — insert TEXT at point; errors if the buffer is read-only."} =>
        fn [text] ->
          case Buffer.insert(Editor.current_buffer(), text) do
            :ok -> :void
            {:error, :read_only} -> raise Compos.Scheme.Eval.Error, message: "Buffer is read-only"
          end
        end,
      {"delete-char!",
       "(delete-char! N) — delete N characters at point, backward if negative; return the text."} =>
        fn [n] ->
          case Buffer.delete_char(Editor.current_buffer(), n) do
            {:ok, deleted} -> deleted
            {:error, :read_only} -> raise Compos.Scheme.Eval.Error, message: "Buffer is read-only"
          end
        end,
      {"delete-range!",
       "(delete-range! POS LEN) — delete LEN bytes at byte POS as the user; errors if the buffer is read-only."} =>
        fn [pos, len] ->
          case Buffer.delete_range(Editor.current_buffer(), pos, len) do
            :ok -> :void
            {:error, :read_only} -> raise Compos.Scheme.Eval.Error, message: "Buffer is read-only"
            {:error, :out_of_bounds} -> raise Compos.Scheme.Eval.Error, message: "delete-range!: the range is outside the buffer"
          end
        end,
      {"undo!", "(undo!) — undo one step in the current buffer; return #t on success."} =>
        fn [] ->
          Buffer.undo(Editor.current_buffer()) == :ok
        end,
      {"redo!",
       "(redo!) — redo one step the undos took back in the current buffer; never undoes. Return #t on success, #f when nothing waits."} =>
        fn [] ->
          Buffer.redo(Editor.current_buffer()) == :ok
        end,
      # the redo-run flag only; undo-boundary! is the boundary
      {"break-undo-chain!",
       "(break-undo-chain!) — end a run of undos, so the next undo reverses them (redo). It is not a boundary: see undo-boundary!."} =>
        fn [] ->
          buf = Editor.current_buffer()
          if Buffer.exists?(buf), do: Buffer.break_undo_chain(buf)
          :void
        end,
      {"undo-group!",
       "(undo-group! BUF ON) — while ON, BUF's edits stay one undo step; a block's replace uses this so one landing is one undo."} =>
        fn [name, on] ->
          if Compos.Core.Buffer.exists?(name), do: Compos.Core.Buffer.undo_group(name, on == true)
          :void
        end,
      {"undo-exempt!",
       "(undo-exempt! COMMAND) — exempt COMMAND from the automatic undo-chain break."} => fn [
                                                                                               name
                                                                                             ] ->
        Editor.add_undo_exempt(name)
        :void
      end,
      {"buffer-save!",
       "(buffer-save! [PATH]) — save the current buffer to its path; return the path or #f. With PATH, save there and adopt PATH as the buffer's path."} =>
        fn
          [] ->
            case Buffer.save(Editor.current_buffer()) do
              {:ok, path} -> path
              {:error, :no_path} -> false
            end

          [path] ->
            {:ok, path} = Buffer.save(Editor.current_buffer(), path)
            path
        end,
      {"buffer-detach!",
       "(buffer-detach! NAME) — forget NAME's file; text, point, locals and undo stay. Return #t, or #f when no live buffer has that name."} =>
        fn [name] ->
          if Buffer.exists?(name) do
            Buffer.detach(name)
            true
          else
            false
          end
        end,

      # kill ring
      {"client-select!",
       "(client-select! ALTER DIR GRANULARITY [COUNT]) — ask this frame's editable surface to move (\"move\") or extend (\"extend\") its selection \"forward\" or \"backward\" by \"character\", \"word\", \"line\", \"lineboundary\", \"paragraph\" or \"documentboundary\"; COUNT (default 1) applies the move that many times in one request, which is how a page moves; the client answers with point and mark."} =>
        fn
          [alter, dir, granularity] ->
            Editor.select_request(alter, dir, granularity)
            :void

          [alter, dir, granularity, count] ->
            Editor.select_request(alter, dir, granularity, trunc(count))
            :void
        end,
      {"clipboard-put!",
       "(clipboard-put! TEXT) — put TEXT on the OS clipboard of this frame's client."} => fn [
                                                                                               text
                                                                                             ] ->
        Editor.put_clipboard(text)
        :void
      end,

      # the LiveView app puts its own base URL at boot; a headless daemon
      # (tests, RPC with no web app) still answers with the default
      {"editor-url",
       "(editor-url) — return the base URL this editor serves, e.g. http://localhost:4004."} =>
        fn [] ->
          :persistent_term.get(:compos_editor_url, "http://localhost:4004")
        end,
      {"system-name",
       "(system-name) — return the machine hostname, as Emacs's system-name."} => fn [] ->
        case :inet.gethostname() do
          {:ok, name} -> to_string(name)
          _ -> "localhost"
        end
      end,
      {"daemon-name", "(daemon-name) — return this daemon's configured name."} => fn [] ->
        Application.get_env(:compos_core, :name, "compos")
      end,
      {"daemon-source-root",
       "(daemon-source-root) — return the checkout that supplies this daemon's code."} => fn [] ->
        File.cwd!()
      end,
      {"daemon-workspace-root",
       "(daemon-workspace-root) — return this daemon's workspace root, or #f."} => fn [] ->
        Application.get_env(:compos_core, :workspace_root, false)
      end,
      {"daemon-set-workspace-label!",
       "(daemon-set-workspace-label! PROJECT NAME) — set this daemon's frame-wide workspace label."} =>
        fn [project, name] ->
          Application.put_env(:compos_core, :workspace_project, to_string(project))
          Application.put_env(:compos_core, :workspace_name, to_string(name))
          Compos.Core.Events.broadcast_editor(:workspace_label)
          :void
        end,
      {"daemon-registry-path",
       "(daemon-registry-path) — return the shared daemon registry file path."} => fn [] ->
        Application.get_env(
          :compos_core,
          :daemon_registry_path,
          Path.join(Compos.Core.machine_state_dir(), "daemons.json")
        )
      end,
      {"client-slide!",
       "(client-slide! DIR) — ask this frame's client to slide its panes on the next render; DIR is \"forward\" or \"backward\" along the strip, or \"down\" or \"up\" for the whole desk on a group switch."} =>
        fn [dir] ->
          Editor.slide(to_string(dir))
          :void
        end,
      {"navigate-url!", "(navigate-url! URL) — navigate this frame's browser tab to URL."} => fn [
                                                                                                   url
                                                                                                 ] ->
        Editor.navigate(url)
        :void
      end,

      # buffer-local variables
      {"buffer-set-local!", "(buffer-set-local! BUF KEY VALUE) — set a buffer-local variable."} =>
        fn [buf, k, v] ->
          Buffer.set_local(buf, Opts.plain(k), v)
          :void
        end,
      {"buffer-set-locals!",
       "(buffer-set-locals! BUF PLIST) — set several buffer-locals in one change; the frame refreshes once, not once per key."} =>
        fn [buf, plist] when is_list(plist) ->
          locals = Opts.map(plist, & &1)

          Buffer.set_locals(buf, locals)
          :void
        end,
      {"buffer-local",
       "(buffer-local BUF KEY) — return a buffer-local variable's value, or #f if unset."} => fn [
                                                                                                   buf,
                                                                                                   k
                                                                                                 ] ->
        cond do
          # #f is no buffer: it has no locals, so the answer is #f
          buf == false ->
            false

          # a symbol or a number is never a buffer: the call put KEY first
          match?({:sym, _}, buf) or is_number(buf) ->
            raise Compos.Scheme.Eval.Error,
              message:
                "buffer-local: BUF comes first: (buffer-local BUF KEY); got #{case buf do
                  {:sym, s} -> "'" <> s
                  other -> inspect(other)
                end} as BUF"

          is_binary(k) and not Buffer.exists?(buf) and Buffer.exists?(k) ->
            raise Compos.Scheme.Eval.Error,
              message: "buffer-local: the arguments are swapped: #{inspect(k)} is the buffer; call (buffer-local #{inspect(k)} '#{buf})"

          true ->
            Buffer.get_local(buf, Opts.plain(k)) || false
        end
      end,
      {"buffer-rows",
       "(buffer-rows [SPEC]) — (TOTAL ROWS): the rows of a buffer listing, live and dormant, from one SQL query on meta.db, which never answers older than a change already made. SPEC is a plist: names, ids, chat-ids, modes, agents (#t: every agent's buffer; with modes, those too), exclude-modes, exclude-names, groups, dirs, workspace-roots, app-ids, has-app, render-modes, chat-was-running, selected, hidden, context-only, match (terms over the name, title, path, mode, group label, project and workspace), sort (recent name), group-by (group mode), bucket (group mode: rows come as (KEY NAME ...)), offset, limit, fields. A field is a column: name, id, path, mode, title, group (group-id), group-label, modified, read-only, agent, chat-id, icon, project, workspace, size, summary, chat-log-id, chat-log-size, subagent-parent, workspace-root, app-id, render-mode, owner-parent, attached, chat-was-running, buffer-selected; any other is #f. A row is (NAME FIELD-VALUES...)."} =>
        fn args ->
          spec = with [l] when is_list(l) <- args, do: l, else: (_ -> [])

          opts = Opts.map(spec, &Opts.strings/1)

          Compos.Core.MetaDb.ensure_started()
          {total, rows} = Compos.Core.MetaDb.query(opts)
          [total, Enum.map(rows, fn row -> Enum.map(row, &(&1 || false)) end)]
        end,
      {"buffer-meta-handler!",
       "(buffer-meta-handler! FN) — FN gets every batch of buffer metadata changes as ((NAME DIFF) ...), oldest first: one call per burst, on the ui lane. DIFF is a plist of the new values: name, was (the old name), path, read-only, modified, locals (a plist; #f for a local that went). Text, point and display never send one. #f clears it."} =>
        fn [handler] ->
          Compos.Core.BufferMeta.set_handler(handler)
          :void
        end,
      {"meta-db-annotations",
       "(meta-db-annotations NAMES) — ((NAME ICON MODE GROUP LABEL FACE NOTE PROJECT WORKSPACE PATH) ...) in the order of NAMES, read from meta.db in one query: what the buffer annotator's columns read. ICON is #f for a buffer with no labels yet; a buffer meta.db does not hold is (NAME)."} =>
        fn [names] ->
          Compos.Core.MetaDb.ensure_started()

          Compos.Core.MetaDb.annotations(names)
          |> Enum.map(fn row -> Enum.map(row, &(&1 || false)) end)
        end,
      {"meta-db-candidates",
       "(meta-db-candidates SPEC) — a buffer prompt's whole candidate list from meta.db in one query: meta-db-annotations' rows for the rows SPEC selects (meta-query's filters and sort; recent by default), in that order."} =>
        fn [spec] ->
          Compos.Core.MetaDb.ensure_started()

          opts = Opts.map(spec || [], &Opts.strings/1)

          Compos.Core.MetaDb.candidates(opts)
          |> Enum.map(fn row -> Enum.map(row, &(&1 || false)) end)
        end,
      {"meta-db-labels!",
       "(meta-db-labels! ROWS) — write what only Scheme knows of some buffers into meta.db: ROWS is ((NAME ICON PROJECT WORKSPACE) ...)."} =>
        fn [rows] ->
          Compos.Core.MetaDb.ensure_started()
          Compos.Core.MetaDb.put_labels(rows)
          :void
        end,
      {"meta-db-groups!",
       "(meta-db-groups! GROUPS) — every group into meta.db: GROUPS is ((ID LABEL FACE NOTE) ...). An unchanged list writes nothing."} =>
        fn [groups] ->
          Compos.Core.MetaDb.ensure_started()
          Compos.Core.MetaDb.put_groups(groups)
          :void
        end,
      {"meta-query",
       "(meta-query [SPEC]) — (TOTAL ROWS) from meta.db, one SQL query. SPEC is a plist: names, modes, groups (ids), match (space-separated terms, each a case-blind substring of the name, title, path, mode, group label, project or workspace), hidden, context-only, sort (recent name), offset, limit, fields (path mode title group group-label modified read-only icon project workspace). A row is (NAME FIELD-VALUES...); missing values are #f."} =>
        fn args ->
          Compos.Core.MetaDb.ensure_started()
          spec = with [l] when is_list(l) <- args, do: l, else: (_ -> [])

          opts = Opts.map(spec, &Opts.strings/1)

          {total, rows} = Compos.Core.MetaDb.query(opts)
          [total, Enum.map(rows, fn row -> Enum.map(row, &(&1 || false)) end)]
        end,
      {"buffer-read-many",
       "(buffer-read-many NAMES FIELDS LOCAL-KEYS) — one metadata snapshot per buffer; rows are (NAME FIELD-VALUES... LOCAL-VALUES...). Missing values are #f. Dormant buffers stay asleep. Fields: path, size, modified, read_only, point, mark, id."} =>
        fn [names, fields, keys] ->
          allowed = ~w(path size modified read_only point mark id)a

          fields =
            Enum.map(fields, fn field ->
              name = Opts.plain(field)

              Enum.find(allowed, &(Atom.to_string(&1) == name)) ||
                raise(ArgumentError, "unsupported buffer field: #{name}")
            end)

          Buffer.read_many(names, fields, Enum.map(keys, &Opts.plain/1))
        end,
      # every local at once, so a help page can show a buffer's own state.
      # The name comes back as a symbol, the way the setter takes it.
      {"buffer-locals",
       "(buffer-locals BUF) — return ((KEY VALUE) ...) for every buffer-local, sorted by name."} =>
        fn [buf] ->
          buf
          |> Buffer.locals()
          |> Enum.map(fn {k, v} -> {to_string(k), v} end)
          |> Enum.sort_by(fn {k, _} -> k end)
          |> Enum.map(fn {k, v} -> [{:sym, k}, v || false] end)
        end,

      # mark & region
      {"set-mark!", "(set-mark! POS) — set the mark at byte POS; #f clears the mark."} => fn
        [false] ->
          Buffer.set_mark(Editor.current_buffer(), nil)
          :void

        [pos] ->
          Buffer.set_mark(Editor.current_buffer(), pos)
          :void
      end,
      {"mark", "(mark) — return the mark's byte offset, or #f if no mark is set."} => fn [] ->
        Buffer.mark(Editor.current_buffer()) || false
      end,
      {"region-beginning",
       "(region-beginning) — return the smaller of point and mark as a byte offset."} => fn [] ->
        region_bounds() |> elem(0)
      end,
      {"region-end", "(region-end) — return the larger of point and mark as a byte offset."} =>
        fn [] -> region_bounds() |> elem(1) end,
      {"region-text", "(region-text) — return the text between point and mark."} => fn [] ->
        {s, e} = region_bounds()
        buf = Editor.current_buffer()
        buf |> Buffer.text() |> binary_part(s, e - s)
      end,
      {"delete-region!", "(delete-region!) — delete the text between point and mark."} => fn [] ->
        {s, e} = region_bounds()
        if e > s, do: Buffer.delete_range(Editor.current_buffer(), s, e - s)
        :void
      end,
      {"exchange-point-and-mark!",
       "(exchange-point-and-mark!) — swap point and mark; return #f if no mark is set."} =>
        fn [] ->
          buf = Editor.current_buffer()

          case Buffer.mark(buf) do
            nil ->
              false

            m ->
              p = Buffer.point(buf)
              Buffer.set_mark(buf, p)
              Buffer.goto(buf, m)
              true
          end
        end,

      # tree-sitter: structural nav + queries on the current buffer.
      # Language comes from the buffer-local "ts-lang" (set by modes).
      {"ts-nav",
       "(ts-nav OP) — tree-sitter motion 'forward|'backward|'up|'down; return a byte pos or #f."} =>
        fn [op] ->
          buf = Editor.current_buffer()

          case Buffer.get_local(buf, "ts-lang") do
            nil ->
              false

            lang ->
              case Compos.Core.TS.ts_nav(lang, Buffer.text(buf), Buffer.point(buf), Opts.plain(op)) do
                nil -> false
                pos -> pos
              end
          end
        end,
      # node identity is a byte range, so the caller can walk from the node
      # it stands on instead of from the deepest node under point
      {"ts-node",
       "(ts-node KIND START END OP) — the node KIND covers the range (\"\" for the smallest); return its 'at|'parent|'child|'next|'prev|'top as (KIND START END), or #f."} =>
        fn [kind, start, stop, op] ->
          buf = Editor.current_buffer()
          kind = if is_binary(kind), do: kind, else: ""

          case Buffer.ts_node(buf, kind, start, stop, Opts.plain(op)) do
            nil -> false
            {kind, s, e} -> [kind, s, e]
          end
        end,
      {"ts-children",
       "(ts-children KIND START END) — the named children of that node as ((KIND START END) ...); the range 0..SIZE names the whole file."} =>
        fn [kind, start, stop] ->
          kind = if is_binary(kind), do: kind, else: ""

          Editor.current_buffer()
          |> Buffer.ts_children(kind, start, stop)
          |> Enum.map(fn {k, s, e} -> [k, s, e] end)
        end,
      {"ts-query",
       "(ts-query QUERY) — run a tree-sitter query; return (CAPTURE START END) byte ranges."} =>
        fn [query] ->
          buf = Editor.current_buffer()

          case Buffer.get_local(buf, "ts-lang") do
            nil ->
              []

            lang ->
              lang
              |> Compos.Core.TS.ts_query_nif(Buffer.text(buf), query)
              |> Enum.map(fn {cap, s, e} -> [cap, s, e] end)
          end
        end,
      # Detached text has no buffer parser state. Search commands use this
      # mechanism for a file or an explicit language without changing a
      # buffer's mode or its incremental parser.
      # A list of queries shares one parse, and the answer is one capture
      # list per query.
      {"ts-query-string",
       "(ts-query-string LANG TEXT QUERY) — run a tree-sitter query on detached text; return (CAPTURE START END) byte ranges. With a list of queries, parse once and return one list per query."} =>
        fn [lang, text, query] ->
          cond do
            not (is_binary(lang) and is_binary(text)) ->
              []

            is_binary(query) ->
              lang
              |> Compos.Core.TS.ts_query_nif(text, query)
              |> Enum.map(fn {cap, s, e} -> [cap, s, e] end)

            is_list(query) and Enum.all?(query, &is_binary/1) ->
              lang
              |> Compos.Core.TS.ts_queries(text, query)
              |> Enum.map(fn caps -> Enum.map(caps, fn {cap, s, e} -> [cap, s, e] end) end)

            true ->
              []
          end
        end,
      # Markdown reads its inline ranges this way: the block grammar names
      # them, and one call runs the inline grammar over each of them.
      {"ts-query-ranges",
       "(ts-query-ranges LANG TEXT RANGES QUERY) — parse each (START END) range of TEXT as LANG, run QUERY on it; return (CAPTURE START END) byte ranges in TEXT."} =>
        fn [lang, text, ranges, query] ->
          if is_binary(lang) and is_binary(text) and is_binary(query) and is_list(ranges) do
            size = byte_size(text)

            ranges =
              for [s, e] <- ranges,
                  is_integer(s),
                  is_integer(e),
                  0 <= s,
                  s < e,
                  e <= size,
                  do: {s, e}

            lang
            |> Compos.Core.TS.ts_query_ranges(text, ranges, query)
            |> Enum.map(fn {cap, s, e} -> [cap, s, e] end)
          else
            []
          end
        end,
      {"ts-langs", "(ts-langs) — return the names of the loaded tree-sitter languages."} =>
        fn [] -> Compos.Core.TS.ts_langs() end,
      # one-shot highlight of detached text (embedded code blocks in
      # prose modes); the buffer's own language never enters into it
      {"ts-highlight-string",
       "(ts-highlight-string LANG TEXT) — highlight TEXT as LANG; return (START END SCOPE) byte ranges, () for an unknown language."} =>
        fn [lang, text] ->
          if is_binary(lang) and is_binary(text) do
            lang
            |> Compos.Core.TS.ts_highlight(text)
            |> Enum.map(fn {s, e, scope} -> [s, e, scope] end)
          else
            []
          end
        end,

      {"highlight-html",
       "(highlight-html LANG TEXT) — TEXT as escaped HTML with LANG's f-ts-* spans; the escaped text alone when LANG has no grammar."} =>
        fn [lang, text] when is_binary(lang) and is_binary(text) ->
          Compos.Core.Markdown.Html.highlight(lang, text)
        end,

      # A diff side is a list of lines, drawn one row each. The lines
      # parse as one text, so a string or a comment that spans lines keeps
      # its colour.
      {"ts-highlight-lines",
       "(ts-highlight-lines LANG LINES) — highlight LINES as one LANG text; return per line its (START END SCOPE) runs, in the line's bytes, without overlap."} =>
        fn [lang, lines] ->
          if is_binary(lang) and is_list(lines) and Enum.all?(lines, &is_binary/1) do
            lang
            |> Compos.Core.TS.highlight_lines(lines)
            |> Enum.map(fn runs -> Enum.map(runs, fn {s, e, scope} -> [s, e, scope] end) end)
          else
            []
          end
        end,

      # the face and style maps the page renders. themes.scm owns the
      # tables and calls these; nothing else should. Modes are trusted
      # code (they can eval anything), so a stylesheet ships raw.
      {"faces--put!",
       "(faces--put! CHANGES [FRAME]) — put CHANGES, ((FACE PLIST-or-#f) ...) in order, into the face map the page renders, or into FRAME's own faces; #f drops the face. themes.scm calls this: use set-face-attribute!."} =>
        fn
          [changes] ->
            Editor.put_faces(face_changes(changes))
            :void

          [changes, frame] when is_binary(frame) ->
            Editor.put_faces(face_changes(changes), frame)
            :void
        end,
      {"frame-faces--set!",
       "(frame-faces--set! FACES SKIN [FRAME]) — FRAME's own face map, ((FACE PLIST-or-#f) ...), and SKIN stylesheet; FACES #f gives it the global faces again. themes.scm calls this: use frame-faces-set!."} =>
        fn [faces, skin | rest] ->
          map =
            if is_list(faces),
              do: for({name, attrs} <- face_changes(faces), attrs != nil, into: %{}, do: {name, attrs}),
              else: nil

          fid =
            case rest do
              [f] when is_binary(f) -> f
              _ -> nil
            end

          Editor.set_own_faces(map, if(is_binary(skin), do: skin, else: nil), fid)
          :void
        end,
      {"faces--snapshot",
       "(faces--snapshot) — the face map the page renders, as ((FACE PLIST) ...). themes.scm reads its table with this: use face-list."} =>
        fn [] ->
          for {name, attrs} <- Editor.faces(),
              do: [name, Enum.flat_map(attrs, fn {k, v} -> [{:sym, k}, v] end)]
        end,
      {"style--put!",
       "(style--put! NAME CSS) — put stylesheet NAME on the page. themes.scm calls this: use define-style!."} =>
        fn [name, css] ->
          Editor.put_style(Opts.plain(name), css)
          :void
        end,
      {"faces--get",
       "(faces--get FACE) — the plist FACE renders with, or #f. themes.scm reads its table with this: use face-attribute."} =>
        fn [face] ->
          case Editor.face(Opts.plain(face)) do
            nil -> false
            attrs -> Enum.flat_map(attrs, fn {k, v} -> [{:sym, k}, v] end)
          end
        end,
      {"style--get",
       "(style--get NAME) — the CSS stylesheet NAME renders, or #f. themes.scm reads its table with this: use style-css."} =>
        fn [name] -> Editor.style(Opts.plain(name)) || false end,

      # windows (tiling tree)
      {"split-window!",
       "(split-window! DIR [RATIO]) — split the active window 'h or 'v at RATIO (default 0.5)."} =>
        fn
          [dir] ->
            Editor.split(dir_atom(dir))
            :void

          [dir, ratio] ->
            Editor.split(dir_atom(dir), ratio / 1)
            :void
        end,
      # a dock is a pane of the FRAME, not of a window: it spans the frame
      # and the windows above it shrink by its share
      {"split-root!",
       "(split-root! DIR [RATIO FIRST?]) — split the FRAME 'h or 'v at RATIO, the first pane's share; the new window spans the frame and every other window shrinks. FIRST? puts the new window first: on the left, or on top. Returns the new window."} =>
        fn
          [dir] -> Editor.split_root(dir_atom(dir))
          [dir, ratio] -> Editor.split_root(dir_atom(dir), ratio / 1)
          [dir, ratio, first?] -> Editor.split_root(dir_atom(dir), ratio / 1, nil, first? == true)
        end,
      {"delete-window-id!", "(delete-window-id! WIN) — delete window WIN; return #t on success."} =>
        fn [id] -> Editor.delete_window_by_id(id) == :ok end,
      {"window-id-new!",
       "(window-id-new!) — a window id no window holds and none will be given again; it makes no window."} =>
        fn [] -> Editor.new_window_id() end,
      # a window off the screen is the panes model's alone: the line makes
      # a window when it comes back, and deletes one that leaves
      {"window-arrange!",
       "(window-arrange! SPEC) — lay the frame out as SPEC: (DIR SHARES (SPEC ...)) puts the specs in one line, DIR h side by side or v stacked, SHARES the first one's ratio or a share for each; a leaf is a window id on screen, or (ID BUFFER), the window ID made on BUFFER when no window holds ID; a window not in SPEC is deleted; #t when it did."} =>
        fn [spec] -> Editor.arrange(arrange_spec(spec)) == :ok end,
      {"window-list",
       "(window-list) — return (WIN BUFFER) pairs for the selected frame's windows."} => fn [] ->
        Enum.map(Editor.list_windows(), fn {id, b} -> [id, b] end)
      end,
      {"window-rects",
       "(window-rects) — return (WIN BUFFER X Y W H) rows with fractional rectangles."} =>
        fn [] -> Editor.window_rects() end,
      {"select-window!",
       "(select-window! WIN) — make WIN and its frame active; return #t on success."} => fn [id] ->
        Editor.set_active(id) == :ok
      end,
      {"active-window", "(active-window) — return the active window's id."} => fn [] ->
        Editor.active_window()
      end,
      {"window-point",
       "(window-point WIN) — WIN's own point (Emacs window-point): the buffer's for the selected window, the stored one for any other; #f for no window."} =>
        fn [id] ->
          case Editor.window_point(id) do
            {:ok, p} -> p
            _ -> false
          end
        end,
      {"window-set-point!",
       "(window-set-point! WIN POS) — put WIN's point at byte POS (Emacs set-window-point); #t when WIN exists."} =>
        fn [id, pos] -> Editor.set_window_point(id, pos) == :ok end,
      {"scroll-window!",
       "(scroll-window! WIN LINES) — scroll window WIN by LINES; return #t on success."} => fn [
                                                                                                 id,
                                                                                                 lines
                                                                                               ] ->
        Editor.scroll_window(id, lines) == :ok
      end,
      {"other-window!", "(other-window!) — select the next window in the frame."} => fn [] ->
        Editor.other_window()
        :void
      end,
      {"switch-to-buffer!",
       "(switch-to-buffer! BUF) — show BUF in the active window; return BUF."} => fn [name] ->
        # A forgotten name gets a fresh buffer here too — C-x b creates. A
        # dormant name wakes through the one door.
        started!(Core.ensure_buffer(name))

        if Compos.Core.Frame.buffer_context(),
          do: Compos.Core.Frame.put_buffer(name),
          else: Editor.set_window_buffer(name)

        name
      end,
      # editor.scm wraps this raw primitive: switch-to-buffer-here! runs
      # restore-buffer-runtime! itself, inline, so a dormant buffer's mode
      # setup completes in the current interpreter before the switch
      # returns. The wake here therefore queues no rebuild of its own.
      {"window-switch-buffer!",
       "(window-switch-buffer! BUF) — raw switch that restores a dormant BUF inline; return BUF."} =>
        fn [name] ->
          started!(Core.ensure_buffer(name, restore: false))

          if Compos.Core.Frame.buffer_context(),
            do: Compos.Core.Frame.put_buffer(name),
            else: Editor.set_window_buffer(name)

          name
        end,

      # frames: one per attached client; window primitives above act on the
      # selected frame implicitly. delete-frame! lives in Session;
      # minibuffer.scm wraps it to run the open prompt's cancel handler.
      {"frame-list", "(frame-list) — return frame ids in most-recently-used order."} => fn [] ->
        Editor.frame_list()
      end,
      # A client subscribes to its own frame (Events.subscribe_frame), so the
      # subscriber count is the number of clients that show the frame now.
      {"frame-clients", "(frame-clients ID) — return the number of clients attached to frame ID."} =>
        fn [id] ->
          length(Registry.lookup(Compos.Core.Events.registry(), {:frame, id}))
        end,
      {"client-push!",
       "(client-push! FRAME EVENT JSON) — send EVENT with the JSON string JSON to the clients that show FRAME; the desktop shell's page acts on native-web events. Answers the number of clients."} =>
        fn [id, event, json] when is_binary(event) and is_binary(json) ->
          Compos.Core.Events.push_frame(id, event, json)
          length(Registry.lookup(Compos.Core.Events.registry(), {:frame, id}))
        end,
      {"selected-frame", "(selected-frame) — return the current frame's id."} => fn [] ->
        Compos.Core.Frame.current() || Editor.last_active_frame()
      end,
      {"select-frame!", "(select-frame! FRAME) — make FRAME current; return #t on success."} =>
        fn [id] ->
          # commands run with the dispatching frame stamped in the pdict —
          # retarget it too, or the next primitive undoes the selection
          ok = Editor.select_frame(id) == :ok
          if ok, do: Compos.Core.Frame.put(id)
          ok
        end,
      # Emacs with-selected-frame: stamp FRAME for this process only. Unlike
      # select-frame!, the frame MRU and the window points stay as they are,
      # so work in one frame does not move the frame a person uses.
      {"with-selected-frame",
       "(with-selected-frame FRAME THUNK) — run THUNK with FRAME as the current frame of this lane; no other frame or window changes."} =>
        fn [id, thunk], store ->
          Compos.Core.Frame.with_frame(id, fn ->
            Compos.Scheme.Eval.apply_fn(thunk, [], store)
          end)
        end,
      # a frame of its own: the multi-frame tests and a script that opens a
      # second workspace ask for one
      {"make-frame!", "(make-frame!) — create a frame and return its id."} => fn [] ->
        {:ok, id} = Editor.attach_frame(nil)
        id
      end,
      # every window everywhere: ((id buffer frame-id) ...) — the cross-frame
      # walk for kill-buffer replacement, agent window release
      {"window-list-all",
       "(window-list-all) — return (WIN BUFFER FRAME) rows for every window in every frame."} =>
        fn [] ->
          Enum.map(Editor.list_windows_all(), fn {id, b, fid} -> [id, b, fid] end)
        end,
      # set any window's buffer without selecting it (no frame/focus change).
      # window.scm wraps it (raw-window-set-buffer!) and keeps the window's
      # history and quit record; BUMP #f is a look, the buffer list stays
      {"window-set-buffer!",
       "(window-set-buffer! WIN BUF [BUMP]) — show BUF in window WIN without selection; BUMP #f is a look (from the top, the buffer list alone), 'quiet a display that keeps point and scroll but leaves the buffer list alone; return #t."} =>
        fn
          [id, name] ->
            Editor.window_set_buffer(id, name) == :ok

          [id, name, bump] ->
            mode =
              case Opts.plain(bump) do
                "quiet" -> :quiet
                false -> false
                _ -> true
              end

            Editor.window_set_buffer(id, name, mode) == :ok
        end,
      {"window--set-stack!",
       "(window--set-stack! WIN N) — the count WIN's header line shows: the buffer it shows and the ones under it."} =>
        fn [id, n] when is_integer(n) -> Editor.set_window_stack(id, n) end,
      {"frame-of-window", "(frame-of-window WIN) — return the id of the window's frame, or #f."} =>
        fn [id] -> Editor.frame_of_window(id) || false end,

      # --- the prompt's render snapshot. minibuffer.scm owns the prompt: its
      # handlers, its policy and its history. prompt--do reads and writes the
      # one thing the frame keeps, what its render walk draws, and the popup's.
      {"prompt--do",
       "(prompt--do OP ARG...) — one operation on this frame's prompt or popup. Prompt: show PROMPT CANDIDATES VIEW, hide, facts, filtered, selected, sync, move DELTA, candidates LIST. Popup: start, query TEXT, accept, cmove DELTA. #f when none is open. minibuffer.scm calls this: use minibuffer-selected and the like."} =>
        fn [op | args] -> prompt_do(Opts.plain(op), args) end,
      {"transient-show!",
       "(transient-show! MENU) — show this frame's Transient modal; #t locks keys with no menu; #f clears it."} =>
        fn
          [false] ->
            Editor.set_transient(nil)
            :void

          # #t locks key routing to the frame's transient keymap with no menu
          # panel: the overview needs modal keys over a visible layout
          [true] ->
            Editor.set_transient(%{lock: true})
            :void

          [[title, groups]] ->
            Editor.set_transient(transient_menu(title, groups, []))
            :void

          # (TITLE GROUPS META): META is an alist of header, rail, and legend
          # parts. Scheme decides what each transient says; this only carries
          # the strings to the frame.
          [[title, groups, meta]] ->
            Editor.set_transient(transient_menu(title, groups, meta))
            :void
        end,
      # the dispatcher's ladder reads the frame in one call
      {"key-context",
       "(key-context) — (BUFFER OVERRIDING) for a key lookup: the buffer the key acts on, and (KEYMAP LOCK?) for the frame's overriding keymap or #f."} =>
        fn [] ->
          %{buffer: buffer, overriding: over} = Editor.key_context()

          [
            buffer,
            case over do
              %{map: m, lock: lock} -> [m, lock == true]
              _ -> false
            end
          ]
        end,
      {"overriding-map!",
       "(overriding-map! KEYMAP [LOCK?] [UNTIL-COMMAND?]) — the frame's overriding keymap, ahead of every other; #f clears it. LOCK? makes an unbound key undefined (Transient). UNTIL-COMMAND? drops it when the next command finishes (the prefix argument)."} =>
        fn
          [false] ->
            Editor.set_overriding_map(nil)

          [name] ->
            Editor.set_overriding_map(Opts.plain(name))

          [name, lock] ->
            Editor.set_overriding_map(Opts.plain(name), lock == true)

          [name, lock, until] ->
            Editor.set_overriding_map(Opts.plain(name), lock == true, until == true)
        end,
      {"ignore-errors", "(ignore-errors THUNK) — THUNK's value, or #f when it raises."} => fn [
                                                                                                thunk
                                                                                              ],
                                                                                              store ->
        try do
          Compos.Scheme.Eval.apply_fn(thunk, [], store)
        rescue
          _ -> {false, store}
        catch
          _, _ -> {false, store}
        end
      end,
      {"try-call",
       "(try-call THUNK) — (ok VALUE) when THUNK returns, or (error MESSAGE) when it raises."} =>
        fn [thunk], store ->
          try do
            {val, store} = Compos.Scheme.Eval.apply_fn(thunk, [], store)
            {[{:sym, "ok"}, val], store}
          rescue
            e -> {[{:sym, "error"}, Exception.message(e)], store}
          catch
            kind, reason -> {[{:sym, "error"}, "#{kind}: #{inspect(reason)}"], store}
          end
        end,
      # the ignore-errors for a failure that is a bug: the lane goes on, and
      # *Messages* and the daemon log say what broke and where
      {"report-errors",
       "(report-errors WHERE THUNK) — THUNK's value; when it raises, #f, and the error goes to *Messages* and the log under WHERE."} =>
        fn [where, thunk], store ->
          try do
            Compos.Scheme.Eval.apply_fn(thunk, [], store)
          rescue
            e ->
              report_error(where, Exception.message(e))
              {false, store}
          catch
            kind, reason ->
              report_error(where, "#{kind}: #{inspect(reason)}")
              {false, store}
          end
        end,
      # (load) restores its stamps with this, so a file that raises leaves
      # the loader clean. CLEANUP runs on the store THUNK returns, and its
      # store is the result: during the boot load the global frame lives in
      # the store, so a dropped store drops the set! that CLEANUP did.
      {"unwind-protect",
       "(unwind-protect THUNK CLEANUP) — THUNK's value; CLEANUP runs after THUNK, also when THUNK raises, and the error goes on."} =>
        fn [thunk, cleanup], store ->
          {value, store} =
            try do
              Compos.Scheme.Eval.apply_fn(thunk, [], store)
            catch
              kind, reason ->
                Compos.Scheme.Eval.apply_fn(cleanup, [], store)
                :erlang.raise(kind, reason, __STACKTRACE__)
            end

          {_, store} = Compos.Scheme.Eval.apply_fn(cleanup, [], store)
          {value, store}
        end,
      # The languages whose blocks offer the run key in the rendered page.
      # The fence-kind registry pushes the list on every registration, so
      # the page never mirrors the registry by hand.
      {"preview-run-langs!",
       "(preview-run-langs! LANGS) — name the block languages whose rendered page offers the run key; the fence-kind registry calls this."} =>
        fn [langs] ->
          :persistent_term.put(
            {Compos.Core.Markdown.Html, :run_langs},
            Enum.map(langs, &String.downcase/1)
          )

          :void
        end,
      # the key loop's frame facts (editor.scm names each one: last-command,
      # set-echo! and the rest); #f is unset
      {"frame--get",
       "(frame--get FIELD) — this frame's FIELD, a symbol: echo, pending, prefix-arg, key-capture, last-command, this-command or last-keys; #f when unset. editor.scm calls this: use last-command and the like."} =>
        fn [field] -> Editor.frame_get(frame_field(field)) || false end,
      {"frame--put!",
       "(frame--put! FIELD VALUE) — set this frame's FIELD, as frame--get names them; #f unsets it. editor.scm calls this: use set-echo! and the like."} =>
        fn [field, value] ->
          Editor.frame_put(frame_field(field), value)
          :void
        end,
      {"undo-boundary!",
       "(undo-boundary!) — Emacs undo-boundary: the edits so far are one undo step, the edits after this are the next, even inside one command."} =>
        fn [] ->
          Buffer.undo_boundary(Editor.current_buffer())
          :void
        end,

      # --- the key loop's state doors (key-dispatch! in editor.scm) ----------
      # The key loop is Scheme. These read and write the one fact a key
      # needs from the frame; policy is the loop's.
      {"key-routing",
       "(key-routing) — the frame's key-routing state as a plist: capture, minibuffer, completion, transient, pending, prefix-arg."} =>
        fn [] ->
          s = Editor.snapshot()

          plist(
            capture: Map.get(s, :key_capture),
            minibuffer: s.minibuffer != nil,
            completion: s.completion != nil,
            transient: Map.get(s, :transient) != nil,
            pending: Map.get(s, :pending) || [],
            "prefix-arg": Map.get(s, :prefix_arg)
          )
        end,
      {"key-run-command",
       "(key-run-command NAME) — run NAME the way a key runs it, in the current store; answer (ok) or (error MSG)."} =>
        fn [name], store ->
          group = commands_table()

          case :ets.lookup(group, Opts.plain(name)) do
            [] ->
              {[{:sym, "error"}, "undefined command"], store}

            [{_, closure, _}] ->
              try do
                {_value, store2} = Compos.Scheme.Eval.apply_fn(closure, [], store)
                {[{:sym, "ok"}], store2}
              rescue
                e -> {[{:sym, "error"}, Exception.message(e)], store}
              catch
                kind, reason ->
                  {[{:sym, "error"}, "command failed: " <> to_string(kind) <> ": " <> inspect(reason, limit: 5)], store}
              end
          end
        end,
      {"finish-command!",
       "(finish-command! NAME KEEP-PREFIX) — end NAME: the next command sees it as last-command; KEEP-PREFIX keeps the prefix argument."} =>
        fn [name, keep] ->
          Editor.finish_command(Opts.plain(name), keep == true)
          :void
        end,
      {"user-acted!", "(user-acted!) — note that a key ended any manual-scroll override."} =>
        fn [] ->
          Editor.user_acted()
          :void
        end,
      {"undo-exempt?",
       "(undo-exempt? COMMAND) — #t when COMMAND is exempt from the automatic undo-chain break."} =>
        fn [name] -> Editor.undo_exempt?(Opts.plain(name)) end,
      {"window-rows",
       "(window-rows [WIN]) — text rows of WIN, or of the active window when WIN is omitted."} =>
        fn
          [] -> Editor.window_rows()
          [win] when is_integer(win) -> Editor.window_rows(win)
          _ -> Editor.window_rows()
        end,
      # the client measures its own font and reports it; a window nobody
      # measured is worth the default
      {"buffer-cols",
       "(buffer-cols BUF) — return the text columns of a window showing BUF, else the active window's."} =>
        fn [name] -> Editor.buffer_cols(name) end,
      {"window-cols",
       "(window-cols [WIN]) — return the number of text columns in WIN, or in the active window."} =>
        fn
          [] -> Editor.window_cols()
          [win] when is_integer(win) -> Editor.window_cols(win)
          _ -> Editor.window_cols()
        end,
      # the wrap map is a measurement the client made; Scheme reads it
      # and decides what a row move means
      {"window-wrap-map",
       "(window-wrap-map WIN) — return (VERSION ROWS) as the client measured WIN: the buffer version the page showed, and the byte offsets where its visual rows begin; #f when nothing was measured."} =>
        fn
          [win] when is_integer(win) ->
            case Editor.wrap_map(win) do
              {v, rows} -> [v, rows]
              _ -> false
            end

          _ ->
            false
        end,
      {"window-set-wrap-map!",
       "(window-set-wrap-map! WIN VERSION ROWS) — record a wrap map for WIN the way the client does; for tests and headless drivers."} =>
        fn [win, v, rows]
           when is_integer(win) and is_integer(v) and is_list(rows) ->
          Editor.set_wrap_map(win, v, rows)
          :void
        end,
      {"buffer-version",
       "(buffer-version BUF) — return the buffer's edit version; it grows by one per change."} =>
        fn [name] -> Buffer.version(name) || 0 end,
      {"frame-cols", "(frame-cols) — estimate the usable text columns across the current frame."} =>
        fn [] -> Editor.frame_cols() end,
      {"recenter!", "(recenter!) — center the active window on the cursor line."} => fn [] ->
        Editor.recenter()
        :void
      end,

      # completion popup: candidates = strings or (label hint) pairs
      {"completion-show!",
       "(completion-show! START END CANDIDATES) — show the completion popup for the text START..END; accept replaces that range, and END may lie past point."} =>
        fn [start, end_, candidates] ->
          point = Buffer.point(Editor.current_buffer())
          tail = if is_integer(end_), do: end_ - point, else: 0
          Editor.completion_show(start, tail, candidates)
          :void
        end,
      # the one matcher every surface narrows with; STYLE as in completion-style
      {"completion-match?",
       "(completion-match? LABEL QUERY [STYLE]) — does QUERY match LABEL the way a prompt matches: 'flex (default), 'substring, 'prefix, 'regexp, 'exact."} =>
        fn
          [label, query] ->
            Compos.Core.Candidates.matches?(label, query, [], :flex)

          [label, query, style] ->
            Compos.Core.Candidates.matches?(label, query, [], Compos.Core.Candidates.style(style))
        end,
      {"regexp-quote", "(regexp-quote TEXT) — TEXT with every regexp character escaped."} => fn [
                                                                                                  text
                                                                                                ] ->
        Regex.escape(text)
      end,
      {"completion-dismiss!", "(completion-dismiss!) — dismiss the completion popup."} => fn [] ->
        Editor.completion_dismiss()
        :void
      end,
      # words in the current buffer with the given prefix (dabbrev fuel)
      {"buffer-words",
       "(buffer-words PREFIX) — return the buffer's words with PREFIX, sorted, without PREFIX itself."} =>
        fn [prefix] ->
          text = Buffer.text(Editor.current_buffer())

          ~r/[A-Za-z_][A-Za-z0-9_?!-]*/
          |> Regex.scan(text)
          |> List.flatten()
          |> Enum.uniq()
          |> Enum.filter(&(String.starts_with?(&1, prefix) and &1 != prefix))
          |> Enum.sort()
        end,
      # whitespace-separated word count (writing-mode modeline, M-x count-words)
      {"count-words", "(count-words BUF) — return the buffer's whitespace-separated word count."} =>
        fn [buf] ->
          ~r/\S+/ |> Regex.scan(Buffer.text(buf)) |> length()
        end,
      # escape hatch: current-buffer defaults to the minibuffer's OWN text
      # while one is active, so a preview hook that wants to act on the
      # invoking buffer (e.g. goto-char! for a same-buffer position
      # preview) must toggle this off around that call, then back on
      {"set-mb-redirect!",
       "(set-mb-redirect! BOOL) — toggle redirection of current-buffer to the minibuffer's text."} =>
        fn [bool] ->
          Editor.set_mb_redirect(bool)
          :void
        end,
      # the way back to dormancy: preview wakes candidates, the prompt's
      # close puts the ones nobody picked back to sleep
      {"buffer-sleep!",
       "(buffer-sleep! NAME) — checkpoint NAME and stop its process; the buffer stays known. #f when NAME is on screen, busy, or pinned."} =>
        fn [name] ->
          Compos.Core.sleep_buffer(name) == :ok
        end,
      {"buffer-store-export!",
       "(buffer-store-export! IDS DIR) — copy the checkpoint and history log of each buffer id into DIR/buffers and DIR/docs; a live one checkpoints first. Answers the ids copied."} =>
        fn [ids, dir] when is_list(ids) and is_binary(dir) ->
          Compos.Core.BufferStore.export(Enum.filter(ids, &is_binary/1), Path.expand(dir))
        end,
      {"buffer-store-adopt!",
       "(buffer-store-adopt! DIR GROUP FROM-HOME TO-HOME) — make the checkpoints buffer-store-export! wrote into DIR dormant buffers here, in GROUP, with FROM-HOME rewritten to TO-HOME; a known id or name keeps the buffer here. Answers ((OLD-ID ID NAME ADOPTED?) ...)."} =>
        fn [dir, group, from, to] when is_binary(dir) ->
          str = fn v -> if is_binary(v), do: v, else: nil end
          Compos.Core.BufferStore.adopt(Path.expand(dir), str.(group), str.(from), str.(to))
        end,
      {"set-frame-group-label!",
       "(set-frame-group-label! NAME [FRAME]) — record a frame's group context; #f clears it. FRAME defaults to the selected one."} =>
        fn
          [label] ->
            Editor.set_frame_group_label(if(is_binary(label), do: label, else: nil))
            :void

          [label, fid] ->
            Editor.set_frame_group_label(
              if(is_binary(label), do: label, else: nil),
              if(is_binary(fid), do: fid, else: nil)
            )

            :void
        end,
      {"set-frame-group-style!",
       "(set-frame-group-style! NAME COLOR [FRAME]) — record a frame's group label and accent color."} =>
        fn
          [label, color] ->
            Editor.set_frame_group_style(
              if(is_binary(label), do: label, else: nil),
              if(is_binary(color), do: color, else: nil)
            )

            :void

          [label, color, fid] ->
            Editor.set_frame_group_style(
              if(is_binary(label), do: label, else: nil),
              if(is_binary(color), do: color, else: nil),
              if(is_binary(fid), do: fid, else: nil)
            )

            :void
        end,

      # filesystem (dired's hands)
      {"delete-file!",
       "(delete-file! PATH) — delete a file or empty directory; return #t or error."} => fn [p] ->
        path = Path.expand(p)

        result =
          case File.lstat(path) do
            {:ok, %{type: :directory}} -> File.rmdir(path)
            {:ok, _} -> File.rm(path)
            {:error, reason} -> {:error, reason}
          end

        case result do
          :ok ->
            true

          {:error, reason} ->
            raise Compos.Scheme.Eval.Error, message: "delete failed: #{reason} (#{path})"
        end
      end,
      {"trash-file!",
       "(trash-file! PATH) — move one file or directory to the user trash; return its new path."} =>
        fn [p, dir] ->
          # tramp.scm names the trash folder: the trash-directory setting
          path = Path.expand(p)
          trash = Path.expand(dir)
          :ok = File.mkdir_p(trash)
          target = unused_path(Path.join(trash, Path.basename(path)))

          case File.rename(path, target) do
            :ok ->
              target

            {:error, reason} ->
              raise Compos.Scheme.Eval.Error,
                message: "trash failed: #{reason} (#{path} -> #{target})"
          end
        end,
      {"system-type", "(system-type) — the host system as Emacs names it: darwin or gnu/linux."} =>
        fn [] -> if :os.type() == {:unix, :darwin}, do: "darwin", else: "gnu/linux" end,
      {"copy-file!",
       "(copy-file! SOURCE DESTINATION) — copy one file or directory without overwriting; return DESTINATION."} =>
        fn [source, destination] ->
          source = Path.expand(source)
          destination = Path.expand(destination)

          cond do
            path_present?(destination) ->
              raise Compos.Scheme.Eval.Error,
                message: "copy failed: destination exists (#{destination})"

            true ->
              :ok = File.mkdir_p(Path.dirname(destination))

              case File.cp_r(source, destination) do
                {:ok, _paths} ->
                  destination

                {:error, reason, failed} ->
                  raise Compos.Scheme.Eval.Error,
                    message: "copy failed: #{reason} (#{failed})"
              end
          end
        end,
      {"set-file-mode!", "(set-file-mode! PATH MODE) — set octal MODE such as 755 on PATH."} =>
        fn [p, mode] ->
          path = Path.expand(p)

          with {value, ""} <- Integer.parse(to_string(mode), 8),
               :ok <- File.chmod(path, value) do
            true
          else
            :error ->
              raise Compos.Scheme.Eval.Error, message: "invalid octal mode: #{mode}"

            {:error, reason} ->
              raise Compos.Scheme.Eval.Error,
                message: "chmod failed: #{reason} (#{path})"

            {_value, _rest} ->
              raise Compos.Scheme.Eval.Error, message: "invalid octal mode: #{mode}"
          end
        end,
      {"touch-file!", "(touch-file! PATH) — update PATH's mtime or create an empty file."} => fn [
                                                                                                   p
                                                                                                 ] ->
        path = Path.expand(p)
        :ok = File.mkdir_p(Path.dirname(path))

        case File.touch(path) do
          :ok ->
            true

          {:error, reason} ->
            raise Compos.Scheme.Eval.Error,
              message: "touch failed: #{reason} (#{path})"
        end
      end,
      {"make-symlink!",
       "(make-symlink! TARGET LINK) — create LINK as a symbolic link to TARGET without overwriting."} =>
        fn [target, link] ->
          link = Path.expand(link)

          if path_present?(link) do
            raise Compos.Scheme.Eval.Error,
              message: "link failed: destination exists (#{link})"
          else
            :ok = File.mkdir_p(Path.dirname(link))

            case File.ln_s(target, link) do
              :ok ->
                link

              {:error, reason} ->
                raise Compos.Scheme.Eval.Error,
                  message: "link failed: #{reason} (#{link})"
            end
          end
        end,
      # the buffer keeps its process, so nothing in it moves. A name that is
      # taken (live or in history) answers false: the caller picks another.
      {"buffer-rename!",
       "(buffer-rename! OLD NEW) — rename a buffer in place, keeping its text, point, locals and undo; return NEW, or #f if the name is taken. Policy lives in rename-buffer!."} =>
        fn [old, new] ->
          case Compos.Core.rename_buffer(old, new) do
            {:ok, name} -> name
            {:error, _reason} -> false
          end
        end,
      {"rename-file!",
       "(rename-file! SOURCE DESTINATION) — move a file or directory and carry an open buffer with it."} =>
        fn [source, destination] ->
          case Compos.Core.rename_file(source, destination) do
            {:ok, path} ->
              path

            {:error, reason} ->
              raise Compos.Scheme.Eval.Error,
                message:
                  "rename failed: #{reason} (#{Path.expand(source)} -> #{Path.expand(destination)})"
          end
        end,
      {"make-directory!",
       "(make-directory! PATH) — create the directory and its parents; return #t."} => fn [p] ->
        File.mkdir_p!(Path.expand(p))
        true
      end
    }
  end

  # --- git (Compos.Core.Git; policy in packages/git.scm) ----------------------
  # Every primitive takes an optional trailing callback. With one, the git
  # command runs in a supervised Task and the callback gets the value — the
  # Session never blocks on git. Without one, the caller waits: an agent
  # through the RPC `eval` path needs an answer, not a promise.
  #
  # Values cross as plists — (key value ...) with symbol keys. An error is
  # the plist (error "message"), which `list?` tells apart from a string.
  defp git_primitives do
    %{
      {"git-root",
       "(git-root DIR [CB]) — return the absolute work-tree root of DIR, or (error MSG)."} => fn [
                                                                                                   dir
                                                                                                   | rest
                                                                                                 ] ->
        git_dispatch(rest, fn -> Git.root(dir) end, & &1)
      end,
      # (git-status DIR [PATHSPEC] [CALLBACK]) — a pathspec scopes the read
      # to one subtree, so the diff you get is the directory you are in
      # (diff-word-range OLD NEW) -> ((OS OE) (NS NE)), or #f when the two
      # lines differ at neither end. Byte scanning with UTF-8 boundaries is
      # mechanism; deciding what to emphasise with it is diff-mode's.
      {"diff-word-range",
       "(diff-word-range OLD NEW) — return ((OS OE) (NS NE)) byte ranges of the differing span, or #f."} =>
        fn [old, new] ->
          case word_range(old, new) do
            nil -> false
            {{os, oe}, {ns, ne}} -> [[os, oe], [ns, ne]]
          end
        end,
      # (diff-parse TEXT) -> the same file plists git-diff returns. Text that
      # git handed us whole — a commit — has no structured form of its own.
      {"diff-parse",
       "(diff-parse TEXT) — parse unified-diff TEXT into the same file plists git-diff returns."} =>
        fn [text] ->
          text |> Compos.Core.Git.parse() |> diff_plist()
        end,
      {"git-prefix",
       "(git-prefix DIR [CB]) — return DIR's path inside its work tree with a trailing slash, or \"\" at the root."} =>
        fn [dir | rest] ->
          git_dispatch(rest, fn -> Git.prefix(dir) end, & &1)
        end,
      {"git-status",
       "(git-status DIR [PATHSPEC] [CB]) — return (path P orig-path P2 index X worktree Y) plists; a pathspec scopes the read."} =>
        fn [dir | rest] ->
          {path, rest} = opt_path(rest)

          git_dispatch(
            rest,
            fn -> Git.status(dir, path) end,
            &Enum.map(&1, fn e -> status_plist(e) end)
          )
        end,
      # (git-diff DIR) | (git-diff DIR OPTS) | (git-diff DIR OPTS CALLBACK)
      {"git-diff",
       "(git-diff DIR [OPTS] [CB]) — return parsed file plists; OPTS is (base REF path P staged BOOL)."} =>
        fn
          [dir] ->
            git_dispatch([], fn -> Git.diff(dir, []) end, &diff_plist/1)

          [dir, opts] ->
            if callback?(opts) do
              git_dispatch([opts], fn -> Git.diff(dir, []) end, &diff_plist/1)
            else
              git_dispatch([], fn -> Git.diff(dir, diff_opts(opts)) end, &diff_plist/1)
            end

          [dir, opts | rest] ->
            git_dispatch(rest, fn -> Git.diff(dir, diff_opts(opts)) end, &diff_plist/1)
        end,
      {"git-stage-file",
       "(git-stage-file DIR PATH [CB]) — stage one path in the index; return #t or (error MSG)."} =>
        fn [dir, path | rest] ->
          git_dispatch(rest, fn -> Git.stage_file(dir, path) end, fn _ -> true end)
        end,
      {"git-stage-patch",
       "(git-stage-patch DIR PATCH [CB]) — apply one unified patch to the index; return #t or (error MSG)."} =>
        fn [dir, patch | rest] ->
          git_dispatch(rest, fn -> Git.stage_patch(dir, patch) end, fn _ -> true end)
        end,
      {"git-log",
       "(git-log DIR N [PATHSPEC] [CB]) — return the last N commits as (sha short-sha author date subject) plists."} =>
        fn [dir, n | rest] ->
          {path, rest} = opt_path(rest)

          git_dispatch(
            rest,
            fn -> Git.log(dir, n, path) end,
            &Enum.map(&1, fn c -> log_plist(c) end)
          )
        end,
      {"git-show", "(git-show DIR REF [CB]) — return the raw text of one commit."} => fn [
                                                                                           dir,
                                                                                           ref
                                                                                           | rest
                                                                                         ] ->
        git_dispatch(rest, fn -> Git.show(dir, Opts.plain(ref)) end, & &1)
      end
    }
  end

  # --- the file watcher (Compos.Core.Watch) -----------------------------------
  # The event is content-free: it names the root and nothing else, so the
  # handler re-queries. `fs-on-change!` holds ONE handler, like
  # `on-event!`; editor.scm keeps the subscriber list, because a list of
  # subscribers is policy.
  defp watch_primitives do
    %{
      {"watch-path!",
       "(watch-path! DIR ['deep]) — watch DIR for changes, refcounted; return the watched root or (error MSG). A plain watch counts the direct children of DIR; 'deep counts the whole tree below it."} =>
        fn [dir | rest] ->
          deep? = rest == [{:sym, "deep"}]

          case Compos.Core.Watch.watch(Opts.plain(dir), Compos.Core.Watch, deep: deep?) do
            {:ok, root} -> root
            {:error, msg} -> [{:sym, "error"}, msg]
          end
        end,
      {"unwatch-path!",
       "(unwatch-path! DIR ['deep]) — drop one watch reference, 'deep for a deep one; the subscription stops at zero."} =>
        fn [dir | rest] ->
          Compos.Core.Watch.unwatch(Opts.plain(dir), Compos.Core.Watch, deep: rest == [{:sym, "deep"}])
          :void
        end,
      {"watched-paths", "(watched-paths) — return the watched roots."} => fn [] ->
        Compos.Core.Watch.watching()
      end,
      {"fs-on-change!",
       "(fs-on-change! FN) — register the ONE handler that gets a root when a watched tree changes."} =>
        fn [handler] ->
          Roots.put({:fs_handler}, handler)
          :void
        end,
      # clicking a block in a rich view. The client holds a buffer and the
      # block's own id string, not a command, so it needs a closure to hand
      # them to — the same one-handler shape as on-event! and
      # fs-on-change!. What an id means is the mode's business.
      {"block-on-click!",
       "(block-on-click! FN) — register the ONE handler that gets (BUF ID) when a block with a click id is clicked."} =>
        fn [handler] ->
          Roots.put({:block_click_handler}, handler)
          :void
        end,
      # a package's own words for what a block view draws: <work-experience>,
      # <application>. The renderer draws a tag it does not know as a div, so
      # a package names its elements here and its view keeps them.
      {"define-element!",
       "(define-element! NAME) — let block views draw NAME as an element of its own, a package's semantic tag such as work-experience."} =>
        fn [name] ->
          if is_binary(name) and Regex.match?(~r/\A[a-z][a-z0-9]*(-[a-z0-9]+)*\z/, name) and
               name not in ~w(script style iframe object embed form input textarea select link meta base frame frameset) do
            :persistent_term.put(
              {:compos, :block_elements},
              MapSet.put(block_elements(), name)
            )

            true
          else
            false
          end
        end
    }
  end

  @doc "The element names packages registered with define-element!."
  def block_elements, do: :persistent_term.get({:compos, :block_elements}, MapSet.new())

  @doc """
  Run the registered block click handler. The UI calls this: it holds a
  buffer and an opaque block id, and the policy for what a click does is
  Scheme's.
  """
  def block_click(buffer, id) do
    with handler when handler != nil <- Roots.get({:block_click_handler}) do
      Compos.Core.Session.apply_callback(handler, [buffer, id])
    end

    :ok
  end

  # The intra-line diff: strip the common prefix and the common suffix and
  # report what is left on each side. Exact when one span changed, which is
  # what most edited lines are, and it never lies about the ends.
  defp word_range(old, new) do
    p = common_prefix_len(old, new)

    s =
      common_suffix_len(
        binary_part(old, p, byte_size(old) - p),
        binary_part(new, p, byte_size(new) - p)
      )

    omid = byte_size(old) - p - s
    nmid = byte_size(new) - p - s

    if omid <= 0 and nmid <= 0,
      do: nil,
      else: {{p, p + omid}, {p, p + nmid}}
  end

  defp common_prefix_len(a, b), do: common_prefix_len(a, b, 0)

  defp common_prefix_len(a, b, i) do
    if i < byte_size(a) and i < byte_size(b) and :binary.at(a, i) == :binary.at(b, i),
      do: common_prefix_len(a, b, i + 1),
      else: utf8_floor(a, i)
  end

  defp common_suffix_len(a, b), do: common_suffix_len(a, b, 0)

  defp common_suffix_len(a, b, i) do
    sa = byte_size(a) - 1 - i
    sb = byte_size(b) - 1 - i

    if sa >= 0 and sb >= 0 and :binary.at(a, sa) == :binary.at(b, sb),
      do: common_suffix_len(a, b, i + 1),
      # the suffix STARTS at byte_size - i, and that index must be a
      # character boundary too, or the emphasis splits a codepoint
      else: byte_size(a) - utf8_floor(a, byte_size(a) - i)
  end

  # never split a multi-byte character: walk back off a continuation byte
  defp utf8_floor(_bin, 0), do: 0

  defp utf8_floor(bin, i) do
    if i < byte_size(bin) and Bitwise.band(:binary.at(bin, i), 0xC0) == 0x80,
      do: utf8_floor(bin, i - 1),
      else: i
  end

  # a leading string in the tail is a pathspec; a closure is the callback
  defp opt_path([p | rest]) when is_binary(p), do: {p, rest}
  defp opt_path(rest), do: {nil, rest}

  defp git_dispatch([], work, shape), do: git_value(work.(), shape)

  defp git_dispatch([callback | _], work, shape),
    do: async_dispatch(callback, fn -> git_value(work.(), shape) end)

  defp exec_path_answer({:ok, added}), do: added
  defp exec_path_answer({:error, _}), do: false

  # run WORK in a Task and hand its value to CALLBACK through the Session —
  # the single writer of the interpreter store. The closure stays rooted in
  # Roots until the callback fires, which protects it from the GC.
  defp async_dispatch(callback, work) do
    key = {:async_call, make_ref()}
    rooted? = Roots.hold(key, callback)
    # the callback comes back to the lane, frame, and buffer that asked, as
    # a task-run! callback does; a poll on its own lane stays off :ui
    fid = Compos.Core.Frame.current()
    buffer = Compos.Core.Frame.buffer_context()
    lane = Compos.Core.Lane.current() || :ui
    # the work and its callback act for whoever asked: a Task starts with
    # an empty process dictionary, so the principal is handed on here
    principal = Compos.Core.Principal.held()

    watch_id = Process.get(:compos_watch_listener)

    case Task.Supervisor.start_child(Compos.Core.TaskSupervisor, fn ->
           if principal, do: Compos.Core.Principal.put(principal)

           try do
             value = work.()
             Compos.Core.Session.apply_callback(callback, [value], fid, lane, buffer)
           after
             if rooted?, do: Roots.drop(key)
           end
         end) do
      {:ok, pid} when is_binary(watch_id) ->
        Compos.Core.EventListeners.watch(watch_id, pid)

      _ ->
        :ok
    end

    :void
  end

  defp catalog_plist(info) when is_map(info),
    do: Opts.plist(info, [:snapshot_id, :captured_at, :models, :providers, :stale_days, :path])

  defp git_value({:ok, value}, shape), do: shape.(value)
  defp git_value({:error, msg}, _shape), do: [{:sym, "error"}, msg]

  defp callback?({:closure, _, _, _}), do: true
  defp callback?({:builtin, _, _}), do: true
  defp callback?({:interposed, _, _}), do: true
  defp callback?(_), do: false

  defp status_plist(e), do: Opts.plist(e, [:path, :orig_path, :index, :worktree])

  defp diff_plist(files) do
    for f <- files do
      Opts.plist(
        %{f | hunks: Enum.map(f.hunks, &hunk_plist/1)},
        ~w(file_a file_b binary? patch_head start_byte end_byte hunks)a
      )
    end
  end

  defp hunk_plist(h) do
    lines = for {tag, text} <- h.lines, do: [{:sym, Atom.to_string(tag)}, text]

    Opts.plist(
      %{h | lines: lines},
      ~w(header old_start old_count new_start new_count patch start_byte end_byte lines)a
    )
  end

  defp log_plist(c), do: Opts.plist(c, [:sha, :short_sha, :author, :date, :subject])

  # (base "HEAD" path "lib/x.ex" staged #t): Git.diff's own names; a #f
  # base drops the ref and diffs the work tree against the index
  defp diff_opts(plist) do
    m = Opts.map(plist, &Opts.string/1)
    [base: Map.get(m, "base", "HEAD"), path: m["path"], staged: m["staged"] == true]
  end

  # ((FACE PLIST-or-#f) ...) as [{name, attrs | nil}]
  defp face_changes(changes) do
    Enum.map(changes, fn
      [name, false] -> {Opts.plain(name), nil}
      [name, plist] -> {Opts.plain(name), Opts.map(plist)}
    end)
  end

  defp dir_atom({:sym, "h"}), do: :h
  defp dir_atom({:sym, "v"}), do: :v
  defp dir_atom("h"), do: :h
  defp dir_atom("v"), do: :v

  defp json_to_scheme_value(value) do
    value
    |> Jason.encode!()
    |> Jason.decode!()
    |> Compos.Core.LLM.json_to_scheme()
  end

  # (DIR SHARES (SPEC ...)) is a line; anything else is a line item
  defp arrange_spec([dir, shares, children]) when is_list(children) do
    case Opts.plain(dir) do
      d when d in ["h", "v"] -> {String.to_atom(d), shares, Enum.map(children, &arrange_spec/1)}
      _ -> [dir, shares, children]
    end
  end

  defp arrange_spec(item), do: item

  # The transient menu the frame renders. META rows: ("subtitle" TEXT),
  # ("context" TEXT), ("chips" ((LABEL ACTIVE?) ...)), ("columns" ((TITLE ...) ...)),
  # ("detail" (TITLE ((KEY VALUE TONE) ...) NOTE)), ("legend" ((KEY LABEL) ...)),
  # ("layout" NAME).
  # a prompt's VIEW alist, as minibuffer.scm composes it, to the frame's map
  defp mb_view(view) do
    (view || [])
    |> Enum.map(fn [k, v] -> mb_view_field(Opts.plain(k), v) end)
    |> Enum.reject(&is_nil/1)
    |> Map.new()
  end

  # VIEW keys as minibuffer.scm writes them (show); hide and facts answer
  # a plist; the rest pass Editor.prompt_op/3 through, nil as #f
  defp prompt_do("show", [prompt, candidates, view]) do
    Editor.minibuffer_show(prompt, candidates, mb_view(view))
    :void
  end

  defp prompt_do("hide", []) do
    case Editor.minibuffer_close() do
      nil -> false
      mb -> plist(prompt: mb.prompt, input: mb.input, selected: mb.selected, "prompt-sel": mb.prompt_sel, total: mb.total)
    end
  end

  defp prompt_do(op, args) do
    case Editor.prompt_op(String.to_existing_atom(op), args) do
      %{} = f -> plist(input: f.input, selected: f.selected, touched: f.touched, "prompt-sel": f.prompt_sel)
      :ok -> :void
      nil -> false
      reply -> reply
    end
  end

  defp mb_view_field("input", v), do: {:input, v}
  defp mb_view_field("completing", v), do: {:completing, v == true}
  defp mb_view_field("query", v), do: {:query, mb_query_rule(Opts.plain(v))}
  defp mb_view_field("match-hint", v), do: {:match_hint, v}
  defp mb_view_field("completion-style", v), do: {:completion_style, Compos.Core.Candidates.style(v)}
  defp mb_view_field("preselect", v), do: {:preselect, if(Opts.plain(v) == "prompt", do: :prompt, else: :first)}
  defp mb_view_field("style", v), do: {:style, v}
  defp mb_view_field("anchor", v) when is_integer(v), do: {:anchor, v}
  defp mb_view_field("anchor", _), do: {:anchor, nil}
  defp mb_view_field("note", v), do: {:note, v}
  defp mb_view_field("legend", v), do: {:legend, v}
  defp mb_view_field("html", v), do: {:html, v}
  defp mb_view_field("selected", v), do: {:selected, v}
  defp mb_view_field(_, _), do: nil

  @frame_fields Map.new(
                  ~w(echo pending prefix-arg key-capture last-command this-command last-keys),
                  &{&1, String.to_atom(String.replace(&1, "-", "_"))}
                )
  # a keyword list as a Scheme plist; nil is #f
  defp plist(kw), do: Enum.flat_map(kw, fn {k, v} -> [{:sym, Atom.to_string(k)}, if(v == nil, do: false, else: v)] end)

  defp frame_field(field), do: Map.fetch!(@frame_fields, Opts.plain(field))

  defp mb_query_rule("segment"), do: :segment
  defp mb_query_rule("none"), do: :none
  defp mb_query_rule(_), do: :input

  defp transient_menu(title, groups, meta) do
    meta = Map.new(meta, fn [k, v] -> {Opts.plain(k), v} end)

    columns =
      case Map.get(meta, "columns") do
        [_ | _] = cols -> Enum.map(cols, fn col -> Enum.map(col, &to_string/1) end)
        # a menu with no columns of its own: one column per group
        _ -> Enum.map(groups, fn [heading, _rows] -> [heading] end)
      end

    %{
      title: title,
      columns: columns,
      subtitle: Map.get(meta, "subtitle", ""),
      layout: Map.get(meta, "layout", ""),
      context: Map.get(meta, "context", ""),
      chips:
        Enum.map(Map.get(meta, "chips", []), fn [label, active] ->
          %{label: label, active: active == true}
        end),
      detail: transient_detail(Map.get(meta, "detail", false)),
      legend:
        Enum.map(Map.get(meta, "legend", []), fn [key, label] -> %{key: key, label: label} end),
      groups:
        groups
        |> Enum.map_reduce(0, fn [heading, rows], idx ->
          {items, next_idx} =
            Enum.map_reduce(rows, idx, fn [key, description, value, kind, behavior, selected], i ->
              item = %{
                index: i,
                key: key,
                description: description,
                value: value,
                kind: Opts.plain(kind),
                behavior: Opts.plain(behavior),
                selected: selected
              }

              {item, i + 1}
            end)

          {%{title: heading, items: items}, next_idx}
        end)
        |> elem(0)
    }
  end

  defp transient_detail([title, rows, note]) do
    %{
      title: title,
      rows: Enum.map(rows, fn [k, v, tone] -> %{k: k, v: v, tone: Opts.plain(tone)} end),
      note: note
    }
  end

  defp transient_detail(_), do: nil

  defp find_file(path, opts) do
    case Core.open_file(path, opts) do
      {:ok, name} -> name
      {:error, :already_exists} -> Path.expand(path)
    end
  end

  # (fold-get BUF 'all) reads the union, the same word overlay-clear! uses
  defp fold_tag(tag), do: if(Opts.plain(tag) == "all", do: :all, else: Opts.plain(tag))

  # A key sequence is a list of keys. Scheme writes one the way a person
  # says it — "C-x b" — and the keymaps hold ["C-x", "b"]. Take either.
  # A bare string reaching the keymap walk raises inside the Editor call,
  # and an Editor that dies loses every buffer's local keymap.
  # a binding is a command name, or (keymap NAME): a prefix key that leads
  # to another keymap


  # System.cmd has no time limit, so a hung command would hold the caller —
  # and in the inline form the caller is the Session — forever. Run through
  # a port, kill the OS process at the limit, and return what it wrote.
  defp shell_to_string(cmd, dir, limit \\ nil) do
    spawn_dir!(dir)
    shell_to_string_in(cmd, dir, limit)
  end

  # The caller gets the error as a Scheme error, and *Messages* does not:
  # a bad DIR is the mistake of the code that called, so it is told.
  defp spawn_dir!(dir) do
    case Compos.Core.SpawnDir.problem(dir, "shell-command->string") do
      nil -> :ok
      text -> raise Compos.Scheme.Eval.Error, message: text
    end
  end

  defp shell_to_string_in(cmd, dir, limit) do
    limit = limit || shell_inline_limit()

    port =
      Port.open({:spawn_executable, "/bin/sh"}, [
        :binary,
        :exit_status,
        :stderr_to_stdout,
        args: ["-c", cmd],
        cd: dir
      ])

    deadline = System.monotonic_time(:millisecond) + limit
    t0 = System.monotonic_time(:millisecond)
    out = collect_port(port, deadline, [])
    report_slow_shell(cmd, dir, System.monotonic_time(:millisecond) - t0)
    out
  rescue
    # A shell that cannot start (emfile: the daemon has no free file
    # descriptor; enoent: DIR is gone) must say so. An empty string reads
    # as a command that printed nothing.
    e ->
      text = "cannot run the shell in #{dir}: #{Exception.message(e)}"
      report_error("shell-command->string", text)
      text
  end

  # The inline form holds its lane for as long as the command runs, so a
  # slow command is a frozen editor. The lane log names the job "eval" and
  # stops there; without the command text, a slow shell is invisible. Name
  # it here, at the same threshold the lane uses.
  @slow_shell_ms 250

  defp report_error(where, text) do
    require Logger
    where = where |> Opts.plain() |> to_string()
    Logger.warning("report-errors: #{where}: #{text}")
    Compos.Core.Session.message("#{where}: #{text}", "error")
  end

  defp report_slow_shell(cmd, dir, ms) when ms > @slow_shell_ms do
    require Logger
    Logger.debug("shell: #{ms}ms in #{dir}: #{String.slice(cmd, 0, 160)}")
  end

  defp report_slow_shell(_cmd, _dir, _ms), do: :ok

  defp collect_port(port, deadline, acc) do
    left = deadline - System.monotonic_time(:millisecond)

    receive do
      {^port, {:data, chunk}} ->
        collect_port(port, deadline, [acc | chunk])

      {^port, {:exit_status, _}} ->
        IO.iodata_to_binary(acc)
    after
      max(left, 0) ->
        kill_port(port)
        IO.iodata_to_binary(acc)
    end
  end

  defp kill_port(port) do
    case Port.info(port, :os_pid) do
      {:os_pid, pid} -> System.cmd("kill", ["-9", Integer.to_string(pid)])
      _ -> :ok
    end

    Port.close(port)
    flush_port(port)
  catch
    _, _ -> flush_port(port)
  end

  # a port message left in the mailbox would reach handle_info and crash
  # the Session — drain every message the closed port already sent
  defp flush_port(port) do
    receive do
      {^port, _} -> flush_port(port)
    after
      0 -> :ok
    end
  end

  defp shell_inline_limit, do: Application.get_env(:compos_core, :shell_timeout_ms, 15_000)

  defp shell_async_limit,
    do: Application.get_env(:compos_core, :shell_async_timeout_ms, 600_000)

  defp pty_env(env), do: Enum.map(env, fn [k, v] -> {k, v} end)

  @entry_keys ~w(name type bytes mtime mode error)a

  defp directory_entry(dir, base) do
    path = Path.join(dir, base)

    entry =
      case File.lstat(path, time: :posix) do
        {:ok, s} ->
          name = if s.type == :directory, do: base <> "/", else: base
          %{name: name, type: Atom.to_string(s.type), bytes: s.size, mtime: s.mtime, mode: s.mode}

        {:error, reason} ->
          %{name: base, type: "missing", bytes: 0, mtime: 0, error: file_error(reason, path)}
      end

    Opts.plist(entry, Enum.filter(@entry_keys, &Map.has_key?(entry, &1)))
  end

  defp file_line_count(path, max_bytes) when is_binary(path) do
    expanded = Path.expand(path)

    case File.lstat(expanded) do
      {:ok, %{type: :regular, size: 0}} ->
        0

      {:ok, %{type: :regular, size: size}} when size <= max_bytes ->
        case File.read(expanded) do
          {:ok, data} ->
            if :binary.match(data, <<0>>) == :nomatch and String.valid?(data) do
              newlines = length(:binary.matches(data, "\n"))
              if :binary.last(data) == ?\n, do: newlines, else: newlines + 1
            else
              false
            end

          {:error, _} ->
            false
        end

      _ ->
        false
    end
  end

  defp file_line_count(_, _), do: false

  defp file_error(reason, path) do
    detail = reason |> :file.format_error() |> List.to_string()
    "#{detail}: #{path}"
  end

  defp path_present?(path) do
    case File.lstat(path) do
      {:ok, _} -> true
      {:error, :enoent} -> false
      {:error, _} -> true
    end
  end

  defp unused_path(path, suffix \\ 0) do
    candidate = if suffix == 0, do: path, else: path <> ".#{suffix}"
    if path_present?(candidate), do: unused_path(path, suffix + 1), else: candidate
  end

  # Resolve every symlink on the path, one component at a time. A link that
  # points at another link resolves through @realpath_hops rounds and then
  # stops, so a link that points at itself cannot spin here.
  @realpath_hops 8
  defp realpath(path) do
    path
    |> Path.split()
    |> Enum.reduce("/", fn seg, acc -> resolve_link(Path.join(acc, seg), @realpath_hops) end)
  end

  defp resolve_link(path, 0), do: path

  defp resolve_link(path, hops) do
    case File.read_link(path) do
      {:ok, "/" <> _ = target} -> resolve_link(Path.expand(target), hops - 1)
      {:ok, target} -> resolve_link(Path.expand(target, Path.dirname(path)), hops - 1)
      _ -> path
    end
  end

  defp region_bounds do
    buf = Editor.current_buffer()
    p = Buffer.point(buf)

    case Buffer.mark(buf) do
      nil -> {p, p}
      m -> {min(p, m), max(p, m)}
    end
  end
  @autoload_cookie ";;;###autoload"

  # The text after a cookie line reads as one form. A form that does not
  # read is skipped: a broken cookie is that file's problem, not the boot's.
  defp autoload_cookie_forms(text) do
    text
    |> String.split("\n")
    |> Enum.with_index()
    |> Enum.filter(fn {line, _} -> String.trim(line) == @autoload_cookie end)
    |> Enum.flat_map(fn {_, i} ->
      rest = text |> String.split("\n") |> Enum.drop(i + 1) |> Enum.join("\n")

      try do
        {form, _} = Compos.Scheme.Reader.read_one(rest)
        [form]
      rescue
        _ -> []
      end
    end)
  end

end
