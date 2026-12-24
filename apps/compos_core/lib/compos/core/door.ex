defmodule Compos.Core.Door do
  @moduledoc """
  Level 0's primitive doors (docs/PERMISSIONS.md §2, Level 0 item 3).

  Every Elixir primitive with power carries its authoritative effect here:
  a base level (`:pure`, `:read`, `:write`, `:destroy`) and risk modifiers
  (`:external`, `:execute`, `:spend`, `:display`, `:secret`, `:host_code`).
  Scheme's `effects!` stamps stay for the static surface (eval-scheme-read,
  apropos, card previews); this table is the one a decision trusts.

  A name the table does not list takes its effect from its spelling: a
  name ending in `!` writes, any other reads. The power a name hides
  without a `!` (shell, network, eval, spend) is listed explicitly, and
  door_test.exs fails when a primitive looks powerful and is not.

  `arm/1` wraps each primitive above a plain read, so it passes `pass/2`
  before it runs, however it was reached: a plain call, `apply`, `map`,
  `eval` of a built name, or a closure. The door asks
  `Compos.Core.Decide.decide/3` with the caller's host-held principal
  (`Compos.Core.Principal`) and records the verdict in
  `Compos.Core.Door.Audit`. The user's own calls take the fast path and
  leave no row.

  Step 3 observes: no door refuses yet, so today's lane verdicts stand
  unchanged. Grants (step 5) turn the recorded verdicts into refusals.
  """

  alias Compos.Core.{Decide, Principal}
  alias Compos.Core.Door.Audit
  alias Compos.Scheme.{Env, Eval}

  # {level, modifiers} => names. A name appears once (door_test.exs).
  @classes [
    {{:write, [:execute]},
     ~w(shell-command->string %shell-command->string-builtin start-process! local-start-process!
        start-terminal! local-start-terminal! process-send! process-restart! exec-path-from-shell!
        release-install-binary! ts-install-grammar! daemon-restart! daemon-provision-workspace!)},
    {{:write, [:execute, :external]}, ~w(remote-sh ssh-command peer-eval)},
    {{:write, [:execute, :host_code]},
     ~w(eval eval-string eval-string-safe eval-buffer eval-region load builtin-load reload-files!
        refresh-primitives! function-interpose! set-symbol-value! unbind-global! define-command
        define-command--raw undefine-command undefine-command--raw model-rules-install!
        llm-catalog-install!)},
    # the human hand and what decides what asks: the user's alone (HumanHand)
    {{:write, [:host_code]},
     ~w(agent-permission-respond! agent-question-respond! agent-permission-fn!
        agent-permission-deadline! agent-set-mode! llm-session-permission-fn! llm-session-set-mode!)},
    {{:read, [:external]}, ~w(remote-read remote-list-dir)},
    {{:write, [:external]},
     ~w(http-request raw-http-request smtp-send-raw! endpoint-send! endpoint-ask endpoint-start!
        mcp-tool-call mcp--connect mcp-connect! browser-call browser-call-sync browser-serve!
        navigate-url! rex-call rex-connect! rex-block-open! remote-write db-query db-connect!
        db-with-transaction web-server-start! smtp-server-start!)},
    {{:read, [:external, :spend]}, ~w(llm embedding-search)},
    {{:write, [:external, :spend]},
     ~w(llm-session-open! llm-session-send! agent-start! agent-prompt! agent-steer!
        embedding-sync! embedding-warm!)},
    {{:destroy, []},
     ~w(delete-file! local-delete-file! trash-file! local-trash-file! buffer-kill! buffer-kill-raw!
        agent-kill! llm-session-close! process-kill! vm-process-kill! event-log-forget!
        buffer-store-sweep-graveyard! buffer-store-sweep-redundant-history! messages-clear!
        telemetry-clear! embedding-cache-clear!)},
    {{:write, [:secret]}, ~w(write-private-file! raw-write-private-file!)},
    {{:read, [:secret]}, ~w(getenv)},
    {{:write, [:display]},
     ~w(select-window! raw-select-window! switch-to-buffer! window-set-buffer! raw-window-set-buffer!
        window-switch-buffer! raw-window-switch-buffer! other-window! split-window!
        builtin-split-window! split-root! delete-window-id! builtin-delete-window-id! make-frame!
        delete-frame! raw-delete-frame! select-frame! client-push! client-select! client-slide!
        window-arrange! window--set-stack!)},
    # reads whose names look like more
    {{:read, []}, ~w(alist-delete ts-installed-grammars mcp-tool-specs)},
    {{:write, []},
     ~w(buffer-create raw-buffer-create newline git-stage-file git-stage-patch run-command
        key-run-command dispatch-keys)}
  ]

  @table (for {effect, names} <- @classes, name <- names, into: %{}, do: {name, effect})

  @doc "The listed classes, as `[{{level, mods}, names}]`: the tests read them."
  def classes, do: @classes

  @doc "The authoritative effect of primitive NAME: `{level, modifiers}`."
  def effect(name) when is_binary(name) do
    case @table do
      %{^name => effect} -> effect
      _ -> if String.ends_with?(name, "!"), do: {:write, []}, else: {:read, []}
    end
  end

  @doc "Whether NAME is listed, rather than read off its spelling."
  def listed?(name), do: is_map_key(@table, name)

  @doc "Whether a call to NAME passes the door: anything above a plain read."
  def armed?(name) do
    case effect(name) do
      {level, _} when level in [:write, :destroy] -> true
      {_, mods} -> Enum.any?(mods, &(&1 != :display))
    end
  end

  @doc "The effect as Scheme shows it: (\"write\" \"execute\" ...), the level first."
  def effect_text({level, mods}), do: Enum.map([level | mods], &effect_word/1)

  defp effect_word(:host_code), do: "host-code"
  defp effect_word(a), do: Atom.to_string(a)

  @doc "PRIMS, a NAME => fun map, with every armed primitive wrapped in the door."
  def arm(prims) when is_map(prims) do
    Map.new(prims, fn {name, fun} ->
      if armed?(name), do: {name, wrap(name, fun)}, else: {name, fun}
    end)
  end

  defp wrap(name, fun) when is_function(fun, 1) do
    fn args ->
      pass(name, args)
      fun.(args)
    end
  end

  defp wrap(name, fun) when is_function(fun, 2) do
    fn args, store ->
      pass(name, args)
      fun.(args, store)
    end
  end

  defp wrap(_name, fun), do: fun

  @doc """
  The door: decide a call of primitive NAME with ARGS for the caller's
  principal, and record it. Answers `:ok`. The user's calls are not
  recorded; nothing is refused while the door observes.
  """
  def pass(name, args) do
    case Principal.current() do
      :user ->
        :ok

      principal ->
        effect = effect(name)
        action = %{kind: :primitive, primitive: name, effect: effect, target: target(args)}
        decision = Decide.decide(principal, action, [])

        Audit.record!(%{
          principal: principal,
          lane: "door",
          chat: chat_of(principal),
          primitive: name,
          effect: effect,
          target: action.target,
          args_hash: args_hash(args),
          marks: [],
          verdict: decision.verdict,
          raw: decision.raw,
          reason: decision.reason,
          source: decision.source
        })

        :ok
    end
  rescue
    # the door must never break the call it watches
    _ -> :ok
  end

  @doc "The first text argument, clipped: the path, URL, command or recipient a call names."
  def target(args) when is_list(args) do
    case Enum.find(args, &is_binary/1) do
      nil -> nil
      s -> String.slice(s, 0, 200)
    end
  end

  def target(_), do: nil

  @doc "The hash of a call's exact arguments."
  def args_hash(args) do
    :crypto.hash(:sha256, :erlang.term_to_binary(args)) |> Base.encode16(case: :lower) |> binary_part(0, 16)
  end

  defp chat_of({:agent, slug}), do: slug
  defp chat_of(_), do: nil

  ## Scheme

  @doc "The door's primitives. GLOBAL is the global frame the lane policies live in."
  def primitives(global) do
    %{
      {"primitive-effect",
       "(primitive-effect NAME) — the authoritative effect of an Elixir primitive, as (LEVEL MODIFIER ...): (\"write\" \"execute\"), (\"read\"). Compos.Core.Door holds it; no Scheme call changes it."} =>
        fn [name] -> effect_text(effect(Compos.Core.Prims.s(name))) end,
      {"permissions-decide",
       "(permissions-decide LANE CHAT TITLE KIND RAW [MARKS]) — the one decision for a lane call (acp, llm, chat, mcp, call): (VERDICT REASON SOURCE ID), recorded in the audit log. The lane's policy answers it: permit--why, or mcp-proxy--why for mcp."} =>
        fn [lane, chat, title, kind, raw | rest], store ->
          marks = List.first(rest) || []
          lane_decide(global, store, lane, chat, title, kind, raw, marks, true)
        end,
      {"permissions--explain",
       "(permissions--explain ID-OR-ACTION) — (VERDICT REASON SOURCE MARKS) of the recorded verdict ID; an ACTION (LANE CHAT TITLE KIND RAW) or (primitive NAME) is decided afresh and not recorded. #f for an unknown ID."} =>
        fn [what], store -> explain(global, store, what) end,
      {"permissions--trace",
       "(permissions--trace CHAT LIMIT) — the newest recorded verdicts, as plists, for CHAT (a slug or chat buffer name; #f for every chat)."} =>
        fn [chat, limit] ->
          chat = if is_binary(chat), do: chat, else: nil
          limit = if is_integer(limit), do: limit, else: 50
          Audit.recent(chat, limit) |> Enum.map(&Audit.to_plist/1)
        end,
      {"permissions--stamp-check",
       "(permissions--stamp-check NAMES STAMPS) — for each function in NAMES, what its body reaches that a read cannot cover: the Elixir primitives that write, destroy, run, go out, spend or touch host code, and the stamped functions whose stamp says so. STAMPS is ((NAME EFFECT ...) ...): a stamped callee is taken at its stamp, an unstamped one is walked. Answers ((NAME (PRIMITIVE ...) (CALLEE ...)) ...) for the names that reach any. Quoted data is not a call."} =>
        fn [names, stamps], store -> {stamp_check(global, store, names, stamps), store} end
    }
  end

  ## The stamp check: what a Scheme function's `effects!` stamp hides

  # Compositional: a stamped callee is taken at its stamp, because the check
  # holds it to that stamp in its own row; only unstamped helpers are walked.
  # The memo holds an empty reach for a name while its body is walked, so a
  # cycle ends.
  defp stamp_check(global, store, names, stamps) do
    stamps = Map.new(stamps, fn [n | fx] -> {Compos.Core.Prims.s(n), Enum.map(fx, &Compos.Core.Prims.s/1)} end)

    {rows, _memo} =
      Enum.reduce(names, {[], %{}}, fn n, {acc, memo} ->
        n = Compos.Core.Prims.s(n)

        {{prims, callees}, memo} =
          case Env.fetch(store, global, n) do
            {:ok, v} -> body_reach(global, store, v, stamps, memo)
            :error -> {{MapSet.new(), MapSet.new()}, memo}
          end

        if MapSet.size(prims) == 0 and MapSet.size(callees) == 0,
          do: {acc, memo},
          else: {[[n, Enum.sort(MapSet.to_list(prims)), Enum.sort(MapSet.to_list(callees))] | acc], memo}
      end)

    Enum.reverse(rows)
  end

  @empty {MapSet.new(), MapSet.new()}

  # what one name reaches when a checked body names it
  defp name_reach(global, store, name, stamps, memo) do
    case memo do
      %{^name => r} ->
        {r, memo}

      _ ->
        memo = Map.put(memo, name, @empty)

        {r, memo} =
          case Env.fetch(store, global, name) do
            # a primitive is what the door's table says, whatever its stamp
            {:ok, {:builtin, _, _} = v} ->
              value_reach(global, store, v, stamps, memo)

            {:ok, v} ->
              cond do
                not callable?(v) -> {@empty, memo}
                is_map_key(stamps, name) -> {stamped_reach(name, stamps[name]), memo}
                true -> value_reach(global, store, v, stamps, memo)
              end

            :error ->
              {@empty, memo}
          end

        {r, Map.put(memo, name, r)}
    end
  end

  # a stamped callee is taken at its stamp: its own row holds it to it
  defp stamped_reach(name, fx),
    do: if(hard_words?(fx), do: {MapSet.new(), MapSet.new([name])}, else: @empty)

  # a variable that holds data is read, never called
  defp callable?({:closure, _, _, _}), do: true
  defp callable?({:interposed, _, _}), do: true
  defp callable?({:builtin, _, _}), do: true
  defp callable?(_), do: false

  defp value_reach(_global, _store, {:builtin, prim, _fun}, _stamps, memo),
    do: {if(hard?(effect(prim)), do: {MapSet.new([prim]), MapSet.new()}, else: @empty), memo}

  defp value_reach(global, store, {:interposed, original, _wrapper}, stamps, memo),
    do: value_reach(global, store, original, stamps, memo)

  defp value_reach(global, store, {:closure, _, _, _} = v, stamps, memo),
    do: body_reach(global, store, v, stamps, memo)

  defp value_reach(_global, _store, _value, _stamps, memo), do: {@empty, memo}

  defp body_reach(global, store, {:interposed, original, _wrapper}, stamps, memo),
    do: body_reach(global, store, original, stamps, memo)

  defp body_reach(global, store, {:closure, _params, body, _env}, stamps, memo) do
    body
    |> Eval.source()
    |> symbols(MapSet.new())
    |> Enum.reduce({@empty, memo}, fn sym, {{ps, cs}, memo} ->
      {{p, c}, memo} = name_reach(global, store, sym, stamps, memo)
      {{MapSet.union(ps, p), MapSet.union(cs, c)}, memo}
    end)
  end

  defp body_reach(global, store, v, stamps, memo), do: value_reach(global, store, v, stamps, memo)

  # what a read stamp cannot cover: a write, a destroy, or running, going
  # out, spending or host code. A secret or display read is still a read.
  defp hard?({level, mods}),
    do: level in [:write, :destroy] or Enum.any?(mods, &(&1 in [:execute, :external, :spend, :host_code]))

  defp hard_words?(fx),
    do: Enum.any?(fx, &(&1 in ["write", "destroy", "execute", "external", "spend", "host-code"]))

  defp symbols([{:sym, "quote"}, _datum], acc), do: acc
  defp symbols({:sym, s}, acc), do: MapSet.put(acc, s)
  defp symbols([h | t], acc), do: symbols(t, symbols(h, acc))
  defp symbols(_, acc), do: acc

  @doc "The door's primitive docs."
  def docs, do: Compos.Scheme.Prim.docs(primitives(nil))

  # the policy each lane's call is put to: Scheme, in the root frame
  defp policy_name("mcp"), do: "mcp-proxy--why"
  defp policy_name(_), do: "permit--why"

  defp lane_decide(global, store, lane, chat, title, kind, raw, marks, record?) do
    lane = Compos.Core.Prims.s(lane)
    principal = Principal.current()
    name = policy_name(lane)
    # the policy runs as Scheme in this process; its store comes back here
    key = {__MODULE__, :store, make_ref()}
    Process.put(key, store)

    policy = fn ->
      s = Process.get(key)

      fun =
        case Env.fetch(s, global, name) do
          {:ok, f} -> f
          :error -> raise Eval.Error, message: "no permission policy: " <> name
        end

      {val, s2} = Eval.apply_fn(fun, [chat, title, kind, raw], s)
      Process.put(key, s2)
      val
    end

    action = %{
      kind: :lane,
      lane: lane,
      chat: text(chat),
      title: text(title),
      kind_of: text(kind),
      raw: text(raw),
      policy: policy
    }

    decision =
      try do
        Decide.decide(principal, action, marks)
      rescue
        e ->
          Process.delete(key)
          reraise e, __STACKTRACE__
      end

    store = Process.delete(key) || store

    id =
      if record? do
        Audit.record!(%{
          principal: principal,
          lane: lane,
          chat: action.chat,
          primitive: action.title,
          effect: nil,
          target: action.kind_of,
          args_hash: args_hash([action.title, action.kind_of, action.raw]),
          marks: marks,
          verdict: decision.verdict,
          raw: decision.raw,
          reason: decision.reason,
          source: decision.source
        })
      else
        false
      end

    {[Audit.verdict_sym(decision.raw), decision.reason, decision.source, id], store}
  end

  defp explain(_global, store, id) when is_integer(id) do
    case Audit.get(id) do
      nil -> {false, store}
      e -> {[Audit.verdict_sym(e.raw), e.reason, e.source, e.marks], store}
    end
  end

  defp explain(_global, store, [{:sym, "primitive"}, name]) do
    name = Compos.Core.Prims.s(name)
    e = effect(name)
    d = Decide.decide(Principal.current(), %{kind: :primitive, primitive: name, effect: e, target: nil}, [])
    {[Audit.verdict_sym(d.verdict), d.reason, d.source, []], store}
  end

  defp explain(global, store, [lane, chat, title, kind, raw | rest]) do
    {[v, reason, source, _id], store} =
      lane_decide(global, store, lane, chat, title, kind, raw, List.first(rest) || [], false)

    {[v, reason, source, List.first(rest) || []], store}
  end

  defp explain(_global, store, _), do: {false, store}

  defp text(nil), do: nil
  defp text(false), do: nil
  defp text({:sym, s}), do: s
  defp text(s) when is_binary(s), do: s
  defp text(other), do: inspect(other)
end
