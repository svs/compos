defmodule Compos.Core.LLM do
  @moduledoc """
  The one async LLM primitive everything composes over: gptel pipes, copilot
  completions, chat backends. Runs in a supervised Task — a slow or failing
  request can never block a keystroke.

  The wire is `req_llm`: provider translation, streaming, and tool-call
  encoding are the library's job. This module owns the tool loop, the
  Scheme-registry integration, prompt-cache policy, and the usage ledger.
  Internal loop shapes stay Anthropic-style (`%{"stop_reason" => ...,
  "content" => blocks}`) — `req_llm` structs translate at the edge, and the
  `:llm_request_fun` / `:llm_chat_fun` app-env seams stub the wire for tests
  exactly as before.

  Model routing (`model/0` strings), the key, the address and the prompt
  cache are Scheme's: `llm-request-plan` (packages/llm-gate.scm) answers
  them for each call, and this module carries the plan to the wire.

  Tool use (gptel-style, native): `complete_tools/6` runs the tool_use loop.
  Tool definitions and handlers live in the Scheme registry
  (packages/tools.scm, `define-tool!`); this module converts specs to JSON,
  drives the round-trips, and dispatches calls back into the session
  (`Session.call_fn` on the Scheme dispatcher closure).
  """

  alias Compos.Core.Session

  @doc "Synchronous request — for callers managing their own tasks."
  def request(prompt), do: run_request(prompt, model())

  @doc """
  Report what one turn or one call used, as the backend got it.

  Core does not read usage. It publishes one event on "llm:usage", and a
  package that listens there turns it into tokens and dollars. Usage
  formats change with every provider and adapter; a package can follow
  them with a reload.

  A backend reports when a turn ends, on every way out: done, cancelled,
  failed, crashed. A one-off call (llm, llm-tools) reports as kind :call.
  The report holds:

    * `:usage` - the usage as the backend or the adapter gave it, or nil
    * `:slug`, `:connector`, `:backend`, `:model` - what ran the turn
    * `:cost` - the adapter's own cost, as it sent it, or nil
    * `:end` - "done", "cancelled", "failed" or "crashed"

  It never raises: a lost report must not stop the turn.
  """
  def report_usage(report, kind \\ :turn) when is_map(report) do
    data =
      Map.merge(
        %{usage: nil, slug: nil, connector: nil, backend: nil, model: nil, cost: nil, end: "done"},
        Map.take(report, [:usage, :slug, :connector, :backend, :model, :cost, :end])
      )

    Compos.Core.Events.publish("llm:usage", kind, data)
    :ok
  rescue
    _ -> :error
  catch
    :exit, _ -> :error
  end

  def complete(prompt, callback) when is_function(callback, 1),
    do: complete(prompt, model(), callback)

  # on_error gets the error text; without one the error goes to *Messages*
  def complete(prompt, requested_model, callback, on_error \\ nil)
      when is_binary(requested_model) and is_function(callback, 1) do
    # the callback acts for whoever asked; a Task does not inherit it
    principal = Compos.Core.Principal.held()

    {:ok, _} =
      Task.Supervisor.start_child(Compos.Core.TaskSupervisor, fn ->
        if principal, do: Compos.Core.Principal.put(principal)
        # an exit inside the request (a lane timeout on the key lookup, a
        # killed pool) must reach the caller: a silent death leaves every
        # callback waiting forever
        result =
          try do
            run_request(prompt, requested_model)
          catch
            :exit, reason -> {:error, "llm request exited: #{inspect(reason)}"}
          end

        case result do
          {:ok, text} -> callback.(text)
          {:error, msg} when is_function(on_error, 1) -> on_error.(msg)
          {:error, msg} -> Session.message("llm error: #{msg}", "error")
        end
      end)

    :ok
  end

  # Tests and user integrations historically supplied a one-argument seam.
  # A two-argument seam can additionally observe/honor the buffer-local model.
  defp run_request(prompt, requested_model) do
    case Application.get_env(:compos_core, :llm_request_fun) do
      nil -> default_request(prompt, requested_model)
      fun when is_function(fun, 1) -> fun.(prompt)
      fun when is_function(fun, 2) -> fun.(prompt, requested_model)
    end
  end

  @doc """
  Async tool loop. `specs` is Scheme data: ((name description params) ...)
  with params ((pname type description [optional]) ...) — or, for bridged
  MCP tools, a JSON input-schema string in place of the params list.
  `dispatcher` is a Scheme closure `(name args-plist) -> result`; `callback`
  gets the final text. opts: `:on_usage` is called (before `callback`) with
  the summed usage map of every round, plus "cost" when llmdb prices the
  model; the call is also reported on "llm:usage" (report_usage/2).
  """
  def complete_tools(prompt, system, specs, dispatcher, callback, opts \\ [])
      when is_function(callback, 1) do
    # every tool the loop runs acts for whoever started it: the caller's
    # held principal, never opts[:slug], which is data the caller wrote
    principal = Compos.Core.Principal.held()

    {:ok, _} =
      Task.Supervisor.start_child(Compos.Core.TaskSupervisor, fn ->
        if principal, do: Compos.Core.Principal.put(principal)

        case run_tool_loop([%{role: "user", content: prompt}], system, specs, dispatcher, opts) do
          {:ok, text, usage, _stop} ->
            deliver_usage(usage, opts[:model] || model(), opts[:on_usage])
            callback.(text)

          {:error, msg} ->
            Session.message("llm error: #{msg}", "error")
        end
      end)

    :ok
  end

  @doc """
  The synchronous tool loop — `complete_tools/6` wraps it in a Task, and
  `Backend.ReqLLM` drives it from its own turn task. `messages` are
  Anthropic-shaped; returns `{:ok, final_text, summed_usage, stop_reason}`.
  The stop reason is the provider's own: a reply cut off at the token limit
  says so instead of passing for a finished one.

  Event opts (all optional): `:on_chunk` / `:on_thinking` receive streamed
  text deltas (and, when the wire didn't stream, the whole final text);
  `:on_tool` receives `(id, name, input)` before a dispatch; `:on_tool_done`
  receives `(id, result)` after; `:gate` receives `(name, input)` before a
  dispatch and returns `:allow` or `{:deny, reason}` — the permission
  chokepoint every direct-lane tool call passes through — or answers an
  intrinsic tool itself with `{:ok, text}` or `{:error, text}`. `:on_record`
  receives `(role, blocks)` for every message this loop appends to
  `messages` — the caller's conversation of record grows by exactly what
  went on the wire. `:on_round_usage` receives the running usage total
  after each round, so a turn that never returns can still be billed.
  `:model` overrides `model/0`.
  `:steer` is a zero-arg fn the loop calls before each next model request.
  After a tool response, its text joins the tool-result message. After a
  normal response, it starts the next request without ending the turn.
  """
  def run_tool_loop(messages, system, specs, dispatcher, opts \\ []) do
    tools = Enum.map(specs, &tool_json/1)

    opts =
      opts
      |> Map.new()
      |> Map.merge(loop_plan(specs))

    tool_loop(messages, system, tools, dispatcher, 0, %{}, opts)
  end

  # One step of a turn, for M-x chat-perf. The collector keeps the end time
  # and the duration, so the list can place each step on a time line.
  defp chat_stage(nil, _stage, _ms, _detail), do: :ok

  defp chat_stage(slug, stage, ms, detail) do
    :telemetry.execute(
      [:compos, :chat, :stage],
      %{duration: ms, queue: 0},
      %{slug: slug, stage: stage, detail: detail}
    )
  end

  # what this round put on the wire, in whole kilobytes: the figure that
  # explains a slow round better than the round number does. external_size
  # measures the term without building the binary, so a large conversation
  # costs the round nothing to report.
  defp wire_kb(messages), do: "#{div(:erlang.external_size(messages), 1024)} KB wire"

  # the round stamp, which only a turn with a slug pays for
  defp stage_round(nil, _rounds, _ms, _messages, _answer), do: :ok

  defp stage_round(slug, rounds, ms, messages, answer),
    do:
      chat_stage(
        slug,
        "round #{rounds + 1} model",
        ms,
        "#{wire_kb(messages)} · #{cache_split(answer)}"
      )

  # What THIS round paid for, not the turn's running total: the fresh
  # tokens it had to prefill and the ones the provider served from cache.
  # A round that reads 0 cached is a cache miss, and a turn full of them
  # is the thing to chase.
  defp cache_split({:ok, %{"usage" => usage}}) when is_map(usage) do
    fresh = usage["input_tokens"] || usage["prompt_tokens"] || 0
    cached = usage["cache_read_input_tokens"] || 0
    total = fresh + cached

    case total do
      0 -> "no usage"
      _ -> "#{kt(fresh)} fresh + #{kt(cached)} cached (#{div(cached * 100, total)}% hit)"
    end
  end

  defp cache_split(_), do: ""

  defp kt(n) when n >= 1000, do: "#{div(n, 1000)}k"
  defp kt(n), do: "#{n}"

  # the model the call ran, not the global one: llm-tools can pin a model
  defp deliver_usage(usage, requested_model, on_usage) do
    report_usage(
      %{usage: usage, model: requested_model, backend: "llm-tools", cost: usage["cost"]},
      :call
    )

    if on_usage,
      do: on_usage.(Map.put(usage, "cost", Compos.Core.LLMUsage.cost(requested_model, usage)))
  end

  defp tool_loop(_messages, _system, _tools, _dispatcher, rounds, _usage, opts)
       when rounds >= :erlang.map_get(:max_rounds, opts),
       do: {:error, "tool loop exceeded #{opts.max_rounds} rounds"}

  defp tool_loop(messages, system, tools, dispatcher, rounds, usage, opts) do
    req =
      %{messages: messages, system: system, tools: tools}
      |> maybe_put(:on_chunk, opts[:on_chunk])
      |> maybe_put(:on_thinking, opts[:on_thinking])
      |> maybe_put(:model, opts[:model])
      |> maybe_put(:reasoning_effort, opts[:reasoning_effort])
      # the stream stamps "http open" against this slug. Without it the
      # stamp is silent and the turn shows no handshake.
      |> maybe_put(:slug, opts[:slug])

    round0 = System.monotonic_time(:millisecond)
    answer = ask_model(req, rounds)

    stage_round(
      opts[:slug],
      rounds,
      System.monotonic_time(:millisecond) - round0,
      messages,
      answer
    )

    case answer do
      {:ok, %{"stop_reason" => "tool_use", "content" => blocks} = resp} ->
        emit_unstreamed_text(resp, opts)

        results = run_tool_blocks(blocks, dispatcher, opts)

        # text steered in mid-turn rides the same user message as the tool
        # results, after them — and the record below keeps the merged turn,
        # so the replay matches this wire byte-for-byte
        results = results ++ steered_blocks(opts[:steer])

        # a tool round appends two messages. Both go into the record, in
        # this order: the model re-reads its own call beside its result.
        record(opts, "assistant", blocks)
        record(opts, "user", results)

        messages =
          messages ++ [%{role: "assistant", content: blocks}, %{role: "user", content: results}]

        usage = add_usage(usage, resp)
        report_round_usage(opts, usage)
        tool_loop(messages, system, tools, dispatcher, rounds + 1, usage, opts)

      {:ok, %{"content" => blocks} = resp} ->
        emit_unstreamed_text(resp, opts)
        record(opts, "assistant", blocks)
        usage = add_usage(usage, resp)
        report_round_usage(opts, usage)

        text = Enum.map_join(blocks, "", &(&1["text"] || ""))

        case steered_blocks(opts[:steer]) do
          [] ->
            case empty_reply_nudge(text, rounds, opts) do
              nil ->
                {:ok, text, usage, stop_of(resp)}

              # the model ran tools and then said nothing: ask once, in the
              # same turn, for the reply the user is owed. The words are
              # Scheme's (the context's empty-reply-nudge).
              nudge ->
                ask = [%{"type" => "text", "text" => nudge}]
                record(opts, "user", ask)
                prior = if blocks == [], do: [], else: [%{role: "assistant", content: blocks}]
                messages = messages ++ prior ++ [%{role: "user", content: ask}]
                opts = Map.put(opts, :empty_reply_nudge, nil)
                tool_loop(messages, system, tools, dispatcher, rounds + 1, usage, opts)
            end

          steered ->
            record(opts, "user", steered)

            messages =
              messages ++
                [%{role: "assistant", content: blocks}, %{role: "user", content: steered}]

            tool_loop(messages, system, tools, dispatcher, rounds + 1, usage, opts)
        end

      {:error, msg} ->
        {:error, msg}
    end
  end

  # the nudge applies once, only after tool rounds, and only to a blank reply
  # A stream that opened and then failed (a dropped connection, an overload
  # or a 5xx sent mid-stream, a stream that ended with no reply and no
  # finish reason) is asked again once with the same messages, after the
  # API's retry-after when it gave one. A second failure ends the turn with
  # an error that names the round: the chat shows it, and the stop reason
  # says error. A final error (no key, a refusal the open already ruled on)
  # is not asked again.
  @retry_after_cap_ms 60_000

  defp ask_model(req, rounds) do
    case chat_fun().(req) do
      {:error, {:dropped, why, after_ms}} ->
        if req[:on_chunk],
          do: req.on_chunk.("\n\n[the model stream failed: #{why}; asking again]\n\n")

        if is_integer(after_ms) and after_ms > 0,
          do: Process.sleep(min(after_ms, @retry_after_cap_ms))

        case chat_fun().(req) do
          {:error, again} ->
            {:error,
             "the model stream failed in round #{rounds + 1}, and again on its one retry: " <>
               error_text(again)}

          answer ->
            answer
        end

      answer ->
        answer
    end
  end

  defp error_text({:dropped, why, _}), do: why
  defp error_text(msg) when is_binary(msg), do: msg
  defp error_text(other), do: inspect(other)

  defp empty_reply_nudge(text, rounds, opts) do
    nudge = opts[:empty_reply_nudge]

    if is_binary(nudge) and nudge != "" and rounds > 0 and String.trim(text) == "",
      do: nudge,
      else: nil
  end

  defp stop_of(%{"stop_reason" => r}) when is_binary(r), do: r
  defp stop_of(_), do: "end_turn"

  # A model can return several independent tool_use blocks in one round.
  # Read-only Scheme handlers run as structured BEAM tasks, bounded per turn;
  # any write/unknown call keeps the whole round on the serial dispatcher.
  # The conservative all-read rule makes mixed rounds an ordering barrier.
  defp run_tool_blocks(blocks, dispatcher, opts) do
    calls = for %{"type" => "tool_use"} = block <- blocks, do: block

    if length(calls) > 1 and Enum.all?(calls, &read_tool?(&1, opts)) do
      Enum.each(calls, &tool_started(&1, opts))

      calls
      |> Task.async_stream(
        &tool_result(&1, dispatcher, opts, true, false),
        max_concurrency: max(1, opts.concurrency),
        ordered: true,
        timeout: opts.tool_timeout_ms,
        on_timeout: :kill_task
      )
      |> Enum.zip(calls)
      |> Enum.map(fn
        {{:ok, result}, _call} ->
          result

        {{:exit, reason}, call} ->
          text = "error: concurrent tool failed: #{inspect(reason)}"
          tool_finished(call, text, opts)
          tool_result_block(call, text, true)
      end)
    else
      Enum.map(calls, &tool_result(&1, dispatcher, opts, false, true))
    end
  end

  defp tool_result(call, dispatcher, opts, concurrent?, emit_start?) do
    if emit_start?, do: tool_started(call, opts)

    tool0 = System.monotonic_time(:millisecond)

    {result, error?} =
      case gate_call(opts[:gate], call["name"], call["input"]) do
        :allow -> run_tool(dispatcher, call["name"], call["input"], concurrent?, opts[:slug])
        {:ok, text} -> {to_string(text), false}
        {:error, text} -> {"error: #{text}", true}
        {:deny, why} ->
          {"permission denied: #{why}", true}
      end

    chat_stage(
      opts[:slug],
      "tool #{call["name"]}",
      System.monotonic_time(:millisecond) - tool0,
      if(concurrent?, do: "concurrent", else: "")
    )

    tool_finished(call, result, opts)
    tool_result_block(call, result, error?)
  end

  defp tool_started(call, opts) do
    if opts[:on_tool], do: opts[:on_tool].(call["id"], call["name"], call["input"])
  end

  defp tool_finished(call, result, opts) do
    if opts[:on_tool_done], do: opts[:on_tool_done].(call["id"], result)
  end

  defp tool_result_block(call, result, error?) do
    %{type: "tool_result", tool_use_id: call["id"], content: result, is_error: error?}
  end

  defp read_tool?(call, opts), do: call["name"] in opts[:read_only]

  # The rules of one turn's loop are Scheme's (llm-loop-plan): which tools
  # may run side by side, how many at once and for how long, and how many
  # rounds a turn may run. It asks on the loop's own lane, as its tools run:
  # a busy UI never holds a turn. No answer runs every call in order, which
  # is always safe, under the cap the plan had before it moved.
  defp loop_plan(specs) do
    {:ok, plist} = Session.call_named("llm-loop-plan", [specs], nil, 30_000, {:llm, self()})

    for [{:sym, k}, v] <- Enum.chunk_every(plist, 2), into: %{},
        do: {k |> String.replace("-", "_") |> String.to_existing_atom(), v}
  catch
    _, _ -> %{read_only: [], max_rounds: 200}
  end

  # The running total, after every round. A turn that is cancelled or that
  # dies mid-loop still spent what it spent: the caller holds this figure
  # and can bill it even though no result ever came back.
  defp report_round_usage(%{on_round_usage: f}, usage) when is_function(f, 1), do: f.(usage)
  defp report_round_usage(_opts, _usage), do: :ok

  defp maybe_put(map, _k, nil), do: map
  defp maybe_put(map, k, v), do: Map.put(map, k, v)

  defp steered_blocks(nil), do: []

  defp steered_blocks(steer) when is_function(steer, 0) do
    for text <- steer.(), is_binary(text), text != "" do
      %{"type" => "text", "text" => text}
    end
  end

  # no gate configured (a bare (llm-tools ...) call) runs as before
  defp gate_call(nil, _name, _input), do: :allow
  defp gate_call(gate, name, input), do: gate.(name, input)

  # An empty content list is not a message any provider accepts, so it is
  # not a record entry either.
  defp record(%{on_record: f}, role, blocks) when is_function(f, 2) and blocks != [],
    do: f.(role, blocks)

  defp record(_opts, _role, _blocks), do: :ok

  # a stubbed (or non-streaming) wire emits no deltas — feed the round's
  # text through on_chunk so renderers see it exactly once either way
  defp emit_unstreamed_text(%{"streamed" => true}, _opts), do: :ok

  defp emit_unstreamed_text(%{"content" => blocks}, %{on_chunk: on_chunk})
       when is_function(on_chunk, 1) do
    # the same extraction the loop uses for its final text — a tool_use
    # block simply has no "text", so it contributes nothing
    text = Enum.map_join(blocks, "", &(&1["text"] || ""))
    if text != "", do: on_chunk.(text)
    :ok
  end

  defp emit_unstreamed_text(_resp, _opts), do: :ok

  # sum token counts across the loop's rounds
  defp add_usage(acc, %{"usage" => usage}) when is_map(usage),
    do:
      Map.merge(acc, usage, fn _k, a, b ->
        if is_number(a) and is_number(b), do: a + b, else: b
      end)

  defp add_usage(acc, _), do: acc

  # MCP tools dispatch in Elixir, never through the Scheme session — a slow
  # web fetch inside Session.call_fn would block every keystroke.
  # Returns {result-text, error?}: the wire marks a failed tool result, and
  # the record keeps the mark.
  defp run_tool(_dispatcher, "mcp__" <> _ = name, input, _concurrent?, slug) do
    case Compos.Core.MCP.call_qualified(name, input, slug: slug) do
      {:ok, text} -> {text, false}
      {:error, msg} -> {"error: #{msg}", true}
    end
  end

  defp run_tool(dispatcher, name, input, concurrent?, _slug) do
    # the tool loop's own lane: a slow Scheme tool holds this loop, not
    # the UI — self() is the loop task, so each loop serializes alone
    result =
      if concurrent? do
        Session.call_fn_concurrent(dispatcher, [name, json_to_scheme(input)], nil, 30_000, name)
      else
        Session.call_fn(
          dispatcher,
          [name, json_to_scheme(input)],
          nil,
          {:llm, self()},
          "tool #{name}"
        )
      end

    case result do
      {:ok, v} when is_binary(v) -> {v, false}
      {:ok, v} -> {Compos.Scheme.Printer.print(v), false}
      {:error, msg} -> {"error: #{msg}", true}
    end
  catch
    :exit, _ -> {"error: tool dispatch timed out", true}
  end

  # JSON objects -> flat plists with {:sym, key} keys (house convention);
  # null -> #f (this Scheme has no nil). Also the (json-parse) primitive.
  def json_to_scheme(map) when is_map(map),
    do: Enum.flat_map(map, fn {k, v} -> [{:sym, k}, json_to_scheme(v)] end)

  def json_to_scheme(l) when is_list(l), do: Enum.map(l, &json_to_scheme/1)
  def json_to_scheme(nil), do: false
  def json_to_scheme(v), do: v

  @doc """
  One Scheme tool spec -> Anthropic tool JSON. Public because the MCP proxy
  surface (tool-specs-json primitive) reuses it to serve the same registry
  to external ACP agents.
  """
  # MCP-bridged tools carry their original JSON schema verbatim
  def tool_json([name, description, schema, _effects]) when is_binary(schema),
    do: %{name: plain(name), description: description, input_schema: Jason.decode!(schema)}

  def tool_json([name, description, params, _effects]),
    do: tool_json([name, description, params])

  def tool_json([name, description, schema]) when is_binary(schema),
    do: %{name: plain(name), description: description, input_schema: Jason.decode!(schema)}

  def tool_json([name, description, params]) do
    properties =
      Map.new(params, fn [p, type, pdesc | _] ->
        {plain(p), %{type: plain(type), description: pdesc}}
      end)

    required =
      for [p, _, _ | rest] <- params, {:sym, "optional"} not in rest, do: plain(p)

    %{
      name: plain(name),
      description: description,
      input_schema: %{type: "object", properties: properties, required: required}
    }
  end

  @doc "MCP annotations derived from one compos tool effect declaration."
  def tool_annotations([_name, _description, _params, effects]) do
    effects = Enum.map(List.wrap(effects), &plain/1)
    %{readOnlyHint: Enum.any?(effects, &(&1 in ["pure", "read"]))}
  end

  def tool_annotations([_name, _description, _params]), do: %{readOnlyHint: false}

  defp plain({:sym, s}), do: s
  defp plain(s) when is_binary(s), do: s

  defp chat_fun do
    Application.get_env(:compos_core, :llm_chat_fun, &default_chat/1)
  end

  # --- the req_llm wire ---------------------------------------------------------

  # one chat round: our Anthropic-shaped request -> req_llm -> back. Streams
  # when the caller passed :on_chunk; the response then carries "streamed"
  # so the loop doesn't re-emit the text.
  defp default_chat(%{messages: messages, system: system, tools: tools} = req) do
    with {:ok, plan} <- request_plan(req[:model] || model()) do
      spec = plan["spec"]
      ctx = messages |> to_req_context(system) |> cache_marks(plan)
      opts = req_opts(plan, tools)

      opts =
        if req[:reasoning_effort],
          do: Keyword.put(opts, :reasoning_effort, req.reasoning_effort),
          else: opts

      if req[:on_chunk] do
        # only the call that STARTS the stream retries: once a delta has
        # reached the renderer, a second attempt would print the reply twice
        http0 = System.monotonic_time(:millisecond)
        opened = with_retry(fn -> ReqLLM.stream_text(req_model_arg(plan["wire"]), ctx, opts) end)

        if slug = req[:slug] do
          :telemetry.execute(
            [:compos, :chat, :stage],
            %{duration: System.monotonic_time(:millisecond) - http0, queue: 0},
            %{slug: slug, stage: "http open", detail: spec}
          )
        end

        case opened do
          {:ok, sr} ->
            tee =
              Stream.map(sr.stream, fn chunk ->
                case chunk.type do
                  :content ->
                    if chunk.text not in [nil, ""], do: req.on_chunk.(chunk.text)

                  :thinking ->
                    if req[:on_thinking] && chunk.text, do: req.on_thinking.(chunk.text)

                  _ ->
                    :ok
                end

                chunk
              end)

            case ReqLLM.StreamResponse.to_response(%{sr | stream: tee}) do
              {:ok, resp} ->
                case dropped(resp) do
                  nil -> {:ok, Map.put(from_req_response(resp, plan), "streamed", true)}
                  why -> {:error, {:dropped, why, nil}}
                end

              {:error, e} ->
                {:error, {:dropped, stream_error(e), retry_after_ms(e)}}
            end

          {:error, e} ->
            {:error, err_msg(e)}
        end
      else
        case with_retry(fn ->
               with_deadline(fn -> ReqLLM.generate_text(req_model_arg(plan["wire"]), ctx, opts) end)
             end) do
          {:ok, resp} -> {:ok, from_req_response(resp, plan)}
          {:error, e} -> {:error, err_msg(e)}
        end
      end
    end
  end

  # Whether a failed call tries again, and after how long, is Scheme's
  # (llm-retry-delay in packages/llm-gate.scm). No answer is no retry.
  defp with_retry(fun, attempt \\ 1) do
    case fun.() do
      {:error, e} = err ->
        case retry_delay(e, attempt) do
          ms when is_integer(ms) ->
            Process.sleep(ms)
            with_retry(fun, attempt + 1)

          _ ->
            err
        end

      ok ->
        ok
    end
  end

  # Every model call shares ReqLLM.Finch, whose pools speak HTTP/2 over one
  # connection per host. A connection that dies without a close (sleep, a
  # network change) can wedge its pool: the request never errors, the
  # receive timeout inside the pool never fires, and every later call to
  # that host waits forever behind it. The deadline lives outside the pool,
  # so it fires anyway; it then restarts the pool, and the retry connects
  # afresh. It sits past the receive timeout, so a slow healthy reply
  # still lands.
  @deadline_ms 200_000

  defp with_deadline(fun) do
    timeout = Application.get_env(:compos_core, :llm_deadline_ms, @deadline_ms)
    task = Task.Supervisor.async_nolink(Compos.Core.TaskSupervisor, fun)

    case Task.yield(task, timeout) || Task.shutdown(task, :brutal_kill) do
      {:ok, result} ->
        result

      {:exit, reason} ->
        {:error, %{reason: {:exit, reason}}}

      nil ->
        reset_pool()
        {:error, %{reason: :deadline}}
    end
  end

  # drop every pooled connection: the restarted Finch connects on demand
  def reset_pool do
    Session.message("llm: no reply in time, resetting the model connection pool", "warning")

    with :ok <- Supervisor.terminate_child(ReqLLM.Supervisor, ReqLLM.Finch),
         {:ok, _} <- Supervisor.restart_child(ReqLLM.Supervisor, ReqLLM.Finch) do
      :ok
    else
      other -> other
    end
  end

  # A stream can end without an error and still not be a reply: the
  # provider said error or incomplete, or the connection closed before any
  # text, call or finish reason came. That is a failure, not an empty answer.
  defp dropped(resp) do
    reason = Map.get(resp, :finish_reason)

    empty? =
      (ReqLLM.Response.text(resp) || "") == "" and
        (ReqLLM.Response.tool_calls(resp) || []) == []

    cond do
      reason in [:error, :incomplete] -> "the stream ended with finish reason #{reason}"
      reason in [nil, :unknown] and empty? -> "the stream ended with no reply and no finish reason"
      true -> nil
    end
  end

  defp stream_error(%{status: s} = e) when is_integer(s), do: "status #{s}: #{err_msg(e)}"
  defp stream_error(e), do: err_msg(e)

  # the API's own retry-after, in milliseconds, when the error carries it
  defp retry_after_ms(%{headers: headers}) when is_list(headers) or is_map(headers) do
    Enum.find_value(headers, fn {k, v} ->
      if String.downcase(to_string(k)) == "retry-after", do: seconds_ms(v)
    end)
  end

  defp retry_after_ms(_), do: nil

  defp seconds_ms([v | _]), do: seconds_ms(v)

  defp seconds_ms(v) when is_binary(v) do
    case Integer.parse(String.trim(v)) do
      {s, _} when s >= 0 -> s * 1000
      _ -> nil
    end
  end

  defp seconds_ms(_), do: nil

  defp retry_delay(e, attempt) do
    base = Application.get_env(:compos_core, :llm_retry_base_ms, 500)

    case Session.call_named("llm-retry-delay", [attempt, error_facts(e), base], nil, 30_000, {:llm, self()}) do
      {:ok, ms} when is_integer(ms) -> ms
      _ -> nil
    end
  catch
    :exit, _ -> nil
  end

  # The failed call as Scheme reads it, (STATUS REASON): req_llm wraps a
  # provider error inside a request error, so the reason may be another
  # (STATUS REASON). An atom goes as a symbol, text as text.
  defp error_facts(%{} = e), do: [fact(Map.get(e, :status)), fact(Map.get(e, :reason))]
  defp error_facts(_), do: false

  defp fact(v) when is_integer(v) or is_binary(v), do: v
  defp fact(v) when is_atom(v), do: {:sym, Atom.to_string(v)}
  defp fact(%{} = v), do: error_facts(v)
  defp fact(_), do: false

  # What one call sends, and to whom, is Scheme's (llm-request-plan in
  # packages/llm-gate.scm): the provider spec, the shape req_llm speaks,
  # the key, the address and the prompt cache, in one lane call. A plan
  # with an error fails the call before it sends anything.
  defp request_plan(model) do
    case Session.call_named("llm-request-plan", [model], nil, 30_000, {:llm, self()}) do
      {:ok, plist} when is_list(plist) ->
        plan = for [{:sym, k}, v] <- Enum.chunk_every(plist, 2), into: %{}, do: {k, v}
        if is_binary(plan["error"]), do: {:error, plan["error"]}, else: {:ok, plan}

      other ->
        {:error, "no request plan for #{model}: #{inspect(other)}"}
    end
  end

  @doc """
  What to hand ReqLLM for SPEC: the string, or an inline model map.

  ReqLLM resolves a string spec through LLMDB. A model the catalog does not
  carry still works, but every request logs a paragraph telling us so. The
  inline map form is the documented way to say "this model is real, I know
  it is not in the catalog" — it skips the lookup and the warning.

  We only fall back to the map. A model the catalog knows keeps its string
  spec, so pricing, token counting and capability detection stay available.
  """
  def req_model_arg(spec) when is_binary(spec) do
    case Compos.Core.ModelCatalog.lookup(spec) do
      {:ok, _} -> spec
      _ -> inline_model(spec)
    end
  end

  def req_model_arg(spec), do: spec

  defp inline_model(spec) do
    case String.split(spec, ":", parts: 2) do
      [provider, id] ->
        # to_existing_atom: a provider req_llm supports already has its atom.
        # An unknown one would grow the atom table on every request, so that
        # spec stays a string and keeps its warning.
        try do
          %{provider: String.to_existing_atom(provider), id: id}
        rescue
          ArgumentError -> spec
        end

      _ ->
        spec
    end
  end

  # the plan's key, and its address when that is not the provider's own
  # cloud: no address leaves req_llm's own default in place
  defp req_opts(plan, tools) do
    spec = plan["spec"]

    base =
      [api_key: plan["key"], receive_timeout: 180_000, max_tokens: max_tokens(spec)] ++
        if(is_binary(plan["base-url"]), do: [base_url: plan["base-url"]], else: [])

    tools_opt =
      if tools == [], do: [], else: [tools: Enum.map(tools, &to_req_tool/1)]

    # cache breakpoints on tools, system, and the last message: chat resends
    # the whole transcript every turn and the tool loop resends it every
    # round — with the prefix cached, repeat input bills at the cache-read
    # rate (~10%) instead of full price. The TTL buys the gap between two
    # messages in one sitting: the default five minutes expires while the
    # user reads the reply, and the next turn pays the write again.
    cache_opt =
      if plan["cache"] == {:sym, "options"},
        do: [
          provider_options: [
            anthropic_prompt_cache: true,
            anthropic_cache_messages: true,
            anthropic_prompt_cache_ttl: plan["ttl"]
          ]
        ],
        else: []

    # test seam: e.g. [req_http_options: [plug: ...]] to capture the exact
    # request req_llm builds. Merged, not appended — duplicate keys in a
    # keyword list resolve first-wins, which would silently drop it.
    extra = Application.get_env(:compos_core, :llm_req_opts, [])

    Keyword.merge(base ++ tools_opt ++ cache_opt, extra, fn
      _k, a, b when is_list(a) and is_list(b) -> Keyword.merge(a, b)
      _k, _a, b -> b
    end)
  end

  # The model's own output limit, from the models.dev catalog. A flat 4096
  # truncated long replies on models that allow far more, and a length stop
  # reported itself as a clean end_turn — the reply just stopped.
  defp max_tokens(spec) do
    Application.get_env(:compos_core, :llm_max_tokens) || Compos.Core.ModelCatalog.max_tokens(spec) || 4096
  end

  # our tools never execute through req_llm (the loop dispatches into the
  # Scheme session itself) — the callback is a required-but-inert stub
  defp to_req_tool(%{name: name, description: description, input_schema: schema}) do
    {:ok, tool} =
      ReqLLM.Tool.new(
        name: name,
        description: description,
        parameter_schema: schema |> Jason.encode!() |> Jason.decode!(),
        callback: fn _args -> {:ok, ""} end
      )

    tool
  end

  # OpenRouter caches an Anthropic model at cache_control marks on the
  # content; it has no request option for it. Two breakpoints: the system
  # prompt, which Anthropic caches together with the tools in front of it,
  # and the newest message, so the transcript a tool round resends bills
  # at the cache-read rate. The TTL is the same one the direct lane asks.
  @doc false
  def cache_marks(%ReqLLM.Context{} = ctx, %{"cache" => {:sym, "marks"}, "ttl" => ttl}) do
    mark = %{type: "ephemeral", ttl: ttl}

    messages =
      ctx.messages
      |> mark_first(fn m -> m.role == :system end, mark)
      |> Enum.reverse()
      |> mark_first(fn m -> m.role != :system end, mark)
      |> Enum.reverse()

    %{ctx | messages: messages}
  end

  def cache_marks(ctx, _plan), do: ctx

  # Mark the last text part of the first message that PRED holds for.
  defp mark_first(messages, pred, mark) do
    {out, _} =
      Enum.map_reduce(messages, false, fn m, done? ->
        if not done? and pred.(m) do
          case mark_last_text(m, mark) do
            {:ok, marked} -> {marked, true}
            :none -> {m, false}
          end
        else
          {m, done?}
        end
      end)

    out
  end

  defp mark_last_text(%ReqLLM.Message{content: parts} = m, mark) when is_list(parts) do
    idx =
      parts
      |> Enum.with_index()
      |> Enum.filter(fn {p, _} -> p.type == :text and is_binary(p.text) and p.text != "" end)
      |> List.last()

    case idx do
      {part, i} ->
        meta = Map.put(part.metadata || %{}, :cache_control, mark)
        {:ok, %{m | content: List.replace_at(parts, i, %{part | metadata: meta})}}

      nil ->
        :none
    end
  end

  defp mark_last_text(_m, _mark), do: :none

  # Anthropic-shaped loop messages -> ReqLLM.Context
  defp to_req_context(messages, system) do
    sys = if system, do: [ReqLLM.Context.system(system)], else: []
    ReqLLM.Context.new(sys ++ Enum.flat_map(messages, &to_req_msg/1))
  end

  defp to_req_msg(%{role: "assistant", content: blocks}) when is_list(blocks) do
    text =
      blocks |> Enum.filter(&(&1["type"] == "text")) |> Enum.map_join("", &(&1["text"] || ""))

    calls =
      for %{"type" => "tool_use"} = b <- blocks do
        ReqLLM.ToolCall.new(b["id"], b["name"], Jason.encode!(b["input"] || %{}))
      end

    if calls == [],
      do: [ReqLLM.Context.assistant(text)],
      else: [ReqLLM.Context.assistant(text, tool_calls: calls)]
  end

  defp to_req_msg(%{role: "user", content: blocks}) when is_list(blocks) do
    Enum.map(blocks, fn
      %{type: "tool_result", tool_use_id: id, content: c} ->
        ReqLLM.Context.tool_result(id, to_string(c))

      %{"type" => "tool_result", "tool_use_id" => id, "content" => c} ->
        ReqLLM.Context.tool_result(id, to_string(c))

      %{type: "text", text: text} when is_binary(text) ->
        ReqLLM.Context.user(text)

      # a pasted attachment: base64 bytes with their media type
      %{type: "image", data: data, mime: mime} ->
        ReqLLM.Context.user([ReqLLM.Message.ContentPart.image(data, mime)])

      %{"type" => "text", "text" => text} when is_binary(text) ->
        ReqLLM.Context.user(text)

      other ->
        ReqLLM.Context.user(inspect(other))
    end)
  end

  defp to_req_msg(%{role: "user", content: text}), do: [ReqLLM.Context.user(text)]
  defp to_req_msg(%{role: "assistant", content: text}), do: [ReqLLM.Context.assistant(text)]

  # ReqLLM.Response -> the loop's Anthropic shape
  defp from_req_response(resp, plan) do
    text = ReqLLM.Response.text(resp) || ""
    calls = ReqLLM.Response.tool_calls(resp) || []

    blocks =
      if(text == "", do: [], else: [%{"type" => "text", "text" => text}]) ++
        for tc <- calls do
          %{
            "type" => "tool_use",
            "id" => tc.id,
            "name" => tc.function.name,
            "input" =>
              case Jason.decode(tc.function.arguments || "{}") do
                {:ok, m} when is_map(m) -> m
                _ -> %{}
              end
          }
        end

    %{
      "stop_reason" => stop_reason(resp, calls),
      "content" => blocks,
      "usage" => usage_strings(ReqLLM.Response.usage(resp), plan)
    }
  end

  # The provider's own finish reason, not a guess from the block list. A
  # reply cut off at the token limit used to arrive as "end_turn": the
  # transcript showed a sentence stopping mid-word and said nothing.
  defp stop_reason(resp, calls) do
    case Map.get(resp, :finish_reason) do
      :length -> "max_tokens"
      :content_filter -> "content_filter"
      _ when calls != [] -> "tool_use"
      _ -> "end_turn"
    end
  end

  # req_llm usage (atom keys) -> the ledger's Anthropic field names.
  #
  # Two usage shapes arrive here. Anthropic reports input_tokens WITHOUT
  # the cached tokens. OpenAI, and every provider that copies its shape,
  # reports them INSIDE input_tokens. A ledger that mixes the two cannot
  # state a cache hit rate: the editor read 47% where the true figure was
  # 92%, because the cached tokens sat in both terms of the fraction.
  #
  # So "input_tokens" means FRESH input on every lane, normalized here —
  # the one place that still knows which provider answered.
  #
  # 'total_cost rides along because req_llm already priced this request
  # against its own model database, from the provider's raw numbers. It
  # remains the accurate figure; the fallback in LLMUsage prices these
  # normalized counts, and now it agrees.
  @doc """
  req_llm usage + the request plan -> the ledger's field names, with
  `"input_tokens"` normalized to fresh input. Public because it is the
  seam the ledger's arithmetic depends on, and the `:llm_chat_fun` test
  stub bypasses the wire that calls it.
  """
  def usage_strings(usage, plan) when is_map(usage) do
    input = Map.get(usage, :input_tokens, 0)
    cached = Map.get(usage, :cached_tokens, 0)

    %{
      "input_tokens" => if(plan["cached-inside-input"] == true, do: max(input - cached, 0), else: input),
      "output_tokens" => Map.get(usage, :output_tokens, 0),
      "cache_read_input_tokens" => cached,
      "cache_creation_input_tokens" => Map.get(usage, :cache_creation_tokens, 0)
    }
    |> maybe_put("cost", numeric(Map.get(usage, :total_cost)))
  end

  def usage_strings(_, _), do: %{}

  defp numeric(n) when is_number(n), do: n
  defp numeric(_), do: nil

  defp err_msg(%{reason: :deadline}),
    do: "no reply from the model in #{div(@deadline_ms, 1000)}s; the connection pool was reset"

  defp err_msg(%{__exception__: true} = e), do: Exception.message(e)
  defp err_msg(other), do: inspect(other)

  @doc "Set the model for subsequent requests (scheme: set-llm-model!)."
  def set_model(model), do: :persistent_term.put(:compos_llm_model, model)

  def model do
    case :persistent_term.get(:compos_llm_model, nil) do
      nil -> Application.get_env(:compos_core, :llm_model, "claude-sonnet-5")
      m -> m
    end
  end

  # the plain one-shot completion (the (llm ...) primitive)
  defp default_request(prompt, requested_model) do
    with {:ok, plan} <- request_plan(requested_model) do
      opts = req_opts(plan, [])

      case with_retry(fn ->
             with_deadline(fn -> ReqLLM.generate_text(req_model_arg(plan["wire"]), prompt, opts) end)
           end) do
        {:ok, resp} ->
          usage = usage_strings(ReqLLM.Response.usage(resp), plan)

          report_usage(
            %{usage: usage, model: requested_model, backend: "llm", cost: usage["cost"]},
            :call
          )

          {:ok, ReqLLM.Response.text(resp) || ""}

        {:error, e} ->
          {:error, err_msg(e)}
      end
    end
  end
end
