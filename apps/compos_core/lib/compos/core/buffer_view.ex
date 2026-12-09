defmodule Compos.Core.BufferView do
  @moduledoc """
  The buffer read model: one public ETS row per known buffer, live or
  dormant, holding what a reader needs and no process to ask for it.

  A live buffer publishes its own row and is its only writer. Every other
  process reads the row directly, so a render never queues behind a
  reparse, a checkpoint, or a save in the buffer that it draws. Before
  this, `Compos.Core.Editor` called each visible buffer from inside its own
  `handle_call`, which made one busy buffer stall every client.

  A dormant buffer has a row too: the facts of its last checkpoint (path,
  size, modified, read_only, point, mark, version), the locals small
  enough to index, and the names of the rest. `Compos.Core.BufferStore`
  writes those rows from the checkpoint directory at boot; a buffer that
  stops leaves one behind, written here on its `DOWN` from the live row it
  published. A reader therefore never asks which of the two it holds: a
  fact reads the same way for both, and only the text and a local too big
  to index reach the files of a dormant buffer.

  This process owns the TABLE and nothing else. It creates the table, and
  it settles the row of a buffer that dies. It runs no buffer code and
  holds no buffer state, so a buffer crash cannot take the read model with
  it.

  A live row holds the rope handle, not the flattened text. The rope is an
  immutable Rustler resource: every edit returns a new handle, so a reader
  may hold one and call the NIF while the writer edits on. The reader
  flattens the bytes in its OWN process, which moves that O(n) copy off the
  serial path. The writer publishes `bin` as well whenever it already holds
  the flattened text, and `text/1` takes it when it is there.

  A large local (a block tree, a row cache) lives in a row of its own,
  `{{:big_local, name, key}, value}`, and the buffer's row holds a small
  stand-in for it. ETS copies a whole object to project one field out of
  it, so a large value in the row made every read of the buffer copy that
  value: a chat's block tree made each read of point cost 250 us. The
  writer inserts a large local again only when the value is a new term.

  A name with no row is not an error: it is a name nobody knows, or a live
  buffer in the moment after this process restarted. The reader falls back
  to the buffer process for the second case.
  """

  use GenServer

  alias Compos.Core.Buffer.{Ref, Syntax}
  alias Compos.Core.{BufferStore, Rope}

  @table :compos_buffer_view
  @big_table :compos_buffer_big
  @big_holder :compos_buffer_big_holder

  # The two cutoffs on a local's serialized size. One this big or smaller
  # is indexed with its buffer's dormant row and travels in a metadata
  # change; one larger than `@big_bytes` gets a row of its own.
  @meta_local_bytes 1024
  @big_bytes 16_384
  @big :"$compos_big_local"

  def start_link(_opts), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @doc "The read model table."
  def table, do: @table

  @doc """
  The largest local, in serialized bytes, that a dormant row indexes and
  a metadata change carries. `Compos.Core.BufferStore` and
  `Compos.Core.Buffer` read it here, so the three agree.
  """
  def meta_local_bytes, do: @meta_local_bytes

  @doc "The serialized size above which a local leaves its buffer's row for a row of its own."
  def big_local_bytes, do: @big_bytes

  # A table here can be missing for a moment: the view table between this
  # process dying and its supervisor restarting it, the big table before
  # its holder starts. ETS raises ArgumentError then, and the honest answer
  # is FALLBACK ("no row", "nothing to drop"), not a crash in the caller:
  # a publish runs inside a buffer callback, and a read inside a render.
  defp ets_safe(fallback, fun) do
    fun.()
  rescue
    ArgumentError -> fallback
  end

  @doc """
  The ETS table that holds large locals once, outside both the buffer
  process heap and the main row. `Compos.Core.BufferView.BigTable` owns
  it under the supervisor, so a BufferView restart never drops offloaded
  locals. A daemon hot-loaded from before that holder has no such child:
  the first caller that finds no table starts an unsupervised holder.
  """
  def big_table do
    case :ets.whereis(@big_table) do
      :undefined ->
        start_big_holder()
        @big_table

      _tid ->
        @big_table
    end
  end

  defp start_big_holder do
    parent = self()

    pid =
      spawn(fn ->
        try do
          :ets.new(@big_table, [:named_table, :public, :set, read_concurrency: true])
          Process.register(self(), @big_holder)
          send(parent, {:big_table, :ok})
          receive do
            :stop -> :ok
          end
        rescue
          _ -> send(parent, {:big_table, :exists})
        end
      end)

    receive do
      {:big_table, _} -> :ok
    after
      1_000 -> Process.exit(pid, :kill)
    end
  end

  @doc """
  Watch PID so its row settles when it goes. A buffer calls this once,
  from `init`, with its id, so a row another buffer took under the same
  name after a rename is never touched on its behalf.
  """
  def track(pid, name, id \\ nil), do: GenServer.cast(__MODULE__, {:track, pid, name, id})

  @doc "Drop NAME's row. The rename path calls this for the name it leaves."
  def forget(name) do
    ets_safe(:ok, fn ->
      case lookup(name) do
        [{^name, %{id: id}}] -> :ets.delete(@table, {:id, id})
        _ -> :ok
      end

      :ets.delete(@table, name)
      :ets.delete(@table, {:use, name})
    end)

    # the large rows live in their own table, which outlives this one
    delete_big_for(name)
    # the one place a row goes: a kill or the name a rename leaves
    Compos.Core.Events.broadcast_meta(name, %{killed: true})
    :ok
  end

  @doc """
  Record that NAME was used at MS, system milliseconds. What the editor
  knows of a buffer's use sits beside its row, under `{:use, NAME}`:
  `used` and `windows`. `Compos.Core.Editor` is its only writer.
  """
  def note_used(name, ms) when is_binary(name) do
    update_use(name, &Map.put(&1, :used, ms))
  end
  def note_used(_, _), do: :ok

  @doc """
  Record which windows show each buffer: BY_BUFFER maps a name to its
  window ids. A name in WAS and not in BY_BUFFER is shown nowhere now.
  Only the names whose windows changed are written.
  """
  def note_windows(by_buffer, was) do
    for {name, ids} <- by_buffer, Map.get(was, name) != ids,
        do: update_use(name, &Map.put(&1, :windows, ids))

    for {name, _} <- was, not Map.has_key?(by_buffer, name),
        do: update_use(name, &Map.put(&1, :windows, []))

    :ok
  end

  @doc "NAME's use: `%{used: MS | nil, windows: [ID]}`."
  def use_of(name) do
    case lookup({:use, name}) do
      [{_, use}] -> use
      [] -> %{used: nil, windows: []}
    end
  end

  defp update_use(name, f) when is_binary(name) do
    ets_safe(:ok, fn ->
      :ets.insert(@table, {{:use, name}, f.(use_of(name))})
      :ok
    end)
  end

  defp update_use(_, _), do: :ok

  @doc "Publish VIEW under its own name, and under its id for `Ref` readers."
  def put(%{name: name, id: id} = view) do
    # A publish runs inside a buffer callback. If this process died and took
    # the table with it, the buffer must carry on and let its readers fall
    # back to calling it. The rows return when this process restarts.
    ets_safe(:ok, fn ->
      view = split_big(view)
      :ets.insert(@table, [{name, view}, {{:id, id}, name}])
      :ok
    end)
  end

  @doc """
  Publish a dormant VIEW only when its name has no row. The boot scan
  writes rows this way, so a checkpoint never writes over the row of a
  buffer that is already live.
  """
  def put_new(%{name: name, id: id} = view) do
    ets_safe(false, fn -> :ets.insert_new(@table, [{name, view}, {{:id, id}, name}]) end)
  end

  @doc "Whether VIEW is the row of a live buffer. A row from before the flag holds a rope."
  def live?(view), do: Map.get(view, :live, Map.has_key?(view, :rope))

  @doc "VIEW for a name or a `Ref`. `:error` when the buffer has no row."
  def fetch(%Ref{id: id}) do
    case lookup({:id, id}) do
      [{_, name}] -> fetch(name)
      [] -> :error
    end
  end

  def fetch(name) when is_binary(name) do
    case lookup(name) do
      [{^name, view}] -> {:ok, resolve_view(view)}
      [] -> :error
    end
  end

  def fetch(_), do: :error

  @doc """
  The name of the buffer whose id is ID, live or dormant, or nil. A
  rename moves the id to the new name, so a holder of ids reads the
  name of today.
  """
  def name_of_id(id) when is_binary(id) do
    case lookup({:id, id}) do
      [{_, name}] -> name
      [] -> nil
    end
  end

  def name_of_id(_), do: nil

  # A read against a missing table answers "no row" (see `ets_safe/2`).
  defp lookup(key), do: lookup_in(@table, key)

  defp lookup_in(table, key), do: ets_safe([], fn -> :ets.lookup(table, key) end)

  @doc "Whether NAME has a row, live or dormant, without copying it."
  def has_row?(name) when is_binary(name) do
    ets_safe(false, fn -> :ets.select(@table, [{{name, :_}, [], [true]}]) != [] end)
  end

  def has_row?(_), do: false

  @doc "The names of every dormant row."
  def dormant_names do
    ets_safe([], fn ->
      :ets.select(@table, [{{:"$1", %{live: false}}, [{:is_binary, :"$1"}], [:"$1"]}])
    end)
  end

  @doc "Project several fields and locals from one published row without copying unrelated state."
  def project(name, fields, keys) when is_binary(name) do
    value = fn map, key ->
      {:andalso, {:is_map_key, key, map}, {:map_get, key, map}}
    end

    values =
      Enum.map(fields, &value.(:"$1", &1)) ++
        Enum.map(keys, &value.({:map_get, :locals, :"$1"}, &1))

    case ets_safe(:error, fn -> :ets.select(@table, [{{name, :"$1"}, [], [values]}]) end) do
      [values] when is_list(values) ->
        {facts, locals} = Enum.split(values, length(fields))
        {:ok, facts ++ Enum.map(locals, &resolve(name, &1))}

      _ -> :error
    end
  end

  @doc "One field of a buffer's view, or nil when it has no row."
  def get(name, key) do
    case field(name, key) do
      {:ok, value} -> value
      :error -> nil
    end
  end

  @doc """
  One field of a buffer's view, as `{:ok, value}`, or `:error` when the
  buffer has no row or the row lacks the key.

  The match spec projects the field inside ETS, so the caller copies that
  field and nothing else. `fetch/1` copies the whole row: every local,
  every overlay range, every fold. A read of one small local from a chat
  with forty thousand overlay ranges copied all of them, on every delta
  the stream sent, and one lane passed its heap limit that way.
  """
  def field(%Ref{id: id}, key) do
    case lookup({:id, id}) do
      [{_, name}] -> field(name, key)
      [] -> :error
    end
  end

  # The faces are not in the row: their worker holds them, and the reader
  # moves them to the version of the row.
  def field(name, :fontification) when is_binary(name) do
    case project(name, [:syntax, :syntax_edits, :version], []) do
      {:ok, [syntax, edits, version]} ->
        {:ok, Syntax.faces(%{syntax: syntax, syntax_edits: edits, version: version})}

      :error ->
        :error
    end
  end

  def field(name, key) when is_binary(name) and is_atom(key) do
    # the guard keeps a missing KEY out of the body: a body that raises
    # answers the atom EXIT, not a failed match
    spec = [{{name, :"$1"}, [{:is_map_key, key, :"$1"}], [{:map_get, key, :"$1"}]}]

    case ets_safe(:error, fn -> :ets.select(@table, spec) end) do
      [value] when key == :locals -> {:ok, resolve_locals(name, value)}
      [value] -> {:ok, value}
      _ -> :error
    end
  end

  def field(_, _), do: :error

  @doc """
  One key of a buffer's `locals` map, projected inside ETS: a read of one
  small local from a buffer whose locals map holds a large value under
  another key (a chat's block index, a list-mode's row cache) must not
  copy that other value to find this one.

  `{:ok, VALUE}` when the row holds the local, `:absent` when it has a
  row and no such local, `:unindexed` when a dormant row names the local
  but holds it in the checkpoint (too big to index), `:error` when it has
  no row. The caller needs the misses apart: a live row is the whole
  truth about its buffer, so an absent key there is nil and no other
  store may answer for it.
  """
  def local(%Ref{id: id}, key) do
    case lookup({:id, id}) do
      [{_, name}] -> local(name, key)
      [] -> :error
    end
  end

  def local(name, key) when is_binary(name) do
    spec = [
      {{name, :"$1"},
       [
         {:andalso, {:is_map_key, :locals, :"$1"}, {:is_map_key, key, {:map_get, :locals, :"$1"}}}
       ], [{:map_get, key, {:map_get, :locals, :"$1"}}]}
    ]

    case ets_safe(:error, fn -> :ets.select(@table, spec) end) do
      [value] ->
        {:ok, resolve(name, value)}

      [] ->
        case field(name, :local_keys) do
          {:ok, keys} -> if key in keys, do: :unindexed, else: :absent
          :error -> if has_row?(name), do: :absent, else: :error
        end

      :error ->
        :error
    end
  end

  def local(_, _), do: :error

  @doc """
  The buffer text. The writer's flattened copy when it published one,
  otherwise flattened here, in the calling process.
  """
  def text(%{bin: bin}) when is_binary(bin), do: bin
  def text(%{rope: rope}), do: Rope.to_binary(rope)

  @doc """
  Every tag's overlay ranges, as one list.

  The row holds the per-tag map, because that is what the buffer already
  has. Flattening it belongs to the reader: an edit adjusts every range,
  so a writer that flattened would pay per keystroke for a shape only a
  render wants.
  """
  def overlays(%{overlays: by_tag}), do: Enum.flat_map(by_tag, fn {_tag, t} -> ranges(t) end)

  @doc "Every tag's folded ranges, as one sorted list of `{start, stop}` pairs."
  def hidden(%{hidden: by_tag}) do
    by_tag
    |> Enum.flat_map(fn {_tag, t} -> ranges(t) end)
    |> Enum.map(fn
      {s, e, _} -> {s, e}
      {s, e} -> {s, e}
    end)
    |> Enum.sort()
  end

  # a row published before the tree holds a list; the tree flattens in order
  defp ranges(list) when is_list(list), do: list
  defp ranges(tree), do: Compos.Core.Itree.to_list(tree)

  @doc """
  The render payload for one window, or nil when the buffer has no live
  row: a dormant buffer draws empty rather than waking for a render.

  Same shape as `Buffer.render_snapshot/2`, computed from the row. The
  geometry is the WINDOW's: a stored per-window point wins over the buffer
  point, and it is clamped on read because undo swaps a whole rope under
  stored positions.
  """
  def snapshot(name, win_id \\ nil, lazy \\ []) do
    case lookup(name) do
      [{^name, view}] ->
        if live?(view),
          do: snapshot_of(%{view | locals: resolve_locals(name, Map.get(view, :locals, %{}), lazy)}, win_id),
          else: nil

      [] ->
        nil
    end
  end

  @doc "The render payload for a view already in hand."
  def snapshot_of(view, win_id) do
    {point, mark} =
      case win_id && view.win_points[win_id] do
        %{point: p, mark: m} -> {clamp(p, view.size), m && clamp(m, view.size)}
        _ -> {view.point, view.mark}
      end

    cursor_line = Rope.byte_to_line(view.rope, point)

    # A blocks buffer (such as a rich chat) slices only its dirty ranges and
    # caret input directly from the rope, and ignores overlays and folds.
    blocks_mode? =
      Map.get(view.locals, "render-mode") == "blocks" and
        case Map.get(view.locals, "render-blocks") do
          [_ | _] -> true
          other -> big_ref?(other)
        end

    %{
      text: if(blocks_mode?, do: Map.get(view, :bin) || "", else: text(view)),
      size: view.size,
      rope: view.rope,
      edit_positions: Map.get(view, :edit_positions, []),
      fontification: Syntax.faces(view),
      point: point,
      mark: mark,
      version: view.version,
      modified: view.modified,
      locals: view.locals,
      overlays: if(blocks_mode?, do: [], else: overlays(view)),
      overlay_gen: view.overlay_gen,
      hidden: if(blocks_mode?, do: [], else: hidden(view)),
      # A hot-loaded daemon can still hold rows published under the first
      # display-range name. Preserve that narrowing until the owner republishes.
      narrow_range: Map.get(view, :narrow_range, Map.get(view, :display_range)),
      path: view.path,
      read_only: view.read_only,
      total_lines: Rope.line_count(view.rope),
      cursor_line: cursor_line,
      line: cursor_line + 1,
      col: point - Rope.line_to_byte(view.rope, cursor_line)
    }
  end

  defp clamp(pos, size), do: pos |> max(0) |> min(size)

  @doc """
  The text of NAME's live row without its locals, or `:error`. Only the
  rope and the flat copy leave the table.
  """
  def text_of(name) when is_binary(name) do
    # The cached binary is refcounted, so answering it copies nothing; only
    # select the rope, a tree copied into the caller's heap, when no binary is cached.
    spec = [
      {{name, :"$1"},
       [{:andalso, {:is_map_key, :bin, :"$1"}, {:is_binary, {:map_get, :bin, :"$1"}}}],
       [{{:bin, {:map_get, :bin, :"$1"}}}]},
      {{name, :"$1"}, [{:is_map_key, :rope, :"$1"}], [{{:rope, {:map_get, :rope, :"$1"}}}]}
    ]

    case ets_safe(:error, fn -> :ets.select(@table, spec) end) do
      [{:bin, bin}] -> {:ok, bin}
      [{:rope, rope}] -> {:ok, Rope.to_binary(rope)}
      _ -> :error
    end
  end

  def text_of(_), do: :error

  @doc """
  Store VALUE in `:compos_buffer_big` when it exceeds `@big_bytes`,
  returning its small stand-in so the buffer process never holds a second
  copy on its heap. Unchanged big values reuse PREV's stand-in. Overwriting
  a big local with a small value removes its big row.
  """
  def store_big(name, key, value, prev \\ nil) do
    cond do
      big_ref?(value) ->
        value

      :erlang.external_size(value) > @big_bytes ->
        if match?({@big, ^name, ^key, _}, prev) and big_value(prev) == value do
          prev
        else
          :ets.insert(big_table(), {{:big_local, name, key}, value})
          # a row from before the big table, in a hot-loaded daemon
          ets_safe(true, fn -> :ets.delete(@table, {:big_local, name, key}) end)
          {@big, name, key, :erlang.unique_integer([:monotonic])}
        end

      true ->
        if big_ref?(prev), do: delete_big(name, key)
        value
    end
  end

  @doc "Offload every large value in INCOMING into `:compos_buffer_big`."
  def offload_locals(name, incoming, existing \\ %{}) when is_map(incoming) do
    Map.new(incoming, fn {k, v} -> {k, store_big(name, k, v, Map.get(existing, k))} end)
  end

  @doc "Move every offloaded local of OLD to NEW on rename, rewriting stand-ins."
  def move_big(old_name, new_name, locals) when is_map(locals) do
    tbl = big_table()

    Map.new(locals, fn
      {k, {@big, ^old_name, k, gen} = ref} ->
        val = big_value(ref)
        :ets.insert(tbl, {{:big_local, new_name, k}, val})
        delete_big(old_name, k)
        {k, {@big, new_name, k, gen}}

      entry ->
        entry
    end)
  end

  @doc "Drop the row of NAME's large local KEY."
  def delete_big(name, key) do
    ets_safe(true, fn -> :ets.delete(@big_table, {:big_local, name, key}) end)
    ets_safe(true, fn -> :ets.delete(@table, {:big_local, name, key}) end)
    :ok
  end

  @doc "Drop every large row of NAME, and the record of its stand-ins."
  def delete_big_for(name) do
    ets_safe(true, fn ->
      :ets.match_delete(@big_table, {{:big_local, name, :_}, :_})
      :ets.delete(@big_table, {:big_keys, name})
    end)

    ets_safe(true, fn -> :ets.match_delete(@table, {{:big_local, name, :_}, :_}) end)
    :ok
  end

  @doc """
  The stand-ins NAME's published row holds, as a map of key to stand-in.
  They sit beside the large rows, under `{:big_keys, NAME}`, so a large
  row is dropped once its buffer no longer names it.
  """
  def big_keys(name) do
    case lookup_in(@big_table, {:big_keys, name}) do
      [{_, keys}] -> keys
      _ -> %{}
    end
  end

  # Move each large local to its own row, and drop the row of each large
  # local the buffer no longer holds. Buffers offload a large local when
  # they set it (`store_big/4`), so the common path sees stand-ins and
  # small values only: it sizes the small ones and copies nothing large.
  #
  # The record of stand-ins is the only state, and it lives in the big
  # table, not in the publishing process: it is a small map, read once per
  # publish and written only when a stand-in comes, goes or moves on.
  defp split_big(%{name: name, locals: locals} = view) when is_map(locals) do
    was = big_keys(name)

    {locals, now} =
      Enum.reduce(locals, {locals, %{}}, fn {k, v}, {locals, now} ->
        case offload(name, k, v, Map.get(was, k)) do
          :small -> {locals, now}
          {@big, ^name, _, _} = ref -> {Map.put(locals, k, ref), Map.put(now, k, ref)}
          # a stand-in of another name is the business of that name's row
          _other -> {locals, now}
        end
      end)

    if now != was do
      for {k, _} <- was, not Map.has_key?(now, k), do: delete_big(name, k)

      if now == %{},
        do: ets_safe(true, fn -> :ets.delete(@big_table, {:big_keys, name}) end),
        else: :ets.insert(big_table(), {{:big_keys, name}, now})
    end

    %{view | locals: locals}
  end

  defp split_big(view), do: view

  # A large VALUE that reached the publish without its stand-in (a writer
  # that bypassed `store_big/4`). Its stand-in names a digest, so the same
  # value published again matches PREV and is not inserted again.
  defp offload(_name, _k, v, _prev) when is_number(v) or is_atom(v), do: :small
  defp offload(_name, _k, {@big, _, _, _} = ref, _prev), do: ref

  defp offload(name, k, v, prev) do
    case :erlang.external_size(v) do
      size when size > @big_bytes ->
        ref = {@big, name, k, {:digest, size, :erlang.phash2(v, 4_294_967_296)}}

        # `member` asks without copying the large value out of the table
        unless prev == ref and ets_safe(false, fn -> :ets.member(@big_table, {:big_local, name, k}) end) do
          :ets.insert(big_table(), {{:big_local, name, k}, v})
        end

        ref

      _ ->
        :small
    end
  end

  defp resolve(_name, {@big, _, _, _} = ref), do: big_value(ref)
  defp resolve(_name, value), do: value

  @doc """
  The value behind a large local's stand-in, which a snapshot hands out
  for a key the caller asked to keep lazy. The stand-in names a generation,
  so two equal stand-ins name the same value: a renderer can key a cache
  on it and copy the value only when the generation moves.
  """
  def big_value({@big, name, key, _gen}) do
    case lookup_big(name, key) do
      [{_, value}] -> value
      [] -> nil
    end
  end

  def big_value(value), do: value

  # The big table first; a row from before it, in a hot-loaded daemon,
  # may still sit in the view table.
  defp lookup_big(name, key) do
    case lookup_in(@big_table, {:big_local, name, key}) do
      [] -> lookup_in(@table, {:big_local, name, key})
      hit -> hit
    end
  end

  @doc "Whether VALUE is a large local's stand-in."
  def big_ref?({@big, _, _, _}), do: true
  def big_ref?(_), do: false

  def resolve_locals(name, locals, lazy \\ [])

  def resolve_locals(name, locals, lazy) when is_map(locals),
    do: Map.new(locals, fn {k, v} -> {k, if(k in lazy, do: v, else: resolve(name, v))} end)

  def resolve_locals(_name, locals, _lazy), do: locals

  defp resolve_view(%{name: name, locals: locals} = view) when is_map(locals),
    do: %{view | locals: resolve_locals(name, locals)}

  defp resolve_view(view), do: view

  # --- server ----------------------------------------------------------------

  @impl true
  def init(_) do
    :ets.new(@table, [:named_table, :public, :set, read_concurrency: true])

    # A restart starts with an empty table and an empty watch list, and a
    # buffer only publishes when something about it changes. Adopt every live
    # buffer now: ask it to republish, and watch it again. Otherwise the model
    # heals one edit at a time, and the buffers that died meanwhile leave rows
    # nobody deletes. The dormant rows come back from the checkpoint scan.
    watched =
      Compos.Core.BufferRegistry
      |> Registry.select([{{:"$1", :"$2", :_}, [], [{{:"$1", :"$2"}}]}])
      |> Enum.reduce(%{}, fn {key, pid}, acc ->
        send(pid, :republish_view)

        {name, id} =
          case {key, Map.get(acc, pid)} do
            {name, nil} when is_binary(name) -> {name, nil}
            {{:id, id}, nil} -> {nil, id}
            {name, {_, id}} when is_binary(name) -> {name, id}
            {{:id, id}, {name, _}} -> {name, id}
          end

        unless Map.has_key?(acc, pid), do: Process.monitor(pid)
        Map.put(acc, pid, {name, id})
      end)

    send(self(), :reindex)
    {:ok, watched}
  end

  @impl true
  def handle_cast({:track, pid, name, id}, watched) do
    unless Map.has_key?(watched, pid), do: Process.monitor(pid)
    {:noreply, Map.put(watched, pid, {name, id})}
  end

  @impl true
  def handle_info(:reindex, watched) do
    # At a cold boot the store is not up yet; its own init writes the rows.
    if Process.whereis(BufferStore), do: BufferStore.reindex()
    {:noreply, watched}
  end

  def handle_info({:DOWN, _mref, :process, pid, _reason}, watched) do
    {tracked, watched} = Map.pop(watched, pid)

    # The id names the row whatever the buffer is called now: a rename
    # moves the row under a new name, and the name tracked at start is old.
    case tracked do
      {_name, id} when is_binary(id) ->
        case lookup({:id, id}) do
          [{_, current}] -> settle(current, id)
          [] -> :ok
        end

      {name, id} when is_binary(name) ->
        settle(name, id)

      _ ->
        :ok
    end

    {:noreply, watched}
  end

  def handle_info(_, watched), do: {:noreply, watched}

  # A buffer stopped. Its live row becomes the dormant row of its last
  # checkpoint, from the row's own facts when the checkpoint holds them
  # and from the file when the buffer died with an unwritten change. A
  # killed buffer (`discard`) and a buffer that keeps no checkpoint leave
  # no row. A rename moved the row under a new name while we still hold
  # the old one, so the row is settled by the name it claims and only
  # when it carries the dead buffer's id.
  defp settle(name, id) do
    case lookup(name) do
      [{^name, %{id: row_id} = view}] when id in [nil, row_id] ->
        cond do
          not live?(view) ->
            :ok

          Map.get(view, :discard, false) or not Map.get(view, :persistent, true) ->
            forget(name)

          true ->
            case BufferStore.row_of_view(resolve_view(view)) do
              nil ->
                forget(name)

              row ->
                delete_big_for(name)
                put(row)
            end
        end

      _ ->
        :ok
    end
  end
end
