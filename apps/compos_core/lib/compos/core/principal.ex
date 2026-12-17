defmodule Compos.Core.Principal do
  @moduledoc """
  What an agent's call may not change, beside the protected names of the
  interpreter (`Compos.Scheme.Env.protect_names/1`): protected buffer
  locals and protected paths.

  While an agent's call runs (`Compos.Scheme.Eval.principal/0`), the
  primitives that set a buffer local or write a file refuse a protected
  one. The person, the boot and the config change them. Scheme names what
  is protected; a name or a pattern only joins the set.

  A write that keeps the value passes. A local can also have a rule, a
  Scheme procedure `(RULE BUF OLD NEW)`: the write passes when the rule
  answers true. Scheme uses rules for writes that give less, such as a
  narrower stance or one more tainted source.
  """

  alias Compos.Scheme.Eval

  @locals {__MODULE__, :locals}
  @paths {__MODULE__, :paths}

  # primitive => the positions of the paths it writes. buffer-save! with no
  # argument writes the current buffer's own path.
  @writers %{
    "write-file!" => [0],
    "append-file!" => [0],
    "write-private-file!" => [0],
    "buffer-save!" => [0],
    "delete-file!" => [0],
    "trash-file!" => [0],
    "copy-file!" => [1],
    "rename-file!" => [0, 1]
  }

  @doc "Protect the buffer locals NAMES from an agent's call; answers how many are protected."
  def protect_locals(names) do
    set = :persistent_term.get(@locals, %{})
    new = Enum.reduce(names, set, fn n, acc -> Map.put_new(acc, name_string(n), true) end)
    if map_size(new) != map_size(set), do: :persistent_term.put(@locals, new)
    map_size(new)
  end

  @doc "Protect the buffer local NAME and give it RULE, a procedure `(RULE BUF OLD NEW)`; a later rule replaces the earlier one."
  def protect_local(name, rule) do
    set = :persistent_term.get(@locals, %{})
    :persistent_term.put(@locals, Map.put(set, name_string(name), rule))
    map_size(set)
  end

  @doc "Protect the paths that match the regex sources PATTERNS from an agent's call; answers how many patterns hold."
  def protect_paths(patterns) do
    old = :persistent_term.get(@paths, [])
    new = Enum.uniq(old ++ Enum.map(patterns, &Regex.compile!/1))
    if length(new) != length(old), do: :persistent_term.put(@paths, new)
    length(new)
  end

  @doc "True when an agent's call may not write PATH."
  def protected_path?(path) when is_binary(path) do
    real = Compos.Core.SchemeAPI.realpath(Path.expand(path))
    Enum.any?(:persistent_term.get(@paths, []), &Regex.match?(&1, real))
  end

  def protected_path?(_), do: false

  @doc "ENTRIES, a primitive map, with the writers and the local setters guarded."
  def guard(entries) do
    Map.new(entries, fn {{name, _doc} = key, fun} -> {key, wrap(name, fun)} end)
  end

  defp wrap(name, fun) when is_map_key(@writers, name) do
    check = fn args -> check_paths!(name, write_paths(name, args)) end
    arity(fun, check)
  end

  defp wrap("buffer-set-local!", fun) do
    fn [buf, k, v] = args, store -> call(fun, args, check_local!(buf, k, v, store)) end
  end

  defp wrap("buffer-set-locals!", fun) do
    fn [buf, plist | _] = args, store ->
      store =
        plist
        |> List.wrap()
        |> Enum.chunk_every(2, 2, :discard)
        |> Enum.reduce(store, fn [k, v], st -> check_local!(buf, k, v, st) end)

      call(fun, args, store)
    end
  end

  defp wrap(_name, fun), do: fun

  defp arity(fun, check) do
    case Function.info(fun, :arity) do
      {:arity, 1} -> fn args -> check.(args) && fun.(args) end
      {:arity, 2} -> fn args, store -> check.(args) && fun.(args, store) end
    end
  end

  defp call(fun, args, store) do
    case Function.info(fun, :arity) do
      {:arity, 1} -> {fun.(args), store}
      {:arity, 2} -> fun.(args, store)
    end
  end

  defp write_paths("buffer-save!", []) do
    buf = Compos.Core.Editor.current_buffer()
    [buf && Compos.Core.Buffer.path(buf)]
  end

  defp write_paths(name, args), do: Enum.map(@writers[name], &Enum.at(args, &1))

  defp check_paths!(name, paths) do
    case Eval.principal() do
      nil ->
        true

      p ->
        case Enum.find(paths, &protected_path?/1) do
          nil ->
            true

          path ->
            raise Eval.Error,
              message: "#{name}: #{path} says what agents may do: #{p} cannot write it. Ask the person to change it."
        end
    end
  end

  defp check_local!(buf, k, new, store) do
    with p when p != nil <- Eval.principal(),
         rule when rule != nil <- Map.get(:persistent_term.get(@locals, %{}), name_string(k)),
         old = Compos.Core.Buffer.get_local(buf, Compos.Core.SchemeOpts.plain(k)) || false,
         false <- old == new,
         {false, _} <- rule_allows(rule, buf, old, new, store) do
      raise Eval.Error,
        message: "buffer local #{name_string(k)} says what agents may do: #{p} cannot change it. Ask the person to change it."
    else
      {true, store} -> store
      _ -> store
    end
  end

  defp rule_allows(true, _buf, _old, _new, store), do: {false, store}

  defp rule_allows(rule, buf, old, new, store) do
    {ok, store} = Eval.apply_fn(rule, [buf, old, new], store)
    {ok not in [false, nil], store}
  end

  defp name_string({:sym, n}), do: n
  defp name_string(n) when is_atom(n), do: Atom.to_string(n)
  defp name_string(n), do: to_string(n)
end
