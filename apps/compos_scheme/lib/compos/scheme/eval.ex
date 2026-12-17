defmodule Compos.Scheme.Eval do
  require Logger

  @moduledoc """
  Compiling evaluator. A form compiles once into tagged tuples, which `run`
  evaluates; proper tail calls come from the BEAM itself (all tail positions
  are direct recursive calls).

  Closures: `{:closure, {required, optional, rest}, {tag, compiled, source},
  env}` — the body keeps its source for `function-source`. TAG is
  `:lcode` when the body's locals need no store frame (see code/4), else
  `:code`; ENV is a frame ref, or `{:lex, vars, ref}` for a closure made
  inside a lexical body. Param
  lists use elisp-style `&optional` / `&rest` markers, or R7RS `(a . rest)`;
  missing optionals bind `#f`, `&rest` binds a (possibly empty) list.
  Builtins: `{:builtin, name, fun}` where fun is `(args -> value)` or
            `(args, store -> {value, store})` for store-aware primitives.
  """

  import Bitwise

  alias Compos.Scheme.Env

  defmodule Error do
    defexception [:message]
  end

  # --- runaway recursion ------------------------------------------------------
  # Emacs stops a function that calls itself with no base case through
  # `max-lisp-eval-depth`. Without a bound here, such a function grew the
  # heap until `max_heap_size` killed the process: seconds of work, several
  # hundred megabytes of RSS on a daemon meant to run for weeks, and an
  # error that named the heap instead of the recursion.
  #
  # The BEAM's own stack is the measure. One nested Scheme call costs six
  # words of it, and a TAIL call costs nothing: a 1,000,000-iteration tail
  # loop leaves the stack at 134 words, because every tail position in this
  # evaluator is a direct recursive call. So reading the process stack counts
  # real nesting, and never charges a loop for iterating.
  #
  # Reading it on every application would pay a BIF per call, so a counter in
  # the process dictionary samples: one read every 1024 applications bounds
  # the overshoot at 1024 frames and costs about 2% of an application.
  @words_per_frame 6
  @stack_floor_words 140
  @sample_mask 0x3FF
  @default_depth 100_000
  @applies :compos_scheme_applies
  @call_gate :compos_scheme_call_gate
  @call_trust :compos_scheme_call_trust

  @doc """
  The nesting a Scheme program may reach before `Error` stops it.

  `config :compos_scheme, max_recursion_depth: 0` turns the bound off.
  """
  def max_recursion_depth,
    do: Application.get_env(:compos_scheme, :max_recursion_depth, @default_depth)

  defp stack_limit_words do
    case max_recursion_depth() do
      depth when is_integer(depth) and depth > 0 ->
        @stack_floor_words + depth * @words_per_frame

      _ ->
        nil
    end
  end

  # Called before a closure body runs, from the one place nesting deepens.
  # It must stay a separate statement: the body's evaluation is a tail call,
  # and wrapping it would cost the evaluator its proper tail calls.
  @doc false
  def count_nesting!(body) do
    # the BIFs, not Process: this runs on every call
    n =
      case :erlang.get(@applies) do
        :undefined -> 1
        n -> n + 1
      end

    :erlang.put(@applies, n)

    if band(n, @sample_mask) == 0, do: check_nesting!(body)

    :ok
  end

  defp check_nesting!(body) do
    limit = stack_limit_words()
    {:stack_size, words} = Process.info(self(), :stack_size)

    if limit && words > limit do
      Process.put(@applies, 0)

      # Error, not a type of its own: every path that reports a Scheme error
      # already rescues it, so the echo area says this instead of the lane
      # reporting a dead job.
      raise Error,
        message:
          "recursion is too deep: more than #{max_recursion_depth()} nested calls in " <>
            source_hint(body) <>
            " — a tail call costs no nesting here, so this is a function that " <>
            "calls itself with no base case"
    end

    :ok
  end

  # The closure that recursed has no name of its own, so name it by the
  # first line of its body. That is what identifies it in a source file.
  defp source_hint([form | _]) do
    text = Compos.Scheme.Printer.print(form)

    if String.length(text) > 120, do: String.slice(text, 0, 120) <> "...", else: text
  end

  defp source_hint({:at, _, _, _, _, _, _} = at), do: source_hint(Compos.Scheme.Native.source(at))
  defp source_hint(_), do: "a closure with an empty body"

  @doc "Evaluate one form. Returns {value, store}."
  def eval(form, env, store), do: run(compile(form, :dyn), env, store)

  @doc "The source forms of a closure body."
  def source({:code, _compiled, source}), do: source
  def source({:lcode, _compiled, source}), do: source
  def source({:lcode, _compiled, source, _names}), do: source
  # a native closure from a file keeps where its source is, not the source
  def source({:ncode, _fun, {:at, _, _, _, _, _, _} = at}), do: Compos.Scheme.Native.source(at)
  def source({:ncode, _fun, source}), do: source
  def source(body), do: body

  # --- compile ----------------------------------------------------------------
  # The walker this replaces matched each form against every special-form
  # head, by string, each time the form ran, so a loop body paid the match
  # on every step. Now a form compiles once, when it is evaluated at top
  # level or when the lambda around it compiles, and a closure keeps its
  # compiled body. The tuples are data, not funs: a hot reload of this
  # module leaves every closure in the store valid.
  #
  # The special forms are the walker's, shape for shape: a form whose shape
  # no special form takes is an application, as before. A form that a
  # special form refuses compiles to a :fail node that raises the error
  # when it runs, so a bad form in a branch never taken never raises.
  defp compile(form, sc \\ :dyn) do
    comp(form, sc)
  rescue
    e -> {:fail, e, __STACKTRACE__}
  end

  # SC is the scope a form compiles in: :dyn, where every name is looked up
  # through the store's frames, or a map of the names a lexical closure
  # binds (see code/2), where a name is a local or a free name at once.
  defp comp({:sym, _} = sym, :dyn), do: sym
  defp comp({:sym, name}, sc) when is_map_key(sc, name), do: {:lvar, :erlang.map_get(name, sc)}
  defp comp({:sym, name}, _sc), do: {:gvar, name}
  defp comp(x, _sc) when is_number(x) or is_binary(x) or is_boolean(x), do: x
  defp comp([{:sym, "quote"}, form], _sc), do: {:quote, form}
  defp comp([{:sym, "if"}, c, t], sc), do: {:if, compile(c, sc), compile(t, sc), {:quote, :void}}
  defp comp([{:sym, "if"}, c, t, e], sc), do: {:if, compile(c, sc), compile(t, sc), compile(e, sc)}
  defp comp([{:sym, "define"}, {:sym, name}, value], sc), do: {:define, name, compile(value, sc)}

  # (define (f a b) body...) sugar
  defp comp([{:sym, "define"}, [{:sym, name} | params] | body], sc),
    do: {:define, name, compile([{:sym, "lambda"}, params | body], sc)}

  defp comp([{:sym, "lambda"}, params | body], sc) do
    params = param_names!(params)

    case code(params, body, sc) do
      # a lambda in a lexical body names the locals it reads: see captured/2
      {:lcode, _, _, _} = code when is_map(sc) -> {:lambda, params, code, captured(code, sc)}
      {:lcode, _, _, _} = code -> native(params, code, {:lambda, params, code}, :lambda)
      code -> {:lambda, params, code}
    end
  end

  # a lexical closure never assigns its own locals: those stay in frames
  defp comp([{:sym, "set!"}, {:sym, name}, _], sc) when is_map_key(sc, name), do: throw(:dynamic)
  defp comp([{:sym, "set!"}, {:sym, name}, value], :dyn), do: {:set, name, compile(value)}
  defp comp([{:sym, "set!"}, {:sym, name}, value], sc), do: {:gset, name, compile(value, sc)}
  defp comp([{:sym, "begin"} | body], sc), do: {:begin, seq(body, sc)}

  # named let: (let loop ((i 0)) ... (loop (+ i 1))) — tail-recursive iteration
  defp comp([{:sym, "let"}, {:sym, name}, bindings | body], sc) do
    {names, forms} = bindings(bindings)
    params = {names, [], nil}
    inits = seq(forms, sc)
    code = code(params, body, sc, name)
    plain = {:named_let, name, params, inits, code}

    case code do
      {:lcode, _, _, _} when sc == :dyn -> native(params, code, plain, {:named_let, inits})
      _ -> plain
    end
  end

  defp comp([{:sym, "let"}, bindings | body], :dyn) do
    {names, forms} = bindings(bindings)
    {:let, names, seq(forms), seq(body)}
  end

  defp comp([{:sym, "let"}, bindings | body], sc) do
    {names, forms} = bindings(bindings)
    inner = extend(sc, names)
    {:llet, slots(inner, names), seq(forms, sc), seq(body, inner)}
  end

  # let*: each binding sees the previous ones — a fresh frame per binding
  defp comp([{:sym, "let*"}, bindings | body], :dyn) do
    {names, forms} = bindings(bindings)
    {:let_star, Enum.zip(names, seq(forms)), seq(body)}
  end

  defp comp([{:sym, "let*"}, bindings | body], sc) do
    {names, forms} = bindings(bindings)

    {pairs, sc} =
      Enum.zip(names, forms)
      |> Enum.map_reduce(sc, fn {name, form}, sc ->
        inner = extend(sc, [name])
        {{slots(inner, name), compile(form, sc)}, inner}
      end)

    {:llet_star, pairs, seq(body, sc)}
  end

  defp comp([{:sym, "and"} | args], sc), do: {:and, seq(args, sc)}
  defp comp([{:sym, "or"} | args], sc), do: {:or, seq(args, sc)}
  defp comp([{:sym, "cond"} | clauses], sc), do: {:cond, Enum.map(clauses, &clause(&1, sc))}
  defp comp([{:sym, "when"}, test | body], sc), do: {:when, compile(test, sc), seq(body, sc)}
  defp comp([{:sym, "unless"}, test | body], sc), do: {:unless, compile(test, sc), seq(body, sc)}
  defp comp([{:sym, "quasiquote"}, template], sc), do: qq(template, 1, sc)

  defp comp([{:sym, "unquote"}, _], _sc),
    do: raise(Error, message: "unquote (,) is outside a quasiquote (`)")

  defp comp([{:sym, "unquote-splicing"}, _], _sc),
    do: raise(Error, message: "unquote-splicing (,@) is outside a quasiquote (`)")

  defp comp([op | args], sc), do: {:call, compile(op, sc), seq(args, sc), call_name(op)}
  defp comp(other, _sc), do: raise(Error, message: "cannot evaluate: #{inspect(other)}")

  # --- quasiquote ---------------------------------------------------------------
  # `T is T as written, except that each ,E is the value of E and each ,@E
  # puts the elements of the list E in its place. The compile expands T into
  # calls to cons and append, so the run loop and Native need no node of
  # their own. A part of T with no comma in it stays one quoted constant.
  # DEPTH counts the backquotes around a form: a comma inside a nested
  # backquote belongs to the inner one, as in R7RS.
  defp qq([{:sym, "unquote"}, expr], 1, sc), do: compile(expr, sc)
  defp qq([{:sym, "unquote"}, expr] = form, depth, sc), do: qq_tag(form, expr, depth - 1, sc)
  defp qq([{:sym, "quasiquote"}, expr] = form, depth, sc), do: qq_tag(form, expr, depth + 1, sc)

  defp qq([{:sym, "unquote-splicing"}, _], 1, _sc),
    do: raise(Error, message: "unquote-splicing (,@) must be an element of a list")

  defp qq([{:sym, "unquote-splicing"}, expr] = form, depth, sc), do: qq_tag(form, expr, depth - 1, sc)

  defp qq([[{:sym, "unquote-splicing"}, expr] | tail], 1, sc),
    do: qq_call("append", [compile(expr, sc), qq(tail, 1, sc)], sc)

  defp qq([head | tail] = form, depth, sc) do
    case {qq(head, depth, sc), qq(tail, depth, sc)} do
      {{:quote, _}, {:quote, _}} -> {:quote, form}
      {head, tail} -> qq_call("cons", [head, tail], sc)
    end
  end

  defp qq(form, _depth, _sc), do: {:quote, form}

  # (TAG EXPR) one backquote level in or out: the tag stays as data
  defp qq_tag([tag, _] = form, expr, depth, sc) do
    case qq(expr, depth, sc) do
      {:quote, _} -> {:quote, form}
      inner -> qq_call("cons", [{:quote, tag}, qq_call("cons", [inner, {:quote, []}], sc)], sc)
    end
  end

  # the global NAME, also in a body that binds a local of that name
  defp qq_call(name, args, :dyn), do: {:call, {:sym, name}, args, name}
  defp qq_call(name, args, _sc), do: {:call, {:gvar, name}, args, name}

  defp clause([{:sym, "else"} | body], sc), do: {:else, seq(body, sc)}
  defp clause([test | body], sc), do: {compile(test, sc), seq(body, sc)}
  # the walker refused a clause only when cond reached it
  defp clause(other, _sc), do: {:fail, %Error{message: "bad cond clause: #{inspect(other)}"}, []}

  # The slots of SC that the compiled body reads. A lexical closure keeps
  # its locals by value, so a closure that kept every visible local kept
  # the accumulator of the loop that made it: each closure in a list held
  # the list before it. The term then doubled in size with each element
  # for every walk, copy, and send: 34 closures froze a key for 30 seconds.
  defp captured({:lcode, body, _source, _slots}, sc) do
    outer = Map.new(sc, fn {_name, slot} -> {slot, true} end)
    for {slot, true} <- lvars(body, %{}), is_map_key(outer, slot), do: slot
  end

  defp lvars({:lvar, slot}, acc), do: Map.put(acc, slot, true)
  defp lvars({:quote, _form}, acc), do: acc
  defp lvars({:fail, _error, _stack}, acc), do: acc
  # the third element is the source of the body: it holds no compiled node
  defp lvars({:lcode, body, _source, _slots}, acc), do: lvars(body, acc)
  defp lvars(node, acc) when is_tuple(node), do: node |> Tuple.to_list() |> lvars(acc)
  defp lvars([head | tail], acc), do: lvars(tail, lvars(head, acc))
  defp lvars(_leaf, acc), do: acc

  defp bindings(bindings), do: Enum.unzip(Enum.map(bindings, fn [{:sym, n}, form] -> {n, form} end))
  defp seq(forms, sc \\ :dyn), do: Enum.map(forms, &compile(&1, sc))
  # a local is read by its slot, an integer the compile gives each name
  # it binds: a new name takes the next one, a shadowing name keeps its own.
  # A map lookup costs ~19 ns with a string key; atoms were as fast as
  # integers but never leave the atom table, and every name agents eval
  # would fill it. Globals stay strings.
  defp extend(sc, names),
    do: Enum.reduce(names, sc, &if(is_map_key(&2, &1), do: &2, else: Map.put(&2, &1, map_size(&2))))

  defp slots(_sc, nil), do: nil
  defp slots(sc, names) when is_list(names), do: Enum.map(names, &:erlang.map_get(&1, sc))
  defp slots(sc, name), do: :erlang.map_get(name, sc)

  # A body that defines nothing and assigns none of the locals it sees
  # never changes a local once bound, so a closure may keep its locals by
  # value: they live in a map passed down the evaluation, {:lex, vars,
  # parent_ref}, a lambda inside captures that map, and each name is known
  # to be a local or a free name when the body compiles. SELF names a named
  # let, which binds itself at each call instead of in a store frame. Every
  # other body keeps store frames, which closures capture and set! shares;
  # inside a lexical body the refusal goes up to the outermost one.
  defp code({req, opt, rest}, body, sc, self \\ nil) do
    if defines?(body), do: throw(:dynamic)
    names = req ++ opt ++ if(rest, do: [rest], else: [])
    names = if self, do: [self | names], else: names
    inner = extend(if(sc == :dyn, do: %{}, else: sc), names)
    {:lcode, seq(body, inner), body, {slots(inner, req), slots(inner, opt), slots(inner, rest), slots(inner, self)}}
  catch
    :dynamic when sc == :dyn -> {:code, seq(body), body}
  end

  defp defines?([{:sym, "quote"} | _]), do: false
  defp defines?([{:sym, "define"} | _]), do: true
  defp defines?(list) when is_list(list), do: any_defines?(list)
  defp defines?(_), do: false

  defp any_defines?([form | rest]), do: defines?(form) or any_defines?(rest)
  defp any_defines?([]), do: false
  defp any_defines?(_improper), do: true

  defp call_name({:sym, name}), do: name
  defp call_name(_), do: "(lambda)"

  # A top-level lexical lambda lowers to BEAM code when Native is on. Inside
  # a batch (compile_forms/1) it queues, and resolve/2 puts the compiled
  # node in its place once the whole batch is one module.
  defp native(params, code, plain, kind) do
    alias Compos.Scheme.Native

    cond do
      # a batch queues whatever the mode: source/1 replays a compile in one
      Native.batching?() ->
        {:pending, Native.enqueue(params, code), plain, kind}

      not Native.enabled?() ->
        plain

      true ->
        case Native.compile(params, code) do
          {:ok, made} -> native_node(kind, made)
          :error -> plain
        end
    end
  end

  defp native_node(:lambda, made), do: {:nlambda, made}
  defp native_node({:named_let, inits}, made), do: {:nnamed_let, inits, made}

  @doc """
  Compile FORMS for run_compiled/3, every top-level lambda in them lowered
  into one native module when Native is on: a file pays the BEAM compiler's
  per-module cost once. Forms compile before any runs, which is sound
  because compiling reads no binding: there are no macros.
  """
  def compile_forms(forms) do
    if Compos.Scheme.Native.enabled?() and not Compos.Scheme.Native.batching?() do
      {nodes, table} = Compos.Scheme.Native.batch(fn -> Enum.map(forms, &compile/1) end)
      resolve(nodes, table)
    else
      Enum.map(forms, &compile/1)
    end
  end

  @doc """
  Compile the text SRC of FILE for run_compiled/3, as compile_forms/1 does.
  A native lambda then keeps the lines of its form in FILE instead of its
  source, and `source/1` reads them again on demand. FILE nil keeps the source.
  """
  def compile_source(src, nil), do: compile_forms(Compos.Scheme.Reader.read_all(src))

  def compile_source(src, file) do
    alias Compos.Scheme.{Native, Reader}

    if Native.enabled?() and not Native.batching?() do
      triples = Reader.read_all_lines(src)

      {nodes, table} =
        Native.batch(fn ->
          Enum.map(triples, fn {form, first, last} -> Native.at(file, first, last, fn -> compile(form) end) end)
        end)

      resolve(nodes, table)
    else
      compile_forms(Reader.read_all(src))
    end
  end

  @doc "Run one node from compile_forms/1. Returns {value, store}."
  def run_compiled(node, env, store), do: run(node, env, store)

  # put the batch's compiled lambdas, or their interpreted nodes, in place
  defp resolve({:pending, i, plain, kind}, table) do
    case table do
      %{^i => made} -> native_node(resolve(kind, table), made)
      _ -> resolve(plain, table)
    end
  end

  # source forms and quoted data hold no compiled node
  defp resolve({:quote, _} = node, _table), do: node
  defp resolve({:lcode, body, source, slots}, table), do: {:lcode, resolve(body, table), source, slots}
  defp resolve({:code, body, source}, table), do: {:code, resolve(body, table), source}
  defp resolve({:fail, _, _} = node, _table), do: node
  defp resolve(node, table) when is_tuple(node), do: node |> Tuple.to_list() |> resolve(table) |> List.to_tuple()
  defp resolve([head | tail], table), do: [resolve(head, table) | resolve(tail, table)]
  defp resolve(leaf, _table), do: leaf

  # --- run --------------------------------------------------------------------

  defp run({:sym, name}, env, store), do: {gated(Env.lookup(store, env, name), name), store}
  defp run({:lvar, name}, {:lex, vars, _ref}, store), do: {:erlang.map_get(name, vars), store}
  defp run({:gvar, name}, {:lex, _vars, ref}, store), do: {gated(Env.lookup(store, ref, name), name), store}

  defp run({:gset, name, value}, {:lex, _vars, ref} = env, store) do
    {val, store} = run(value, env, store)
    {:void, Env.set!(store, ref, name, val)}
  end

  defp run({:llet, names, inits, body}, {:lex, vars, ref} = env, store) do
    {vals, store} = run_args(inits, env, store, [])
    vars = Enum.zip(names, vals) |> Enum.reduce(vars, fn {n, v}, vars -> Map.put(vars, n, v) end)
    run_seq(body, {:lex, vars, ref}, store)
  end

  defp run({:llet_star, pairs, body}, env, store) do
    {env, store} =
      Enum.reduce(pairs, {env, store}, fn {name, form}, {{:lex, vars, ref} = env, store} ->
        {val, store} = run(form, env, store)
        {{:lex, Map.put(vars, name, val), ref}, store}
      end)

    run_seq(body, env, store)
  end

  defp run({:call, op, arg_forms, name}, env, store) do
    {f, store} = run(op, env, store)
    {args, store} = run_args(arg_forms, env, store, [])
    call_native(f, args, store, name)
  end

  defp run({:nlambda, made}, env, store),
    do: {Compos.Scheme.Native.make(made, env, Env.root?(store, env)), store}

  defp run({:nnamed_let, inits, mod}, env, store) do
    {vals, store} = run_args(inits, env, store, [])
    apply_fn(Compos.Scheme.Native.make(mod, env, Env.root?(store, env)), vals, store)
  end

  defp run({:if, c, t, e}, env, store) do
    case run(c, env, store) do
      {false, store} -> run(e, env, store)
      {_, store} -> run(t, env, store)
    end
  end

  defp run({:quote, form}, _env, store), do: {form, store}
  defp run({:lambda, params, code}, env, store), do: {{:closure, params, code, env}, store}

  # KEEP is the locals the body reads (see captured/2): the closure takes those
  defp run({:lambda, params, code, keep}, {:lex, vars, ref}, store),
    do: {{:closure, params, code, {:lex, Map.take(vars, keep), ref}}, store}

  defp run({:lambda, params, code, _keep}, env, store), do: {{:closure, params, code, env}, store}

  defp run({:define, name, value}, env, store) do
    {val, store} = run(value, env, store)
    {:void, Env.define(store, env, name, val)}
  end

  defp run({:set, name, value}, env, store) do
    {val, store} = run(value, env, store)
    {:void, Env.set!(store, env, name, val)}
  end

  defp run({:begin, body}, env, store), do: run_seq(body, env, store)

  defp run({:named_let, _name, params, inits, {:lcode, _, _, _} = code}, env, store) do
    {vals, store} = run_args(inits, env, store, [])
    apply_fn({:closure, params, code, env}, vals, store)
  end

  defp run({:named_let, name, params, inits, code}, env, store) do
    {vals, store} = run_args(inits, env, store, [])
    {frame, store} = Env.new_frame(store, env)
    closure = {:closure, params, code, frame}
    apply_fn(closure, vals, Env.define(store, frame, name, closure))
  end

  defp run({:let, names, inits, body}, env, store) do
    {vals, store} = run_args(inits, env, store, [])
    {frame, store} = Env.new_frame(store, env, Map.new(Enum.zip(names, vals)))
    run_seq(body, frame, store)
  end

  defp run({:let_star, bindings, body}, env, store) do
    {frame, store} =
      Enum.reduce(bindings, {env, store}, fn {name, form}, {env, store} ->
        {val, store} = run(form, env, store)
        Env.new_frame(store, env, %{name => val})
      end)

    run_seq(body, frame, store)
  end

  defp run({:and, forms}, env, store), do: run_and(forms, env, store)
  defp run({:or, forms}, env, store), do: run_or(forms, env, store)
  defp run({:cond, clauses}, env, store), do: run_cond(clauses, env, store)

  defp run({:when, test, body}, env, store) do
    case run(test, env, store) do
      {false, store} -> {:void, store}
      {_, store} -> run_seq(body, env, store)
    end
  end

  defp run({:unless, test, body}, env, store) do
    case run(test, env, store) do
      {false, store} -> run_seq(body, env, store)
      {_, store} -> {:void, store}
    end
  end

  defp run({:fail, e, stacktrace}, _env, _store), do: reraise(e, stacktrace)

  # a number, a string or a boolean evaluates to itself
  defp run(value, _env, store), do: {value, store}

  # an armed profiler times the call under the name it was called by;
  # disarmed, this is one persistent_term read and the tail call stays
  defp profiled_apply(f, args, store, name) do
    case Compos.Scheme.Profile.table() do
      nil -> apply_fn(f, args, store)
      table -> Compos.Scheme.Profile.call(table, name, fn -> apply_fn(f, args, store) end)
    end
  end

  @doc false
  # call the global NAME: gvar and call_native in one, with one read of the gate
  def call_global(store, ref, name, args) do
    f = Env.lookup(store, ref, name)

    case :erlang.get(@call_gate) do
      :undefined -> profiled_apply(f, args, store, name)
      _ -> call_native(gated(f, name), args, store, name)
    end
  end

  @doc false
  # call_native for a caller that does not count its own nesting
  def call_counted(f, args, store, name) do
    count_nesting!([{:sym, name}])
    call_native(f, args, store, name)
  end

  @doc false
  # one application by NAME, under the call gate and the profiler; native code calls it
  def call_native(f, args, store, name) do
    # a call the agent's permission was given for runs its insides unchecked
    case :erlang.get(@call_gate) do
      {_refuse, trust} when is_map_key(trust, name) ->
        trusted(fn -> profiled_apply(f, args, store, name) end)

      _ ->
        profiled_apply(f, args, store, name)
    end
  end

  # --- the call gate -----------------------------------------------------------
  #
  # An agent's eval runs under a gate (with-call-gate): REFUSE maps each name
  # that needs the user's permission to the refusal it raises, and TRUST holds
  # the names whose calls the user approved. Looking up a refused name raises,
  # so a function passed as a value, reached through apply or eval, or held
  # in a variable cannot pass. Inside a trusted call the lookups are the
  # trusted function's own work and pass. Unarmed, this is one Process.get.

  @doc "The gate value for REFUSE, a list of (NAME MESSAGE), and TRUST, a list of names; nil when REFUSE is empty."
  def call_gate([], _trust), do: nil

  def call_gate(refuse, trust) do
    refuse = Map.new(refuse, fn [n, m | _] -> {to_string(n), to_string(m)} end)
    # native code runs an inlined builtin without the gate: refusing one
    # would hold only in interpreted code, so the gate never names them
    refuse = Map.reject(refuse, fn {n, _} -> Env.inlined_name?(n) end)
    {refuse, Map.new(trust, fn n -> {to_string(n), true} end)}
  end

  @doc "Run FUN with the call gate GATE armed in this process, restoring the old gate after."
  def with_call_gate(gate, fun) do
    prev = Process.get(@call_gate)
    prev_trust = Process.get(@call_trust)
    if gate, do: Process.put(@call_gate, gate), else: Process.delete(@call_gate)
    Process.delete(@call_trust)

    try do
      fun.()
    after
      if prev, do: Process.put(@call_gate, prev), else: Process.delete(@call_gate)
      if prev_trust, do: Process.put(@call_trust, prev_trust), else: Process.delete(@call_trust)
    end
  end

  @doc "The call gate armed in this process, or nil."
  def current_call_gate, do: Process.get(@call_gate)

  @doc false
  # a free name, read by native code
  def gvar(store, ref, name), do: gated(Env.lookup(store, ref, name), name)

  defp gated(value, name) do
    case :erlang.get(@call_gate) do
      :undefined ->
        value

      {refuse, _trust} ->
        case refuse do
          %{^name => message} ->
            if Process.get(@call_trust, 0) > 0, do: value, else: raise(Error, message: message)

          _ ->
            value
        end
    end
  end

  defp trusted(fun) do
    n = Process.get(@call_trust, 0)
    Process.put(@call_trust, n + 1)

    try do
      fun.()
    after
      Process.put(@call_trust, n)
    end
  end

  @doc "Apply a Scheme callable to already-evaluated args."
  def apply_fn({:interposed, original, wrapper}, args, store) do
    apply_fn(wrapper, [original, args], store)
  end

  # a native closure binds its arguments and counts its nesting itself
  def apply_fn({:closure, _params, {:ncode, fun, _source}, _env}, args, store), do: fun.(args, store)

  def apply_fn({:closure, {req, opt, rest}, {:code, body, source}, closure_env}, args, store) do
    count_nesting!(source)
    vars = bind_params!(req, opt, rest, args)
    {frame, store} = Env.new_frame(store, closure_env, vars)
    run_seq(body, frame, store)
  end

  # slice 1's closure, kept for a live daemon that hot-loads this module
  def apply_fn({:closure, {req, opt, rest}, {:lcode, body, source}, env}, args, store) do
    count_nesting!(source)
    run_seq(body, lex(env, bind_params!(req, opt, rest, args)), store)
  end

  def apply_fn({:closure, _params, {:lcode, body, source, {req, opt, rest, self}}, env} = f, args, store) do
    count_nesting!(source)
    vars = bind_params!(req, opt, rest, args)
    vars = if self == nil or is_map_key(vars, self), do: vars, else: Map.put(vars, self, f)
    run_seq(body, lex(env, vars), store)
  end

  # A closure made before the compiler, which a live daemon still holds
  # after it hot-loaded this module, has a source body: compile per call.
  def apply_fn({:closure, params, body, env}, args, store) when is_list(body),
    do: apply_fn({:closure, params, code(params, body, :dyn), env}, args, store)

  # A builtin fed bad arguments must surface as a Scheme error, not a raw
  # Elixir exception: raw exceptions crash the hosting GenServer (the whole
  # editor Session died to a (string-prefix? s #f) once) — Error is caught
  # by the usual error paths instead.
  # The core builtins are pure value functions: none of them can store a
  # closure into Elixir state, so an argument cannot escape through them.
  # The flush covers the eval result and the shared-tier writes. Without
  # this exemption every (car es) over a large list rescans the whole
  # tail, and a catalog walk turns quadratic.
  @non_retaining Compos.Scheme.Builtins.all() |> Map.new(fn {name, _} -> {name, true} end)

  def apply_fn({:builtin, name, fun}, args, store) when is_function(fun, 1) do
    # a closure handed to a host primitive escapes Scheme (command tables,
    # hooks, buffer locals): publish its frames before the host can call it
    store = promote_primitive_args(name, args, store)
    {builtin_apply(name, fun, args), store}
  end

  def apply_fn({:builtin, name, fun}, args, store) when is_function(fun, 2) do
    store = promote_primitive_args(name, args, store)
    builtin_apply(name, fun, args, store)
  end

  def apply_fn(other, _args, _store) do
    raise Error, message: "not a function: #{inspect(other)}"
  end

  defp promote_primitive_args(name, args, store) do
    if is_map_key(@non_retaining, name) do
      store
    else
      if guard = Process.get(:compos_scheme_host_guard), do: guard.(name, args)
      Env.promote(store, args)
    end
  end

  defp builtin_apply(name, fun, args) do
    fun.(args)
  rescue
    e -> builtin_error(name, e, __STACKTRACE__)
  end

  defp builtin_apply(name, fun, args, store) do
    fun.(args, store)
  rescue
    e -> builtin_error(name, e, __STACKTRACE__)
  end

  defp builtin_error(_name, %Error{} = e, stacktrace), do: reraise(e, stacktrace)

  defp builtin_error(name, %kind{} = e, stacktrace)
       when kind in [ArgumentError, FunctionClauseError, MatchError, CaseClauseError, ArithmeticError, KeyError],
       do: reraise(Error, [message: "#{name}: #{Exception.message(e)}"], stacktrace)

  # Any other exception is a fault in the daemon, not in the caller's
  # code. The text names the primitive and says so, and the caller can
  # take another path. The log line reaches the error feed, and
  # self-healing files the fault.
  defp builtin_error(name, e, stacktrace) do
    text = "#{name}: daemon fault (#{inspect(e.__struct__)}): #{Exception.message(e)}"
    Logger.error(text)
    reraise Error, [message: text], stacktrace
  end

  # --- helpers ---------------------------------------------------------------

  defp lex({:lex, outer, ref}, vars), do: {:lex, Map.merge(outer, vars), ref}
  defp lex(ref, vars), do: {:lex, vars, ref}

  defp run_args([], _env, store, acc), do: {Enum.reverse(acc), store}

  defp run_args([form | rest], env, store, acc) do
    {val, store} = run(form, env, store)
    run_args(rest, env, store, [val | acc])
  end

  # last form is in tail position
  defp run_seq([form], env, store), do: run(form, env, store)

  defp run_seq([form | rest], env, store) do
    {_val, store} = run(form, env, store)
    run_seq(rest, env, store)
  end

  defp run_seq([], _env, store), do: {:void, store}

  defp run_cond([], _env, store), do: {:void, store}
  defp run_cond([{:else, body} | _rest], env, store), do: run_seq(body, env, store)
  defp run_cond([{:fail, e, st} | _rest], _env, _store), do: reraise(e, st)

  defp run_cond([{test, body} | rest], env, store) do
    case run(test, env, store) do
      {false, store} -> run_cond(rest, env, store)
      {val, store} when body == [] -> {val, store}
      {_, store} -> run_seq(body, env, store)
    end
  end

  defp run_and([], _env, store), do: {true, store}
  defp run_and([last], env, store), do: run(last, env, store)

  defp run_and([form | rest], env, store) do
    case run(form, env, store) do
      {false, store} -> {false, store}
      {_, store} -> run_and(rest, env, store)
    end
  end

  defp run_or([], _env, store), do: {false, store}
  defp run_or([last], env, store), do: run(last, env, store)

  defp run_or([form | rest], env, store) do
    case run(form, env, store) do
      {false, store} -> run_or(rest, env, store)
      found -> found
    end
  end

  defp param_names!(params) do
    params
    |> dotted_params()
    |> Enum.map(fn
      {:sym, name} -> name
      other -> raise Error, message: "bad parameter: #{inspect(other)}"
    end)
    |> parse_params!([], :req)
  end

  # R7RS rest formals: (a b . r) and a bare symbol r are (a b &rest r)
  # and (&rest r); the reader gives them as an improper list and a symbol
  defp dotted_params({:sym, _} = rest), do: [{:sym, "&rest"}, rest]
  defp dotted_params([p | more]), do: [p | dotted_params(more)]
  defp dotted_params(params), do: params

  # flat elisp-style param list -> {required, optional, rest-name-or-nil}
  defp parse_params!([], req, :req), do: {Enum.reverse(req), [], nil}

  defp parse_params!(["&optional" | more], req, :req) do
    {opt, rest} = parse_optionals!(more, [])
    {Enum.reverse(req), opt, rest}
  end

  defp parse_params!(["&rest" | more], req, :req),
    do: {Enum.reverse(req), [], rest_name!(more)}

  defp parse_params!([name | more], req, :req), do: parse_params!(more, [name | req], :req)

  defp parse_optionals!([], opt), do: {Enum.reverse(opt), nil}
  defp parse_optionals!(["&rest" | more], opt), do: {Enum.reverse(opt), rest_name!(more)}

  defp parse_optionals!(["&optional" | _], _),
    do: raise(Error, message: "&optional appears twice in parameter list")

  defp parse_optionals!([name | more], opt), do: parse_optionals!(more, [name | opt])

  defp rest_name!([name]) when name not in ["&optional", "&rest"], do: name

  defp rest_name!(other),
    do: raise(Error, message: "&rest takes exactly one name, got: #{inspect(other)}")

  # required parameters only, the common case: one walk binds them
  defp bind_params!(req, [], nil, args), do: bind_required(req, args, %{}, req, args)

  defp bind_params!(req, opt, rest, args) do
    nreq = length(req)
    nargs = length(args)
    max = if rest, do: nil, else: nreq + length(opt)

    cond do
      nargs < nreq ->
        raise Error, message: "arity mismatch: expected at least #{nreq}, got #{nargs}"

      max != nil and nargs > max ->
        raise Error, message: "arity mismatch: expected at most #{max}, got #{nargs}"

      true ->
        {req_args, more} = Enum.split(args, nreq)
        {opt_args, rest_args} = Enum.split(more, length(opt))
        opt_vals = opt_args ++ List.duplicate(false, length(opt) - length(opt_args))

        vars = Map.new(Enum.zip(req, req_args) ++ Enum.zip(opt, opt_vals))
        if rest, do: Map.put(vars, rest, rest_args), else: vars
    end
  end

  defp bind_required([name | names], [arg | args], vars, req, all),
    do: bind_required(names, args, Map.put(vars, name, arg), req, all)

  defp bind_required([], [], vars, _req, _all), do: vars

  defp bind_required(_, _, _, req, all),
    do: raise(Error, message: "arity mismatch: expected #{length(req)}, got #{length(all)}")
end
