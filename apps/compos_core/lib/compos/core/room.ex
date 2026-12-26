defmodule Compos.Core.Room do
  @moduledoc """
  An agent's room (docs/PERMISSIONS.md §2, Level 0 item 2): a private,
  writable frame over the shared root environment.

  Code an agent evaluates runs in its room. It reads the whole editor
  through the room, and calls library functions, which do their usual work
  on the shared editor. What the agent's own code binds stays in the room:

    * `define` and `set!`, by scope: the room is the global frame of the
      agent's code (`Compos.Scheme.Env.new_room/3`);
    * bindings by name (`set-symbol-value!`, `unbind-global!`,
      `function-interpose!`), and `eval` and `load`: the room holds its own
      versions of these primitives, which act on the room;
    * hooks, keymaps, registry tables and advice: the room holds copies of
      the library functions that keep them, closed over the room, so their
      `set!` copies the table into the room;
    * commands: a room command runs from the room's `run-command` only, and
      the catalog takes no entry from a room.

  The library's own versions, which an agent can still reach through another
  function, refuse a function that comes from a room (`guard!/3`).

  A room belongs to the host-held principal, so one agent never enters
  another's. The user, the system and `:nobody` have none. A file on the
  editor's own source paths loads into the root as it always did, whoever
  asks: writing such a file is its own permission. The permission policy
  reads the root (`symbol-value`, `boundp` in library code), so a name an
  agent defines never answers for the gate.
  """

  alias Compos.Core.{Door, Principal, Roots}
  alias Compos.Scheme.{Env, Eval, Prim}

  @forced :compos_scheme_room
  @trusted :compos_scheme_room_trusted

  # library functions a room holds its own copy of: the ones that write the
  # hook, registry, keymap and advice tables, and the ones that read them
  @copied ~w(
    registry--entries registry--set! registry-register! registry-lookup registry-forget!
    registry-list registry-names command-label! command-label
    hook--global hook--set-global! hook--local hook--set-local! hook--forget-buffer! hook--fn
    hook--keyed hook--reload-replace hook-keys hook-functions add-hook! remove-hook! after-init
    run-hooks run-hook-with-args run-hook-with-args-until-success run-hook-with-args-until-failure
    keymap--entry keymap--changed! keymap--put! keymap--index keymap--bindings keymap--update!
    keymap--chain keymap--facts keymap--fact keymap--fact! keymap--ladder keymap-lookup
    keymap-unset! keymap-parent! keymap-parent keymap-bindings keymap-names
    keymap--buffer-renamed! keymap--forget-buffer!
    define-key global-set-key global-unset-key use-local-map! buffer-local-map clear-local-map!
    local-set-key local-set-key* local-unset-key* local-remap! local-remap*!
    buffer-minor-maps! buffer-minor-maps global-minor-maps! global-minor-maps
    buffer-at-point-map! buffer-at-point-map
    advice--function! advice--find advice--replace! advice--dispatch advice--enabled-set!
    advice-add! advice-enable! advice-disable! advice-remove! advice-list advice-enabled?
    defun--param-sig defun--signature defun--decl-get defun--register!
  )

  # shared side effects a room's copies must not have: the keys the browser
  # hands over, and the catalog, whose stamps eval-scheme-read trusts
  @silent ~w(cmd-keys--touched! cmd-keys-publish! catalog-register! catalog-forget! catalog-meta!
             public! command-public!)

  # library functions that evaluate what they are given
  @entered ~w(load require)

  @doc "The library functions a room holds a copy of."
  def copied, do: @copied

  ## whose room

  @doc """
  The global frame for code evaluated in this process: the room of the agent
  it acts for, or GLOBAL.
  """
  def env(global, store) do
    cond do
      Process.get(@trusted) -> global
      ref = Process.get(@forced) -> ref
      true -> of(Principal.current(), global, store) || global
    end
  end

  defp of({:agent, slug}, global, store), do: frame(slug, global, store)
  defp of(_principal, _global, _store), do: nil

  @doc "The ref of SLUG's room over GLOBAL, made on first use."
  def frame(slug, global, store) do
    Roots.put({:scheme_room_used, slug}, System.monotonic_time(:second))

    case held(slug, store) do
      nil -> make(slug, global, store)
      ref -> ref
    end
  end

  # the room of a Session that restarted is gone with its environment table
  defp held(slug, store) do
    case Roots.get({:scheme_room, slug}) do
      {:closure, _, _, ref} -> if Env.room?(store, ref), do: ref
      _ -> nil
    end
  end

  # Two calls of one agent can arrive together: the lock makes one room.
  defp make(slug, global, store) do
    :global.trans({{__MODULE__, slug}, self()}, fn ->
      case held(slug, store) do
        nil ->
          ref = Env.new_room(store, global, slug)
          furnish(ref, global, store)
          # the root the frame GC sees: a closure with no body over the room
          Roots.put({:scheme_room, slug}, {:closure, {[], [], nil}, [], ref})
          ref

        ref ->
          ref
      end
    end, [node()])
  end

  @doc "The rooms there are, as [{slug, ref}]."
  def all, do: for({{:scheme_room, slug}, {:closure, _, _, ref}} <- Roots.all(), do: {slug, ref})

  @doc "Forget SLUG's room. The frame GC takes it once no closure holds it."
  def drop(slug) do
    Roots.drop({:scheme_room, slug})
    Roots.drop({:scheme_room_used, slug})
  end

  @idle_s 3_600

  @doc "Drop the rooms of agents that are not running and made no call for an hour."
  def sweep do
    now = System.monotonic_time(:second)

    for {slug, _ref} <- all(),
        Registry.lookup(Compos.Core.AgentRegistry, slug) == [],
        now - (Roots.get({:scheme_room_used, slug}) || now) > @idle_s,
        do: drop(slug)

    :ok
  end

  ## loading the editor's own files

  @doc "Run FUN, which loads the file PATH: in the root when PATH is the editor's own source."
  def loading(path, fun) do
    if source?(path), do: flagged(@trusted, true, fun), else: fun.()
  end

  @doc "Whether PATH is source the editor itself loads: bundled, project, or the user's config."
  def source?(path) do
    path = Compos.Core.Session.canonical(path)
    config = Compos.Core.Session.canonical(Compos.Core.config_dir())
    priv = Compos.Core.Session.canonical(Application.app_dir(:compos_core, "priv"))
    project = Compos.Core.project_dir()

    trees =
      [priv, Path.join(config, "packages")] ++
        if(project, do: [Compos.Core.Session.canonical(Path.join(project, "scheme"))], else: [])

    Path.dirname(path) == config or Enum.any?(trees, &String.starts_with?(path, &1 <> "/"))
  end

  defp flagged(key, value, fun) do
    prev = Process.put(key, value)

    try do
      fun.()
    after
      if prev, do: Process.put(key, prev), else: Process.delete(key)
    end
  end

  # REF's code evaluates in REF even when another principal calls it, or a
  # load of the editor's own source does
  defp within(ref, fun), do: flagged(@forced, ref, fn -> flagged(@trusted, nil, fun) end)

  ## the guard on the shared side

  @doc """
  Refuse to put VALUE in the shared editor as WHAT when it is a function from
  a room: the editor would run an agent's code as its own.
  """
  def guard!(store, value, what) do
    if callable?(value) do
      case Env.room_of(store, value) do
        {:ok, slug} ->
          raise Eval.Error,
            message:
              "#{what}: this function was made by agent #{slug} and stays in that agent's room; " <>
                "put it in a source file to change the editor"

        nil ->
          :ok
      end
    end

    :ok
  end

  @doc """
  Refuse a shared binding NAME = VALUE by name when it puts a room's function
  there, or when an agent would put plain data over a function.
  """
  def guard_binding!(store, global, name, value) do
    guard!(store, value, name)

    if not callable?(value) and match?({:agent, _}, Principal.current()) and
         Process.get(@trusted) != true and
         match?({:ok, f} when is_tuple(f), Env.fetch(store, global, name)) and
         callable?(elem(Env.fetch(store, global, name), 1)) do
      raise Eval.Error, message: "#{name} is a function of the editor: an agent does not replace it"
    end

    :ok
  end

  defp callable?({:closure, _, _, _}), do: true
  defp callable?({:builtin, _, _}), do: true
  defp callable?({:interposed, _, _}), do: true
  defp callable?(_), do: false

  ## what a room holds from the start

  defp furnish(ref, global, store) do
    for {name, fun} <- Door.arm(builtins(ref, global)),
        do: Env.define(store, ref, name, {:builtin, name, fun})

    for name <- @copied, do: Env.define(store, ref, name, copy(name, ref, global, store))
    :ok
  end

  # the function's source, closed over the room; one with no source to copy
  # refuses, so a room never falls through to the shared table
  defp copy(name, ref, global, store) do
    case Env.fetch(store, global, name) do
      {:ok, {:interposed, original, _wrapper}} -> copy_closure(name, original, ref, store)
      {:ok, value} -> copy_closure(name, value, ref, store)
      :error -> refusal(name)
    end
  end

  defp copy_closure(name, {:closure, {req, opt, rest}, body, _env}, ref, store) do
    case Eval.source(body) do
      forms when is_list(forms) and forms != [] ->
        names =
          req ++ if(opt == [], do: [], else: ["&optional" | opt]) ++ if(rest, do: ["&rest", rest], else: [])

        {closure, _store} = Eval.eval([{:sym, "lambda"}, Enum.map(names, &{:sym, &1}) | forms], ref, store)
        closure

      _ ->
        refusal(name)
    end
  end

  defp copy_closure(name, _value, _ref, _store), do: refusal(name)

  defp refusal(name) do
    {:builtin, name,
     fn _args -> raise Eval.Error, message: "#{name} is not available to an agent's own code" end}
  end

  @commands "*room-commands*"

  # Every fun here names its room, so a closure of the agent keeps to it in
  # whatever process, and for whatever principal, it runs.
  defp builtins(ref, global) do
    run_source = fn src, store ->
      within(ref, fn ->
        src
        |> Eval.compile_source(nil)
        |> Enum.reduce({:void, store}, fn node, {_v, store} -> Eval.run_compiled(node, ref, store) end)
      end)
    end

    own = %{
      "eval" => fn [form], store -> within(ref, fn -> Eval.eval(form, ref, store) end) end,
      "eval-string" => fn [src], store -> run_source.(src, store) end,
      "eval-string-safe" => fn [src], store ->
        try do
          {val, store2} = run_source.(src, store)
          {[{:sym, "ok"}, val], store2}
        rescue
          e -> {[{:sym, "error"}, Exception.message(e)], store}
        catch
          :exit, reason -> {[{:sym, "error"}, "exit: #{inspect(reason)}"], store}
        end
      end,
      "eval-region" => fn [buffer, s, e], store ->
        run_source.(buffer |> Compos.Core.Buffer.text() |> binary_part(s, e - s), store)
      end,
      "eval-buffer" => fn [buffer], store -> run_source.(Compos.Core.Buffer.text(buffer), store) end,
      "symbol-value" => fn [{:sym, name}], store -> {Env.lookup(store, ref, name), store} end,
      "boundp" => fn [{:sym, name}], store -> {match?({:ok, _}, Env.fetch(store, ref, name)), store} end,
      "global-names" => fn [], store ->
        {Enum.uniq(Env.frame_names(store, ref) ++ Env.frame_names(store, global)) |> Enum.sort(), store}
      end,
      "set-symbol-value!" => fn [{:sym, name}, val], store -> {val, Env.define(store, ref, name, val)} end,
      "unbind-global!" => fn [{:sym, name}], store -> {:void, Env.unbind(store, ref, name)} end,
      "function-interpose!" => fn [{:sym, name}, wrapper], store ->
        {:void, Env.interpose(store, ref, name, wrapper)}
      end,
      # a room's own table takes a room's function
      "room-guard" => fn [value, _what] -> value end,
      "define-command" => fn [name | args], store ->
        name = command_name(name)
        fun = Enum.find(args, &callable?/1) || raise(Eval.Error, message: "define-command: #{name} has no function")
        store = put_command(store, ref, name, fun)

        case Env.fetch(store, ref, name) do
          {:ok, _} -> {name, store}
          :error -> {name, Env.define(store, ref, name, fun)}
        end
      end,
      "undefine-command" => fn [name], store ->
        name = command_name(name)
        rows = Enum.reject(commands(store, ref), &match?([^name, _], &1))
        {name, Env.define(store, ref, @commands, rows)}
      end,
      "run-command" => fn [name | rest] = args, store ->
        case Enum.find(commands(store, ref), &match?([n, _] when n == name, &1)) do
          [_, fun] -> Eval.apply_fn(fun, rest, store)
          nil -> Eval.apply_fn(Env.lookup(store, global, "run-command"), args, store)
        end
      end
    }

    silent = Map.new(@silent, fn name -> {name, fn _args -> false end} end)

    entered =
      Map.new(@entered, fn name ->
        {name, fn args, store -> within(ref, fn -> Eval.apply_fn(Env.lookup(store, global, name), args, store) end) end}
      end)

    own |> Map.merge(silent) |> Map.merge(entered)
  end

  defp commands(store, ref) do
    case Env.fetch(store, ref, @commands) do
      {:ok, rows} when is_list(rows) -> rows
      _ -> []
    end
  end

  defp put_command(store, ref, name, fun) do
    rows = Enum.reject(commands(store, ref), &match?([^name, _], &1))
    Env.define(store, ref, @commands, [[name, fun] | rows])
  end

  defp command_name({:sym, s}), do: s
  defp command_name(s) when is_binary(s), do: s

  @doc """
  Put live funs back in every room after a code reload: FRESH is the host's
  primitive map, NAME => fun. A room's own primitives come from this module,
  and an alias of any other takes the fun the loaded module has now.
  """
  def rebind(global, store, fresh) do
    for {_slug, ref} <- all(), Env.room?(store, ref) do
      own = Door.arm(builtins(ref, global))

      for name <- Env.frame_names(store, ref),
          {:ok, {:builtin, prim, _old}} <- [Env.fetch(store, ref, name)],
          fun = own[prim] || fresh[prim],
          do: Env.define(store, ref, name, {:builtin, prim, fun})
    end

    # the walk cached what it read, in a process that evaluates nothing
    Env.forget_cached_reads()
    :ok
  end

  ## Scheme

  @doc "The room primitives, in the shared root."
  def primitives(global) do
    %{
      {"room-guard",
       "(room-guard VALUE WHAT) — VALUE, or an error naming WHAT when VALUE is a function from an agent's room: a shared table must not hold one."} =>
        fn [value, what], store ->
          guard!(store, value, Compos.Core.Prims.s(what))
          {value, store}
        end,
      {"room-names",
       "(room-names [SLUG]) — the names agent SLUG's own code has bound in its room, sorted; the calling agent's by default. () when it has no room."} =>
        fn args, store ->
          slug =
            case {args, Principal.current()} do
              {[slug | _], _} when is_binary(slug) -> slug
              {_, {:agent, slug}} -> slug
              _ -> nil
            end

          case slug && held(slug, store) do
            nil ->
              {[], store}

            ref ->
              start = MapSet.new(@copied ++ Map.keys(builtins(ref, global)))
              {store |> Env.frame_names(ref) |> Enum.reject(&(&1 in start)) |> Enum.sort(), store}
          end
        end
    }
  end

  @doc "The room primitives' docs."
  def docs, do: Prim.docs(primitives(nil))
end
