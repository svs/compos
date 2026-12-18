defmodule Compos.Core.Buffer do
  @moduledoc """
  A buffer is a process: a rope, point and mark, overlays, folds and text
  properties, buffer-locals, and the Loro document that records its history.
  All content mutations broadcast change events (with provenance) via
  `Compos.Core.Events`.

  This is deliberately a *primitive* layer: motion and editing operations only.
  Commands (kill-line-the-command, find-file, ...) are Scheme, built on these.

  The GenServer here owns the state and the message protocol; the pure parts
  live in `Compos.Core.Buffer.*`, each a set of functions over that state:
  `Document` (the Loro mirror, undo steps, changesets), `Authorship` (actors,
  spans, the edit journal), `Markers` (how positions move through edits),
  `Geometry` (motion and diffs), `Checkpoint` (what the file and the restore
  hold) and `Policy` (the runtime limits). `Compos.Core.Buffer.Syntax` is a
  separate tree-sitter worker per code buffer, so a parse never blocks this
  process.

  Undo: each actor has its own undo stack in the buffer's Loro document
  (`Compos.Core.BufferHistory`), capped by `Policy.undo_limit/0`; undo and
  redo replay those steps and restore the rope and point.

  Point and mark are byte offsets; motion ops are grapheme-aware and keep a
  goal column for line motion. Overlays and folds are interval trees
  (`Compos.Core.Itree`), and text properties live in `Compos.Core.TextProps`;
  all of them adjust through edits.

  Authorship: every mutation carries an author — an explicit `author:` opt,
  the caller-process `:compos_edit_author` value, or a name derived from the
  source (`"user"`, `"editor"`, `"process"`, `"agent:SLUG"`). `authors` holds
  the live attribution spans `{start, end, changeset_id}` for the current
  text; spans split, shift, and merge through edits, and undo restores them
  with the rope. The span names the CHANGESET that wrote those bytes, which
  is the revision the provenance store records, so the span inherits the
  actor, the time, and the group instead of copying a display name. `origins`
  resolves those ids in memory, and `authors/1` still answers labels.

  `edit_log` is a capped, newest-first journal of the mutations
  (`{version, author, pos, inserted, deleted}`) — it also records what
  deletions removed, which the spans cannot. `author: :none` adjusts the
  spans but stamps nothing (desktop restore is not an edit). The spans and
  their origins ride in the checkpoint, so attribution survives a restart;
  the edit log does not.

  Provenance is default-on for every buffer. The Loro log beside the text
  is the author record: every edit lands in it with its actor, and a
  checkpoint carries the log. Modes can stop recording without deleting
  history. Starting resumes the accepted head and snapshots an unrecorded
  interval.

  Per-window points (Emacs window-point): `win_points` holds a point/mark/goal
  per window id for every window displaying this buffer EXCEPT the one
  swapped in (the selected window of the last-active frame — the Editor
  deletes its entry and the plain buffer point is authoritative for it).
  Entries adjust through edits like markers, atomically with the edit;
  insertion exactly at a stored window point leaves it before the inserted
  text (Emacs window-point-insertion-type nil).
  """

  # :temporary — a crashed buffer must not restart-storm the supervisor
  # (a restart would resurrect it empty anyway; better to stay dead loudly)
  use GenServer, restart: :temporary

  require Logger

  import Compos.Core.Buffer.{Checkpoint, Document, Geometry, Markers}
  import Compos.Core.Buffer.Authorship, except: [map_through: 4]

  alias Compos.Core.Buffer.{Authorship, Policy, Syntax}
  alias Compos.Core.{BufferHistoryStore, BufferStore, BufferView, Events, Itree, JitLock, Rope, Text, TextProps}
  alias Compos.Core.BufferHistory, as: History

  @registry Compos.Core.BufferRegistry

  defmodule Unrestorable do
    @moduledoc """
    A dormant buffer whose checkpoint holds no text and whose log cannot
    answer for it. The buffer does not start, and nothing is written: the
    log may be only unreadable for now, and an empty buffer would write an
    empty checkpoint and an empty history over it.
    """
    defexception [:name, :reason]

    @impl true
    def message(%{name: name, reason: reason}),
      do: "buffer #{name} cannot restore its text: #{Compos.Core.Buffer.describe_unrestorable(reason)}"
  end

  @doc "One line that names what went wrong with a log and where it is."
  def describe_unrestorable({:no_log, path}), do: "the log #{path} does not exist"
  def describe_unrestorable({:no_frames, path}), do: "the log #{path} holds no whole frame"

  def describe_unrestorable({:unreadable_log, path, posix}),
    do: "the log #{path} cannot be read (#{inspect(posix)})"

  def describe_unrestorable({:corrupt_log, path, why}),
    do: "the log #{path} is corrupt (#{inspect(why)})"

  def describe_unrestorable(other), do: inspect(other)

  defmodule Ref do
    @moduledoc "Immutable buffer identity. Names are mutable lookup aliases."
    @enforce_keys [:id]
    defstruct [:id]
  end

  defstruct name: nil,
            rope: nil,
            history: nil,
            bin: nil,
            version: 0,
            saved_version: 0,
            path: nil,
            point: 0,
            mark: nil,
            read_only: false,
            undo_run: false,
            locals: %{},
            goal_col: nil,
            last_insert_end: nil,
            insert_run: 0,
            # overlays and hidden: one `Compos.Core.Itree` per tag; props: one per
            # property name. An edit moves every tree in O(log n).
            overlays: %{},
            overlay_gen: 0,
            hidden: %{},
            props: %{},
            narrow_range: nil,
            # the tree-sitter worker (`Compos.Core.Buffer.Syntax`): nil before
            # the first question, :none when the language has no grammar
            syntax: nil,
            syntax_edits: [],
            win_points: %{},
            authors: [],
            origins: %{},
            edit_log: [],
            edit_log_len: 0,
            provenance: nil,
            history_actor: nil,
            history_group: nil,
            history_persisted: nil,
            log_current: false,
            changeset_id: nil,
            pending_ops: [],
            pending_actor: nil,
            pending_group: nil,
            id: nil,
            checkpoint_timer: nil,
            idle_timer: nil,
            discard: false,
            persistent: true,
            dirty: true,
            idle_gen: 0,
            encoding: :utf8

  # --- client ----------------------------------------------------------------

  def start_link(opts) do
    name = Keyword.fetch!(opts, :name)
    GenServer.start_link(__MODULE__, opts, name: registry_name(name))
  end

  defp registry_name(%Ref{id: id}), do: {:via, Registry, {@registry, {:id, id}}}
  defp registry_name(name), do: {:via, Registry, {@registry, name}}

  @doc "Return the immutable identity handle for a live or dormant buffer."
  def ref(%Ref{} = ref), do: ref

  def ref(name) when is_binary(name) do
    case id(name) do
      nil -> nil
      id -> %Ref{id: id}
    end
  end

  @doc "Return a buffer's immutable persisted id."
  def id(%Ref{id: id}), do: id
  def id(name), do: viewed(name, :id, :id, nil)

  @doc "Resolve a buffer handle to its current mutable name."
  def name(%Ref{} = ref) do
    case BufferView.field(ref, :name) do
      {:ok, name} -> name
      :error -> live_call(ref, :name, nil)
    end
  end

  def name(name) when is_binary(name), do: name

  # A write to a dormant buffer wakes it: the one door, Compos.Core.wake,
  # starts the process and queues its runtime rebuild on its lane.
  def via(%Ref{} = ref) do
    if not exists?(ref) do
      case name(ref) do
        name when is_binary(name) -> woken!(name)
        nil -> :ok
      end
    end

    registry_name(ref)
  end

  def via(name) do
    if not exists?(name), do: woken!(name)
    registry_name(name)
  end

  # A write to a dormant buffer that cannot restore raises the reason, with
  # the buffer and the log named, instead of a :noproc from the call.
  defp woken!(name) do
    case Compos.Core.wake(name) do
      {:error, {:unrestorable, ^name, reason}} -> raise Unrestorable, name: name, reason: reason
      _ -> :ok
    end
  end

  # The registry drops a dead process on its own monitor, a moment after the
  # process goes. A name whose process is dead does not exist: a write to it
  # must wake the buffer, not call a pid that cannot answer.
  def exists?(%Ref{id: id}), do: alive_entry?(Registry.lookup(@registry, {:id, id}))
  def exists?(name), do: alive_entry?(Registry.lookup(@registry, name))

  defp alive_entry?([{pid, _}]) when node(pid) == node(), do: Process.alive?(pid)
  defp alive_entry?([_ | _]), do: true
  defp alive_entry?([]), do: false

  # Every read takes the published row: a live buffer's own, or the dormant
  # row its last checkpoint left. A live row is written by the owning
  # process before it answers the write that made it, so a reader never
  # sees a state older than its own last write. Only a live buffer with no
  # row (the moment after the read model restarts) is asked directly.
  #
  # A name with no row and no process reads as empty, not as nil: a list
  # renders a row for every name it shows, and one buffer that died
  # mid-render used to raise out of the whole render.
  #
  # `BufferView.field/2` copies the one field, not the row. A local read
  # from a chat buffer must not copy its overlay set.
  defp viewed(name, key, message, default) do
    case BufferView.field(name, key) do
      {:ok, value} -> value
      :error -> live_call(name, message, default)
    end
  end

  # The process, when there is one; DEFAULT when there is none, or when it
  # died between the check and the call.
  defp live_call(name, message, default) do
    if exists?(name), do: GenServer.call(registry_name(name), message), else: default
  catch
    :exit, _ -> default
  end

  def text(name) do
    case BufferView.text_of(name) do
      {:ok, text} -> text
      :error -> text_of_row(name)
    end
  end

  @doc """
  The bytes START..STOP of the text, clamped, read from the row without
  flattening the rope: a scan over a window of a large buffer must not
  copy the whole buffer first.
  """
  def slice(name, start, stop) when is_integer(start) and is_integer(stop) do
    case BufferView.field(name, :bin) do
      {:ok, bin} when is_binary(bin) ->
        {s, e} = clamp_slice(start, stop, Kernel.byte_size(bin))
        binary_part(bin, s, e - s)

      _ ->
        case BufferView.field(name, :rope) do
          {:ok, %Rope{} = rope} ->
            {s, e} = clamp_slice(start, stop, Rope.byte_size(rope))
            Rope.slice(rope, s, e - s)

          _ ->
            text = text(name)
            {s, e} = clamp_slice(start, stop, Kernel.byte_size(text))
            binary_part(text, s, e - s)
        end
    end
  end

  defp clamp_slice(start, stop, size) do
    s = start |> max(0) |> min(size)
    {s, stop |> max(s) |> min(size)}
  end

  defp text_of_row(name) do
    case BufferView.fetch(name) do
      {:ok, view} -> if BufferView.live?(view), do: BufferView.text(view), else: dormant_text(view)
      :error -> live_call(name, :text, "")
    end
  end

  def byte_size(name), do: viewed(name, :size, :byte_size, 0)
  def version(name), do: viewed(name, :version, :version, 0)
  def path(name), do: viewed(name, :path, :path, nil)
  def modified?(name), do: viewed(name, :modified, :modified?, false)
  # the version the file last agreed with: edits after it are unsaved
  def saved_version(name), do: viewed(name, :saved_version, :saved_version, 0)
  def point(name), do: viewed(name, :point, :point, nil)

  @doc """
  Whether this buffer writes a checkpoint and comes back at the next boot.

  A file over `large-file-warning-threshold` opens as `false`: it holds the
  file for this session and costs no later boot anything.
  """
  def persistent?(name), do: viewed(name, :persistent, :persistent?, false)

  @doc """
  Where the caret stands, as the buffer's own fact: the byte offset, and
  the 1-based line and byte column it falls on. Answers nil when the buffer
  shows no caret.

  A display asks the buffer where the caret is. It does not work the answer
  out from the text, and it does not get to decide whether there is one: a
  rendered page and a source view read the same answer and draw it their
  own way. A mode that shows no caret says so with the `caret` local, which
  is how a terminal, a rendered help page, or a list keeps a clean page.

  The point is clamped here, so no caller has to.
  """
  def caret(name) do
    if get_local(name, "caret") == false do
      nil
    else
      case point(name) do
        nil ->
          nil

        p ->
          text = text(name)
          pos = p |> max(0) |> min(Kernel.byte_size(text))
          {line, column} = Text.line_col(text, pos)
          %{point: pos, line: line, column: column}
      end
    end
  end

  def touch(name), do: GenServer.cast(via(name), :touch)
  def checkpoint_now(name), do: GenServer.call(via(name), :checkpoint_now, 30_000)
  def eviction_info(name), do: GenServer.call(via(name), :eviction_info)

  def prepare_evict(name, generation),
    do: GenServer.call(via(name), {:prepare_evict, generation}, 30_000)

  def discard(name), do: GenServer.call(via(name), :discard)

  def rename(name, new_name, new_path),
    do: GenServer.call(via(name), {:rename, new_name, new_path})

  @doc "Forget the buffer's file: text, point, locals and undo stay (Emacs: set-visited-file-name nil)."
  def detach(name), do: GenServer.call(via(name), :detach)

  def goto(name, pos), do: GenServer.call(via(name), {:goto, pos})

  def mark(name), do: viewed(name, :mark, :mark, nil)
  def set_mark(name, pos), do: GenServer.call(via(name), {:set_mark, pos})

  def read_only?(name), do: viewed(name, :read_only, :read_only?, false)

  def set_read_only(name, bool), do: GenServer.call(via(name), {:set_read_only, bool})

  # buffer-local variables (mode name, mode state, anything Scheme wants)
  def set_local(name, key, val), do: GenServer.call(via(name), {:set_local, key, val})

  @doc """
  Set several locals in one message. One broadcast follows, not one per
  key: a list draw that wrote nine locals one by one made the frame
  refresh and render nine times.
  """
  def set_locals(name, %{} = locals), do: GenServer.call(via(name), {:set_locals, locals})

  @doc "Read selected metadata for many buffers in one call. Dormant buffers stay asleep."
  def read_many(names, fields, keys) do
    Enum.map(names, fn name ->
      values =
        case BufferView.project(name, fields ++ [:local_keys], keys) do
          {:ok, values} -> read_many_row(name, values, fields, keys)
          :error -> live_call(name, {:read_metadata, fields, keys}, List.duplicate(nil, length(fields) + length(keys)))
        end

      [name | Enum.map(values, &(&1 || false))]
    end)
  end

  # A dormant row names the locals it holds in the file. Load at most one
  # checkpoint, and only when a requested local is among them.
  defp read_many_row(name, values, fields, keys) do
    {facts, [local_keys | locals]} = Enum.split(values, length(fields))

    unindexed =
      case local_keys do
        keys_in_file when is_list(keys_in_file) ->
          Enum.filter(keys, &(&1 in keys_in_file and BufferView.local(name, &1) == :unindexed))

        _ ->
          []
      end

    locals =
      if unindexed == [] do
        locals
      else
        file = locals(name)
        Enum.map(keys, &Map.get(file, &1))
      end

    facts ++ locals
  end

  def get_local(name, key) do
    case BufferView.local(name, key) do
      {:ok, value} -> value
      :absent -> nil
      :unindexed -> Map.get(dormant_locals(name), key)
      :error -> live_call(name, {:get_local, key}, nil)
    end
  end

  # A live row holds every local. A dormant row holds the ones small
  # enough to index and names the rest, so a buffer with one local too big
  # to index answers from its checkpoint.
  def locals(name) do
    case BufferView.field(name, :local_keys) do
      {:ok, keys} ->
        case BufferView.field(name, :locals) do
          {:ok, indexed} when map_size(indexed) == length(keys) -> indexed
          _ -> dormant_locals(name)
        end

      :error ->
        viewed(name, :locals, :locals, %{})
    end
  end

  defp dormant_locals(name), do: name |> dormant() |> Map.get(:locals, %{})

  # overlays: per-tag face ranges (fontification). Byte positions auto-adjust
  # on edits (like mark); modes replace their whole tag set on recompute.
  def set_overlays(name, tag, ranges), do: GenServer.call(via(name), {:set_overlays, tag, ranges})
  def clear_overlays(name, tag \\ :all), do: GenServer.call(via(name), {:clear_overlays, tag})

  @doc "Replace only TAG's overlays inside START..STOP with RANGES; the rest of TAG stays."
  def set_overlays_range(name, tag, start, stop, ranges, version \\ nil),
    do: GenServer.call(via(name), {:set_overlays_range, tag, start, stop, ranges, version})

  # The live row carries the ranges. A dormant row does not, and a dormant
  # buffer asked for them wakes, as it did when it had no row at all.
  def overlays(name) do
    case BufferView.field(name, :overlays) do
      {:ok, by_tag} -> BufferView.overlays(%{overlays: by_tag})
      :error -> GenServer.call(via(name), :overlays)
    end
  end

  @doc "One tag's overlay ranges, unmerged: a painter reads back only its own."
  def overlays(name, tag), do: GenServer.call(via(name), {:overlays, tag})

  def overlay_gen(name) do
    case BufferView.field(name, :overlay_gen) do
      {:ok, gen} -> gen
      :error -> GenServer.call(via(name), :overlay_gen)
    end
  end

  # hidden: folded byte ranges — filtered out of the display, skipped by
  # line motion. Auto-adjusted like overlays.
  #
  # Ranges are TAGGED, like overlays, because a buffer has more than one
  # fold owner: org folds headlines, the agent transcript folds tool
  # output, diff-mode folds hunks, code-browse folds bodies. Each owner
  # replaces its own tag's ranges. The display hides the union.
  @default_tag "default"

  def set_hidden(name, ranges), do: set_hidden(name, @default_tag, ranges)

  def set_hidden(name, tag, ranges), do: GenServer.call(via(name), {:set_hidden, tag, ranges})

  @doc "One tag's ranges, or the union of every tag with `:all`."
  def hidden(name, tag \\ :all)

  # the row carries the union the display asks for; one tag still asks the
  # buffer, because only it knows which owner wrote which range
  def hidden(name, :all) do
    case BufferView.field(name, :hidden) do
      {:ok, by_tag} -> BufferView.hidden(%{hidden: by_tag})
      :error -> GenServer.call(via(name), {:hidden, :all})
    end
  end

  def hidden(name, tag), do: GenServer.call(via(name), {:hidden, tag})

  def clear_hidden(name, tag \\ :all), do: GenServer.call(via(name), {:clear_hidden, tag})

  @doc "Narrow the buffer's visible text to an exclusive byte range."
  def narrow(name, start, stop), do: GenServer.call(via(name), {:narrow, start, stop})

  @doc "Widen the buffer so all of its text is visible."
  def widen(name), do: GenServer.call(via(name), :widen)

  def narrow_range(name) do
    case BufferView.field(name, :narrow_range) do
      {:ok, range} -> range
      :error -> live_call(name, :narrow_range, nil)
    end
  end

  # text properties: values on the text itself, moved by every edit, taken
  # by inserted text under the Emacs stickiness rules (`Compos.Core.TextProps`)
  @doc "Give START..STOP the property PROP with VALUE. `nil` or `false` removes it."
  def put_text_property(name, start, stop, prop, value)
      when is_integer(start) and is_integer(stop) and is_binary(prop),
      do: GenServer.call(via(name), {:put_text_property, start, stop, prop, value})

  @doc "Take the properties PROPS off START..STOP."
  def remove_text_properties(name, start, stop, props)
      when is_integer(start) and is_integer(stop) and is_list(props),
      do: GenServer.call(via(name), {:remove_text_properties, start, stop, props})

  @doc "The value of PROP at POS, or nil."
  def get_text_property(name, pos, prop) when is_integer(pos) and is_binary(prop),
    do: TextProps.get(props_of(name), pos, prop)

  @doc "Every property at POS, as `{prop, value}` pairs."
  def text_properties_at(name, pos) when is_integer(pos), do: TextProps.at(props_of(name), pos)

  @doc "The first position after POS where PROP changes, or nil. LIMIT caps the answer."
  def next_single_property_change(name, pos, prop, limit \\ nil) do
    props_of(name) |> TextProps.next_change(pos, prop) |> cap_change(limit, :next)
  end

  @doc "The last position before POS where PROP changes, or nil. LIMIT floors the answer."
  def previous_single_property_change(name, pos, prop, limit \\ nil) do
    props_of(name) |> TextProps.previous_change(pos, prop) |> cap_change(limit, :previous)
  end

  @doc "The first position in START..STOP where PROP is VALUE, or nil."
  def text_property_any(name, start, stop, prop, value),
    do: TextProps.any(props_of(name), start, stop, prop, value)

  @doc "The spans of PROP as `{start, stop, value}`, in order."
  def text_property_spans(name, prop), do: TextProps.spans(props_of(name), prop)

  defp cap_change(change, nil, _), do: change
  defp cap_change(nil, limit, _), do: limit
  defp cap_change(change, limit, :next), do: min(change, limit)
  defp cap_change(change, limit, :previous), do: max(change, limit)

  # the live row carries the trees; a dormant buffer has none
  defp props_of(name) do
    case BufferView.field(name, :props) do
      {:ok, props} when is_map(props) -> props
      _ -> live_call(name, :props, %{})
    end
  end

  def forward_word(name), do: GenServer.call(via(name), {:motion, :forward_word})
  def backward_word(name), do: GenServer.call(via(name), {:motion, :backward_word})

  @doc "Insert at point, advancing point."
  def insert(name, text, opts \\ []),
    do: edit(name, {:insert, text, source(opts), author(opts)})

  def append(name, text, opts \\ []),
    do: edit(name, {:append, text, source(opts), author(opts)})

  # `:locals` writes buffer-locals in the SAME message as the insert. A
  # local that names a byte position (the agent's saved mark) must move
  # with the text it points at. Written in a second call, the broadcast
  # from this one already painted a frame in which the position is stale.
  def insert_at(name, pos, text, opts \\ []),
    do:
      edit(
        name,
        {:insert_at, pos, text, source(opts), author(opts), Keyword.get(opts, :locals, %{})}
      )

  def delete_range(name, pos, len, opts \\ []),
    do: edit(name, {:delete_range, pos, len, source(opts), author(opts)})

  @doc """
  Insert TEXT at the byte position the buffer-local LOCAL names, and advance
  the local past the insertion, in one message. This is how an agent mark
  works: the local is the one truth for the position, distinct from the
  user's region mark. A caller that computes the position in its own process
  can interleave with another edit, and the copies drift. Returns the
  advanced position.
  """
  def insert_at_local(name, local, text, opts \\ []),
    do: edit(name, {:insert_at_local, local, text, source(opts), author(opts)})

  @doc """
  Declare the buffer-local LOCAL a marker: a byte position this buffer keeps
  current through every edit, the way it already keeps point. Nobody holds a
  byte; a caller holds the name, and reads the local. TYPE :advance moves the
  marker when text lands exactly on it; :stay leaves it before that text.
  The declaration lives in the "marker-locals" local, so it survives a
  restart with the rest of the buffer's locals.
  """
  def declare_marker_local(name, local, type \\ :advance) when type in [:advance, :stay],
    do: GenServer.call(via(name), {:declare_marker_local, local, type})

  @doc """
  Replace LEN bytes at POS with TEXT as one undo step.

  Pass `expected_version: v` to check the buffer version inside the buffer
  process before mutating; a stale version returns `{:error, :conflict}`.
  """
  def replace_range(name, pos, len, text, opts \\ []) do
    edit(
      name,
      {:replace_range, pos, len, text, source(opts), author(opts),
       Keyword.get(opts, :expected_version)}
    )
  end

  @doc "Delete n chars forward from point (negative = backward). Returns deleted text."
  def delete_char(name, n \\ 1, opts \\ []),
    do: edit(name, {:delete_char, n, source(opts), author(opts)})

  @doc """
  Attribution spans for the current text, as `{start, end, author}`, sorted.

  A dormant buffer answers from its checkpoint, so attribution reads the
  same whether the buffer holds a process or not.
  """
  def authors(name) do
    %{spans: spans, origins: origins} = author_fold(name)
    resolve_spans(spans, origins)
  end

  @doc """
  The fold: `%{spans: [{start, end, changeset_id}], origins: %{id => origin}}`.

  A span names the changeset that wrote its bytes, and an origin holds that
  changeset's actor. This is the form that turns into hunks; `authors/1` is
  the display view of the same data.
  """
  def author_fold(name) do
    try do
      if exists?(name),
        do: GenServer.call(registry_name(name), :author_fold),
        else: dormant_fold(name)
    catch
      :exit, _ -> dormant_fold(name)
    end
  end

  defp dormant_fold(name) do
    cp = dormant(name)
    %{spans: Map.get(cp, :authors) || [], origins: Map.get(cp, :origins) || %{}}
  end

  @doc """
  Attribution by line: `[{line, author, bytes}]`, 1-based, line order.

  A line two actors touched appears once per actor, largest share first.
  This is the view that meets a diff: git speaks lines, the buffer speaks
  bytes, and the bytes are what the edits actually moved.
  """
  def author_lines(name) do
    try do
      if exists?(name),
        do: GenServer.call(registry_name(name), :author_lines),
        else: dormant_author_lines(name)
    catch
      :exit, _ -> dormant_author_lines(name)
    end
  end

  defp dormant_author_lines(name) do
    cp = dormant(name)
    line_rows(checkpoint_text(cp), Map.get(cp, :authors) || [], Map.get(cp, :origins) || %{})
  end

  @doc "The mutation journal, newest first: [{version, author, pos, ins, del}]."
  def edit_log(name), do: GenServer.call(via(name), :edit_log)

  @doc """
  BYTE as the client measured it against version V, carried through the
  edits since: `{:ok, byte}`, or `:error` when V is ahead of the buffer or
  the journal no longer reaches back to it. A chat writing above a caret
  moves the text under a report while it travels; the report still names
  the place the reader chose.
  """
  def map_since(name, v, byte) when is_integer(v) and is_integer(byte),
    do: GenServer.call(via(name), {:map_since, v, byte})

  @doc false
  defdelegate map_through(log, current, v, byte), to: Authorship

  @doc "Return the durable Provenance status for the buffer."
  def provenance(name), do: GenServer.call(via(name), :provenance)

  @doc """
  The buffer's Loro document, or nil when its mode opted out of recording.

  The document is a mutable handle shared with the buffer process, so a caller
  reads it and does not edit it. Flushes first, so the caller never sees a
  change the buffer has already made but not committed.
  """
  def history(name), do: GenServer.call(via(name), :history)

  @doc """
  Every change to this buffer, oldest first, as the buffer log reads them.

  Each is `%{id:, parent_id:, kind:, actor:, operation:, created_at:, ...}`.
  The actor and the group come out of the change message, which is where they
  are durable.
  """
  def change_log(name) do
    case history(name) do
      nil ->
        []

      weave ->
        changes = History.changes(weave)
        Enum.map(changes, &change_row(&1, changes))
    end
  end

  # A dependency names the last operation of the change it followed, never that
  # change's own id, so it has to be resolved back to the change holding it.
  defp parent_of(deps, changes) do
    Enum.find_value(deps, fn {peer, counter} ->
      changes
      |> Enum.filter(&(&1.peer == peer and &1.counter <= counter))
      |> Enum.max_by(& &1.counter, fn -> nil end)
      |> case do
        nil -> nil
        change -> change_id(change.peer, change.counter)
      end
    end)
  end

  defp change_row(change, changes) do
    {actor, group} = decode_message(change.message)

    %{
      id: change_id(change.peer, change.counter),
      parent_id: parent_of(change.deps, changes),
      kind: change_kind(actor),
      actor: actor,
      operation: %{ops: Enum.map(change.ops, &Map.from_struct/1)},
      metadata: %{group: group},
      created_at: change.timestamp * 1000,
      buffer_version: change.counter,
      lamport: change.lamport
    }
  end

  defp change_id(peer, counter), do: "#{peer}@#{counter}"

  # The kind a reader cares about: where the text came from, not which Loro
  # container it landed in.
  defp change_kind(%{"id" => "system:buffer"}), do: "root"
  defp change_kind(%{"id" => "system:reload"}), do: "gap"
  defp change_kind(%{"id" => "system:resync"}), do: "gap"
  defp change_kind(_), do: "edit"

  defp decode_message(message) do
    case Jason.decode(message || "") do
      {:ok, %{"actor" => actor} = m} -> {actor, m["group"]}
      _ -> {%{"id" => "unknown", "kind" => "unknown"}, nil}
    end
  end

  @doc """
  An anchor on a byte position: an opaque token that keeps naming the same
  place while the text around it changes.

  A byte offset read now and used later is wrong if anyone edited above it in
  between, which is what happens when an agent reads a buffer, thinks, and then
  edits. An anchor survives that, and survives a restart, because it names an
  operation rather than a distance from the start.

  Returns nil for a buffer whose mode records no history.
  """
  def anchor(name, pos) when pos >= 0, do: GenServer.call(via(name), {:anchor, pos})

  @doc "Where an anchor points now, or nil if it cannot be resolved."
  def anchor_pos(name, anchor) when is_binary(anchor),
    do: GenServer.call(via(name), {:anchor_pos, anchor})

  @doc """
  This buffer's version, as the token a replica hands over to ask for what it
  is missing. Opaque, and only meaningful to `updates_since/2`.
  """
  def version_token(name), do: GenServer.call(via(name), :version_token)

  @doc """
  Everything this buffer knows that a replica at `token` does not.

  Pass `nil` for a replica that knows nothing. The bytes are what `merge/2`
  takes, and they are the same bytes the log holds, so a wire and a file carry
  the history in one form.
  """
  def updates_since(name, token \\ nil),
    do: GenServer.call(via(name), {:updates_since, token})

  @doc """
  Take changes another replica made and let this buffer catch up.

  The history merges them, the rope follows, and the point stays where the
  person left it. Concurrent edits do not conflict: two replicas that exchange
  updates both ways end up with the same text.

  Returns `{:ok, changed?}`, or `{:error, reason}` when the bytes are not
  something this buffer can read.
  """
  def merge(name, bytes) when is_binary(bytes) do
    Compos.Core.Principal.check_edit!(name)
    GenServer.call(via(name), {:merge, bytes}, 30_000)
  end

  @doc "Start or resume Provenance without deleting prior history."
  def provenance_start(name, opts \\ []) do
    GenServer.call(via(name), {:provenance_start, source(opts), author(opts), opts})
  end

  @doc "Stop recording after all accepted changes are durable."
  def provenance_stop(name, opts \\ []) do
    GenServer.call(via(name), {:provenance_stop, source(opts), author(opts), opts})
  end

  @doc """
  Stop recording and drop the history: the log file and the weave. For a
  buffer whose text is a rendering of a record kept elsewhere (a chat log,
  a git diff, a PDF) the history says nothing the record does not. The
  checkpoint carries the text from here on.
  """
  def provenance_discard(name, opts \\ []) do
    GenServer.call(via(name), {:provenance_discard, source(opts), author(opts), opts})
  end

  @doc "Close the current Provenance changeset without deleting history."
  def provenance_checkpoint(name, opts \\ []) do
    GenServer.call(via(name), {:provenance_checkpoint, source(opts), author(opts), opts})
  end

  @doc "1-based logical line -> {start_byte, line_text sans newline}, clamped."
  def line_at(name, line), do: GenServer.call(via(name), {:line_at, line})

  @doc "The 1-based line and text at point, without the newline."
  def line_at_point(name), do: GenServer.call(via(name), :line_at_point)

  @doc "The 1-based line byte offset POS is on (Emacs line-number-at-pos)."
  def line_of(name, pos), do: GenServer.call(via(name), {:line_of, pos})

  def forward_char(name), do: GenServer.call(via(name), {:motion, :forward})
  def backward_char(name), do: GenServer.call(via(name), {:motion, :backward})
  def next_line(name), do: GenServer.call(via(name), {:motion, :next_line})
  def previous_line(name), do: GenServer.call(via(name), {:motion, :prev_line})
  def beginning_of_line(name), do: GenServer.call(via(name), {:motion, :bol})
  def end_of_line(name), do: GenServer.call(via(name), {:motion, :eol})
  def beginning_of_buffer(name), do: GenServer.call(via(name), {:motion, :bob})
  def end_of_buffer(name), do: GenServer.call(via(name), {:motion, :eob})

  def undo(name, opts \\ []),
    do: edit(name, {:undo, source(opts), author(opts)})

  @doc "Redo one step this buffer's undos took back; `{:error, :no_redo}` when none wait."
  def redo(name, opts \\ []),
    do: edit(name, {:redo, source(opts), author(opts)})

  @doc """
  All render inputs (text, point, mark, version, locals, overlays, hidden)
  in one read. With a win_id, point/mark/cursor geometry come from that
  window's stored point when it has one (the swapped-in window doesn't —
  it falls through to the buffer point, which is its live point).

  This reads the published row, so a render never queues behind the buffer
  it draws. It falls back to the process only in the moment between
  `start_link` and the first publish.
  """
  def render_snapshot(name, win_id \\ nil) do
    case BufferView.snapshot(name, win_id) do
      nil -> call_render_snapshot(name, win_id)
      snapshot -> snapshot
    end
  end

  defp call_render_snapshot(name, win_id),
    do: GenServer.call(via(name), {:render_snapshot, win_id})

  # per-window points: the Editor drives these on selection changes
  @doc "Install win_id's stored point/mark/goal as the buffer's and drop the entry."
  def win_point_swap_in(name, win_id), do: GenServer.call(via(name), {:wp_swap_in, win_id})

  @doc "Store the buffer's point/mark/goal under win_id (window deselected)."
  def win_point_save(name, win_id), do: GenServer.call(via(name), {:wp_save, win_id})

  def set_win_point(name, win_id, pos), do: GenServer.call(via(name), {:wp_set, win_id, pos})
  def drop_win_point(name, win_id), do: GenServer.call(via(name), {:wp_drop, win_id})

  @doc "win_id's effective point: its stored one, or the buffer point (swapped in / no entry)."
  def win_point(name, win_id), do: GenServer.call(via(name), {:wp_get, win_id})

  @doc "Request display faces without waiting for the buffer or parser. Results are published by version."
  def request_fontification(name, version, start, stop)
      when is_integer(version) and is_integer(start) and is_integer(stop) and start >= 0 and
             stop >= start do
    GenServer.cast(via(name), {:fontify, version, start, stop})
  end

  @doc """
  Display built the lines START..STOP at VERSION. The buffer sends the
  parts that no one fontified yet to `fontification-functions`.
  """
  def request_jit(name, version, start, stop)
      when is_integer(version) and is_integer(start) and is_integer(stop) and start >= 0 and
             stop >= start do
    GenServer.cast(via(name), {:jit, version, start, stop})
  end

  @doc "Forget the fontified ranges, so the next draw runs `fontification-functions` again."
  def jit_reset(name), do: GenServer.call(via(name), :jit_reset)

  @doc """
  Highlight spans from the buffer's incremental tree-sitter state ([] if the
  buffer has no ts-lang). Cached per version, shared by every client.
  """
  def ts_highlight(name), do: syntax_query(name, :highlight, [])

  @doc """
  A node and its neighbours, from the same incremental tree the highlighter
  uses. nil when the buffer has no ts-lang. Structural motion asks this
  once per keypress, so it must never reparse from scratch.
  """
  def ts_node(name, kind, start, stop, op),
    do: syntax_query(name, {:node, kind, start, stop, op}, nil)

  @doc "Every named child of one node, from the same tree ([] without ts-lang)."
  def ts_children(name, kind, start, stop),
    do: syntax_query(name, {:children, kind, start, stop}, [])

  # The buffer names its worker and its version; the caller waits on the
  # worker, so a parse holds up no one else. A worker that died gets one
  # more try, with the new worker that the buffer starts.
  defp syntax_query(name, request, default, tries \\ 2) do
    case GenServer.call(via(name), :syntax, 30_000) do
      nil ->
        default

      {pid, version} ->
        try do
          {:ok, Syntax.query(pid, version, request)}
        catch
          :exit, {:timeout, _} = reason -> exit(reason)
          :exit, _ -> :gone
        end
        |> case do
          {:ok, reply} -> reply
          :gone when tries > 1 -> syntax_query(name, request, default, tries - 1)
          :gone -> default
        end
    end
  end

  @doc """
  Break the undo chain (Emacs: any command other than undo does this).
  After a break, undo reverses the previous undos — that IS redo.
  """
  def break_undo_chain(name), do: GenServer.call(via(name), :break_undo_chain)

  @doc """
  Emacs undo-boundary: close the undo step in progress, so the edits before
  this call undo apart from the edits after it, even inside one command.
  """
  def undo_boundary(name), do: GenServer.call(via(name), :undo_boundary)

  @doc """
  Open (true) or close (false) an undo group: the edits between the two
  calls are one undo step, as one command is one step in Emacs. Opening
  closes the step before it; closing commits the group.
  """
  def undo_group(name, on?) when is_boolean(on?),
    do: GenServer.call(via(name), {:undo_group, on?})

  @doc "Write buffer to its path (or the given path). {:ok, path} | {:error, :no_path}."
  def save(name, path \\ nil), do: GenServer.call(via(name), {:save, path})

  # for buffers whose contents were written by other means (remote files):
  # the buffer counts as saved without touching the local filesystem
  def mark_saved(name), do: GenServer.call(via(name), :mark_saved)

  defp source(opts), do: Keyword.get(opts, :source, :user)

  # read in the CALLER's process: `with-edit-author` scopes the Session's
  # dictionary value, and every mutation the evaluated code makes picks it
  # up here without threading an argument through the whole call chain
  defp author(opts), do: Keyword.get(opts, :author, Process.get(:compos_edit_author))

  # every edit of the text: an agent's call does not edit the buffer of a
  # file that says what agents may do, so no change of it waits for a save
  # (Compos.Core.Principal)
  defp edit(name, msg) do
    Compos.Core.Principal.check_edit!(name)
    GenServer.call(via(name), msg)
  end

  # The text of a dormant buffer: its checkpoint holds it, or its log does.
  defp dormant_text(%{id: id}) do
    case BufferStore.load_id(id) do
      %{} = checkpoint -> checkpoint_text(checkpoint)
      nil -> ""
    end
  end

  # A checkpoint without text reads its log. A log that cannot answer is an
  # error that names the buffer and the log, never an empty text: an empty
  # answer reads exactly like an empty buffer.
  defp checkpoint_text(%{text: text}) when is_binary(text), do: text

  defp checkpoint_text(%{id: id, name: name}) do
    case BufferHistoryStore.load_text(id, 0) do
      {:ok, _weave, text} -> text
      {:error, reason} -> raise Unrestorable, name: name, reason: reason
    end
  end

  # The whole checkpoint of a dormant buffer: the file. Only the text and
  # a local too big to index are worth it; every fact is in the row.
  defp dormant(%Ref{id: id}) do
    case BufferStore.load_id(id) do
      %{} = checkpoint -> checkpoint
      nil -> %{}
    end
  end

  defp dormant(name) do
    case BufferStore.load(name) do
      %{} = checkpoint -> checkpoint
      nil -> %{}
    end
  end

  # --- server ----------------------------------------------------------------

  @impl true
  def init(opts) do
    name = Keyword.fetch!(opts, :name)
    checkpoint = read_checkpoint(Keyword.get(opts, :checkpoint))

    case checkpoint && restored_text(checkpoint) do
      {:error, reason} ->
        # Nothing was written and nothing was published: the dormant row
        # and both files stay as they are, for a later wake to try again.
        Logger.error(Exception.message(%Unrestorable{name: name, reason: reason}))
        {:stop, {:unrestorable, name, reason}}

      restored ->
        start(name, opts, checkpoint, restored)
    end
  end

  defp start(name, opts, checkpoint, restored) do
    state =
      if checkpoint do
        restored_state(checkpoint, restored)
      else
        path = Keyword.get(opts, :path)

        # `read: false` binds the buffer to the file and never reads it. A
        # viewer that reads the file itself asks for that: the browser plays
        # a video from its own route, byte range by byte range, and a read
        # here would cost the whole file in memory, again in a checkpoint,
        # and again at every later boot. See browser-file-mode.
        unread? = is_binary(path) and Keyword.get(opts, :read, true) == false

        {text, encoding} =
          cond do
            unread? ->
              {"", :utf8}

            path ->
              path
              |> then(fn path -> if File.exists?(path), do: File.read!(path), else: "" end)
              |> decode_file_bytes()

            true ->
              {Keyword.get(opts, :text, ""), :utf8}
          end

        binary_file? = encoding != :utf8

        %__MODULE__{
          name: name,
          id: new_id(),
          rope: Rope.new(text),
          path: path,
          encoding: encoding,
          read_only: binary_file? or unread?,
          locals:
            cond do
              unread? -> %{"unread-file" => true}
              binary_file? -> %{"binary-file" => true}
              true -> %{}
            end
        }
      end

    # A leading space is the Emacs convention for an internal buffer, and it
    # is the default answer. A caller that owns a visible but throwaway
    # buffer, like *Messages*, says so with :persistent.
    persistent? = Keyword.get(opts, :persistent, not String.starts_with?(name, " "))
    state = %{state | persistent: persistent?, locals: BufferView.offload_locals(state.name, state.locals)}
    state = state |> attach_provenance() |> attach_history()
    {:ok, _} = Registry.register(@registry, {:id, state.id}, state.name)
    state = state |> schedule_checkpoint() |> reset_idle_timer()

    # publish before the first caller can look: this process is registered
    # from `start_link`, so a reader can already resolve the name here
    BufferView.track(self(), state.name, state.id)
    BufferView.put(view(state))
    # a birth is metadata too: without this report meta.db had no row for a
    # buffer until its first change, so a lookup by id missed a new buffer
    unless state.discard, do: Events.broadcast_meta(state.name, %{created: true})
    {:ok, state}
  end

  # Every callback returns through these three, and they are the only place
  # the read model is written. A new callback therefore cannot forget to
  # publish, which is the whole reason the reads may trust the row.
  #
  # The ETS write lands BEFORE the GenServer sends the reply, so a caller
  # that writes and then reads always sees its own write.

  @impl true
  def handle_call(msg, from, state) do
    state = upgrade(state)
    msg |> on_call(from, state) |> published(state)
  end

  @impl true
  def handle_cast(msg, state) do
    state = upgrade(state)
    msg |> on_cast(state) |> published(state)
  end

  @impl true
  def handle_info(msg, state) do
    state = upgrade(state)
    msg |> on_info(state) |> published(state)
  end

  # A hot reload can add a field to the state map. A buffer process that
  # started before the reload still holds the old map, and the first
  # message that reads the field would stop the process. Every entry
  # point fills the field in first. Add the field to the fast-path match
  # and a line to the slow clause.
  #
  # The first clause is the steady state: a current map matches it and
  # passes through without a single Map.put_new.
  defp upgrade(
         %{narrow_range: _, log_current: _, syntax: _, syntax_edits: _, props: _} = state
       ),
       do: state

  defp upgrade(state) do
    state
    |> Map.put_new(:narrow_range, nil)
    |> Map.put_new(:log_current, false)
    |> Map.put_new(:props, %{})
    |> upgrade_syntax()
  end

  # A process from before `Compos.Core.Buffer.Syntax` holds the parser and
  # the faces itself. They are dropped: the next draw asks a worker.
  defp upgrade_syntax(%{syntax: _, syntax_edits: _} = state), do: state

  defp upgrade_syntax(state),
    do: state |> Map.drop([:ts, :fontify]) |> Map.merge(%{syntax: nil, syntax_edits: []})

  defp published({:reply, reply, state}, before),
    do: {:reply, reply, publish_and_notify(state, before)}

  defp published({:reply, reply, state, extra}, before),
    do: {:reply, reply, publish_and_notify(state, before), extra}

  defp published({:noreply, state}, before),
    do: {:noreply, publish_and_notify(state, before)}

  defp published({:noreply, state, extra}, before),
    do: {:noreply, publish_and_notify(state, before), extra}

  defp published(other, _before), do: other

  defp publish_and_notify(state, before) do
    state = publish(state, before)
    notify_meta(state, before)

    if state.hidden != before.hidden do
      Events.broadcast_editor(:locals)
      broadcast(state, state.point, "", 0, :locals)
    end

    state
  end

  # The fields the view holds. An untouched field is the SAME term, so a
  # message that only reads costs one pointer comparison each and writes
  # nothing.
  @view_fields ~w(name id rope bin version saved_version path read_only
                  point mark locals overlays overlay_gen hidden props narrow_range win_points
                  syntax syntax_edits persistent discard dirty)a

  # The facts a listing reads. A change to one is a `buffer_meta`
  # broadcast holding only what changed (`Events.broadcast_meta/2`). A text
  # edit moves marker locals with it, so locals count only when the text
  # stayed, and a local too big to index (`BufferView.meta_local_bytes/0`)
  # is never metadata.
  @meta_fields ~w(name path read_only)a

  defp notify_meta(%{discard: true}, _before), do: :ok

  defp notify_meta(state, before) do
    diff =
      for f <- @meta_fields, Map.fetch!(state, f) !== Map.fetch!(before, f),
          into: %{},
          do: {f, Map.fetch!(state, f)}

    diff = if state.name != before.name, do: Map.put(diff, :was, before.name), else: diff

    modified = state.version != state.saved_version
    was_modified = before.version != before.saved_version
    diff = if modified != was_modified, do: Map.put(diff, :modified, modified), else: diff

    locals = meta_locals(state, before)
    diff = if map_size(locals) > 0, do: Map.put(diff, :locals, locals), else: diff

    if map_size(diff) > 0, do: Events.broadcast_meta(state.name, diff)
    :ok
  end

  defp meta_locals(%{version: v}, %{version: w}) when v != w, do: %{}
  defp meta_locals(%{locals: now}, %{locals: was}) when now === was, do: %{}

  defp meta_locals(%{locals: now}, %{locals: was}) do
    limit = BufferView.meta_local_bytes()

    set =
      for {k, v} <- now, Map.get(was, k) !== v, :erlang.external_size(v) <= limit,
          into: %{},
          do: {k, v}

    for k <- Map.keys(was), not Map.has_key?(now, k), into: set, do: {k, nil}
  end

  # A killed buffer publishes nothing more: the kill forgot its row, and a
  # late write must not put the row back for the moment before it dies.
  defp publish(%{discard: true} = state, _before), do: state

  defp publish(state, before) do
    if Enum.any?(@view_fields, &(Map.fetch!(state, &1) != Map.fetch!(before, &1))),
      do: BufferView.put(view(state))

    state
  end

  # `bin` rides along only when this process already flattened the rope for
  # its own sake. It is never flattened to publish: a buffer nobody displays
  # must not pay O(n) per edit, and a reader can flatten the published rope
  # in its own process.
  defp view(state) do
    %{
      name: state.name,
      id: state.id,
      live: true,
      # what the row of a stopped buffer becomes: nothing for a buffer that
      # keeps no checkpoint or was killed; the checkpoint's facts otherwise,
      # from the file when the last change never reached it
      persistent: state.persistent,
      discard: state.discard,
      dirty: state.dirty,
      rope: state.rope,
      bin: state.bin,
      size: Rope.byte_size(state.rope),
      version: state.version,
      modified: state.version != state.saved_version,
      path: state.path,
      read_only: state.read_only,
      # Clamped here for the same reason `on_call(:point, ...)` clamps: point
      # never stands outside the buffer, and a redraw that shortens the text
      # leaves it there. Nearly every reader takes point from this row now, so
      # publishing the raw value would route around that guarantee.
      point: clamp(state.point, state),
      mark: state.mark && clamp(state.mark, state),
      locals: state.locals,
      # the RAW tag maps: flattening them costs a concat and a sort, and a
      # write must not pay for a shape only a reader wants. An edit adjusts
      # every range, so this would otherwise run on every keystroke instead
      # of on every render. `BufferView` flattens, in the reading process.
      overlays: state.overlays,
      overlay_gen: state.overlay_gen,
      hidden: state.hidden,
      props: state.props,
      narrow_range: state.narrow_range,
      win_points: state.win_points,
      syntax: state.syntax,
      syntax_edits: state.syntax_edits,
      edit_positions: Map.get(state, :edit_positions, [])
    }
  end

  defp track_edit_pos(state, pos) do
    entries = [{state.version, pos} | Map.get(state, :edit_positions, [])]
    Map.put(state, :edit_positions, Enum.take(entries, 64))
  end

  defp on_cast({:fontify, version, start, stop}, state) do
    state = if version == state.version, do: ensure_syntax(state), else: state

    case state.syntax do
      %{pid: _} = syntax when version == state.version -> Syntax.fontify(syntax, version, start, stop)
      _ -> :ok
    end

    {:noreply, state}
  end

  defp on_cast(:touch, state), do: {:noreply, touch_state(state)}

  defp on_cast({:jit, version, start, stop}, state) do
    stop = min(stop, Rope.byte_size(state.rope))

    case version == state.version and JitLock.gaps(state.props, start, stop) do
      gaps when is_list(gaps) and gaps != [] ->
        JitLock.dispatch(state.name, version, gaps)
        props = Enum.reduce(gaps, state.props, fn {s, e}, p -> JitLock.mark(p, s, e, version) end)
        {:noreply, %{state | props: props}}

      _ ->
        {:noreply, state}
    end
  end

  defp on_info(:checkpoint, state),
    do: {:noreply, %{write_checkpoint(state) | checkpoint_timer: nil}}

  defp on_info({:idle_timeout, generation}, state) do
    BufferStore.idle_expired(state.name, state.id, generation)
    {:noreply, %{state | idle_timer: nil}}
  end

  # BufferView restarted with an empty table and asked for our row back.
  # `publish/2` writes only what changed, so the row has to be forced.
  defp on_info(:republish_view, state) do
    state = %{state | locals: BufferView.offload_locals(state.name, state.locals)}
    Process.delete({BufferView, :big, state.name})
    BufferView.track(self(), state.name, state.id)
    BufferView.put(view(state))
    {:noreply, state}
  end

  # The worker crashed. The text is not its work, so nothing here changes,
  # and the next question starts a new worker.
  defp on_info({:DOWN, ref, :process, _pid, _reason}, %{syntax: %{ref: ref}} = state),
    do: {:noreply, %{state | syntax: nil, syntax_edits: []}}

  defp on_info(_, state), do: {:noreply, state}

  @impl true
  def terminate(_reason, %{discard: true} = state) do
    BufferView.forget(state.name)
    flush_provenance(state)
    :ok
  end

  # The row is not dropped here: the read model rewrites it as the dormant
  # row of the checkpoint this writes, when it sees the process go.
  def terminate(_reason, state), do: write_checkpoint(state)

  defp on_call(:text, _from, state) do
    {text, state} = fetch_text(state)
    {:reply, text, state}
  end

  defp on_call(:id, _from, state), do: {:reply, state.id, state}
  defp on_call(:name, _from, state), do: {:reply, state.name, state}

  defp on_call(:byte_size, _from, state), do: {:reply, Rope.byte_size(state.rope), state}
  defp on_call(:version, _from, state), do: {:reply, state.version, state}
  defp on_call(:path, _from, state), do: {:reply, state.path, state}
  # Point never stands outside the buffer. A redraw can replace a list's
  # text with a shorter one while point stays where it was, and every
  # reader that turns point into a byte range then asks for bytes that are
  # not there. wp_get and every setter clamp; so does this, and so does the
  # published row, which is where nearly every reader now takes it from.
  defp on_call(:point, _from, state), do: {:reply, clamp(state.point, state), state}
  defp on_call(:persistent?, _from, state), do: {:reply, state.persistent, state}

  defp on_call(:checkpoint_now, _from, state), do: {:reply, :ok, write_checkpoint(state)}

  defp on_call(:eviction_info, _from, state),
    do: {:reply, %{id: state.id, idle_gen: state.idle_gen, locals: state.locals}, state}

  defp on_call({:prepare_evict, generation}, _from, state) do
    if state.idle_gen == generation,
      do: {:reply, true, write_checkpoint(state)},
      else: {:reply, false, state}
  end

  defp on_call(:discard, _from, state), do: {:reply, :ok, %{state | discard: true}}

  defp on_call({:rename, new_name, new_path}, _from, state) do
    case Registry.register(@registry, new_name, state.id) do
      {:ok, _} ->
        Registry.unregister(@registry, state.name)
        old = state.name
        if is_map(state.syntax), do: Syntax.rename(state.syntax, new_name)
        locals = BufferView.move_big(old, new_name, state.locals)
        # the row moves with the name; the name it leaves keeps no row
        BufferView.forget(old)
        state = %{state | name: new_name, path: new_path, locals: locals} |> checkpoint_later() |> touch_state()
        state = write_checkpoint(state)
        BufferStore.renamed(old, new_name)
        {:reply, :ok, state}

      {:error, {:already_registered, _}} ->
        {:reply, {:error, :already_exists}, state}
    end
  end

  # The buffer keeps its process and forgets its path. A save after this
  # has no path to write, so a buffer that adopted a file by mistake
  # (a chat given (buffer-save! PATH)) stops writing there.
  defp on_call(:detach, _from, state) do
    state = %{state | path: nil} |> touch_state() |> checkpoint_later()
    state = write_checkpoint(state)
    Events.broadcast_editor(:locals)
    broadcast(state, state.point, "", 0, :locals)
    {:reply, :ok, state}
  end

  defp on_call(:modified?, _from, state),
    do: {:reply, state.version != state.saved_version, state}

  defp on_call(:saved_version, _from, state), do: {:reply, state.saved_version, state}

  # a jump (a click, goto-char) ends a run of line motions: the next C-n
  # takes its column from where point now stands (Emacs: last-command)
  defp on_call({:goto, pos}, _from, state),
    do:
      {:reply, :ok,
       state
       |> Map.put(:point, clamp(pos, state))
       |> Map.put(:goal_col, nil)
       |> checkpoint_later()}

  defp on_call(:mark, _from, state), do: {:reply, state.mark, state}

  defp on_call(:read_only?, _from, state), do: {:reply, state.read_only, state}

  defp on_call({:set_read_only, bool}, _from, state),
    do: {:reply, :ok, state |> Map.put(:read_only, bool) |> checkpoint_later()}

  defp on_call({:set_locals, locals}, _from, state) do
    offloaded = BufferView.offload_locals(state.name, locals, state.locals)
    merged = Map.merge(state.locals, offloaded)

    # A local that holds its value is not a change. The broadcast is a
    # frame refresh and a render, and a list redraws its locals on every
    # tick: answer the write that says nothing with nothing.
    if merged == state.locals and not Map.has_key?(locals, "ts-lang") do
      {:reply, :ok, state}
    else
      state = %{state | locals: merged}

      state = if Map.has_key?(locals, "ts-lang"), do: drop_syntax(state), else: state

      Events.broadcast_editor(:locals)
      broadcast(state, state.point, "", 0, :locals)
      {:reply, :ok, checkpoint_later(state)}
    end
  end

  # A local that already holds VAL is not a change, as for :set_locals: no
  # broadcast, no frame refresh, no checkpoint. A chat wake rewrites a dozen
  # locals with the value they hold, and each write cost a refresh.
  defp on_call({:set_local, key, val}, _from, state)
       when key != "ts-lang" and :erlang.is_map_key(key, state.locals) and
              :erlang.map_get(key, state.locals) === val do
    {:reply, :ok, state}
  end

  defp on_call({:set_local, key, val}, _from, state) do
    stored = BufferView.store_big(state.name, key, val, Map.get(state.locals, key))
    state = %{state | locals: Map.put(state.locals, key, stored)}
    state = if key == "ts-lang", do: drop_syntax(state), else: state
    # Locals feed rendering ('style, mode-name, 'render-blocks) and
    # persistence. The editor firehose reaches the Desktop; the buffer's own
    # channel reaches every frame that shows the buffer, so views repaint
    # when a local is the ONLY thing that changed — an async render chain
    # ends exactly that way. The :locals source is unknown to every reactor
    # whitelist, so the phantom change triggers no rules.
    Events.broadcast_editor(:locals)
    broadcast(state, state.point, "", 0, :locals)
    {:reply, :ok, checkpoint_later(state)}
  end

  defp on_call({:get_local, key}, _from, state),
    do: {:reply, BufferView.big_value(Map.get(state.locals, key)), state}

  defp on_call(:locals, _from, state),
    do: {:reply, BufferView.resolve_locals(state.name, state.locals), state}

  defp on_call({:read_metadata, fields, keys}, _from, state) do
    view = view(state)
    values =
      Enum.map(fields, &Map.get(view, &1)) ++
        Enum.map(keys, &BufferView.big_value(Map.get(state.locals, &1)))
    {:reply, values, state}
  end

  defp on_call({:set_overlays, tag, ranges}, _from, state) do
    ranges = Enum.sort_by(ranges, &elem(&1, 0))

    # the same ranges again paint the same pixels: no change, no refresh
    if Itree.to_list(Map.get(state.overlays, tag)) == ranges do
      {:reply, :ok, state}
    else
      {:reply, :ok, repainted(state, Map.put(state.overlays, tag, Itree.from_list(ranges)))}
    end
  end

  # jit-lock paints one range at a time: an overlay that starts inside
  # START..STOP belongs to that range and goes; every other one stays.
  #
  # The positions are for VERSION. After an edit they name other bytes, so
  # the paint goes nowhere. The buffer takes the `fontified` mark off the
  # text of that paint, where the text is now, and the next draw asks for
  # that text again and for no other.
  defp on_call({:set_overlays_range, _tag, start, _stop, _ranges, version}, _from, state)
       when is_integer(version) and version != state.version do
    state = %{state | props: JitLock.forget_request(state.props, version, start)}
    {:reply, :stale, redrawn(state)}
  end

  defp on_call({:set_overlays_range, tag, start, stop, ranges, _version}, _from, state) do
    ranges = Enum.sort_by(ranges, &elem(&1, 0))
    {removed, kept} = Itree.remove_between(Map.get(state.overlays, tag), start, stop)

    if removed == ranges do
      {:reply, :ok, state}
    else
      tree = Enum.reduce(ranges, kept, fn {s, e, f}, t -> Itree.insert(t, s, e, f) end)
      {:reply, :ok, repainted(state, Map.put(state.overlays, tag, tree))}
    end
  end

  defp on_call({:clear_overlays, :all}, _from, state),
    do: {:reply, :ok, %{state | overlays: %{}, overlay_gen: state.overlay_gen + 1}}

  defp on_call({:clear_overlays, tag}, _from, state) do
    {:reply, :ok,
     %{
       state
       | overlays: Map.delete(state.overlays, tag),
         overlay_gen: state.overlay_gen + 1
     }}
  end

  defp on_call(:overlays, _from, state), do: {:reply, all_overlays(state), state}

  defp on_call({:overlays, tag}, _from, state),
    do: {:reply, Itree.to_list(Map.get(state.overlays, tag)), state}

  defp on_call(:overlay_gen, _from, state), do: {:reply, state.overlay_gen, state}

  # A reset moves overlay_gen, which is in the Display row key, so every
  # view builds its lines again and asks for them again.
  defp on_call(:jit_reset, _from, state) do
    state = %{state | props: JitLock.forget(state.props)}
    {:reply, :ok, redrawn(state)}
  end

  defp on_call({:put_text_property, start, stop, prop, value}, _from, state) do
    {start, stop} = clamp_range(start, stop, state)
    {:reply, :ok, %{state | props: TextProps.put(state.props, start, stop, prop, value)}}
  end

  defp on_call({:remove_text_properties, start, stop, props}, _from, state) do
    {start, stop} = clamp_range(start, stop, state)
    {:reply, :ok, %{state | props: TextProps.remove(state.props, start, stop, props)}}
  end

  defp on_call(:props, _from, state), do: {:reply, state.props, state}

  # an empty range list drops the tag: an owner with nothing folded costs
  # nothing to union
  defp on_call({:set_hidden, tag, []}, _from, state) do
    state =
      state
      |> Map.put(:hidden, Map.delete(state.hidden, tag))
      |> checkpoint_later()

    {:reply, :ok, state}
  end

  defp on_call({:set_hidden, tag, ranges}, _from, state) do
    state =
      state
      |> Map.put(:hidden, Map.put(state.hidden, tag, hidden_tree(Enum.sort(ranges))))
      |> checkpoint_later()

    {:reply, :ok, state}
  end

  defp on_call({:hidden, :all}, _from, state), do: {:reply, hidden_union(state), state}

  defp on_call({:hidden, tag}, _from, state),
    do: {:reply, hidden_pairs(Map.get(state.hidden, tag)), state}

  defp on_call({:clear_hidden, :all}, _from, state),
    do: {:reply, :ok, state |> Map.put(:hidden, %{}) |> checkpoint_later()}

  defp on_call({:clear_hidden, tag}, _from, state),
    do:
      {:reply, :ok,
       state |> Map.put(:hidden, Map.delete(state.hidden, tag)) |> checkpoint_later()}

  defp on_call({:narrow, start, stop}, _from, state) do
    size = Rope.byte_size(state.rope)
    start = start |> max(0) |> min(size)
    stop = stop |> max(start) |> min(size)
    range = if start < stop, do: {start, stop}, else: nil
    {:reply, :ok, %{state | narrow_range: range}}
  end

  defp on_call(:widen, _from, state), do: {:reply, :ok, %{state | narrow_range: nil}}

  defp on_call(:narrow_range, _from, state), do: {:reply, state.narrow_range, state}

  # read-only blocks :user mutations only — programmatic sources (:editor,
  # :process, agents) are the inhibit-read-only path (dired regenerates its
  # own read-only buffer this way)
  defp on_call({:insert, _, :user, _}, _f, %{read_only: true} = s), do: ro(s)
  defp on_call({:append, _, :user, _}, _f, %{read_only: true} = s), do: ro(s)
  defp on_call({:insert_at, _, _, :user, _, _locals}, _f, %{read_only: true} = s), do: ro(s)
  defp on_call({:delete_range, _, _, :user, _}, _f, %{read_only: true} = s), do: ro(s)
  defp on_call({:replace_range, _, _, _, :user, _}, _f, %{read_only: true} = s), do: ro(s)
  defp on_call({:replace_range, _, _, _, :user, _, _}, _f, %{read_only: true} = s), do: ro(s)
  defp on_call({:delete_char, _, :user, _}, _f, %{read_only: true} = s), do: ro(s)

  defp on_call({:line_of, pos}, _from, state) do
    {:reply, Rope.byte_to_line(state.rope, clamp(pos, state)) + 1, state}
  end

  defp on_call(:line_at_point, _from, state) do
    rope = state.rope
    line = Rope.byte_to_line(rope, clamp(state.point, state)) + 1
    count = Rope.line_count(rope)
    start = Rope.line_to_byte(rope, line - 1)
    stop = if line == count, do: Rope.byte_size(rope), else: Rope.line_to_byte(rope, line)
    text = rope |> Rope.slice(start, stop - start) |> String.trim_trailing("\n")
    {:reply, {line, text}, state}
  end

  defp on_call({:line_at, line}, _from, state) do
    rope = state.rope
    count = Rope.line_count(rope)
    line = line |> max(1) |> min(count)
    s = Rope.line_to_byte(rope, line - 1)
    e = if line == count, do: Rope.byte_size(rope), else: Rope.line_to_byte(rope, line)
    {:reply, {s, rope |> Rope.slice(s, e - s) |> String.trim_trailing("\n")}, state}
  end

  defp on_call({:set_mark, nil}, _from, state),
    do: {:reply, :ok, state |> Map.put(:mark, nil) |> checkpoint_later()}

  defp on_call({:set_mark, pos}, _from, state),
    do: {:reply, :ok, state |> Map.put(:mark, clamp(pos, state)) |> checkpoint_later()}

  defp on_call({:insert, text, src, author}, _from, state) do
    # do_insert's point adjustment already advances point past the insertion
    {:reply, :ok,
     state |> do_insert(state.point, text, src, author) |> touch_state() |> checkpoint_later()}
  end

  defp on_call({:append, text, src, author}, _from, state) do
    {:reply, :ok,
     state
     |> do_insert(Rope.byte_size(state.rope), text, src, author)
     |> touch_state()
     |> checkpoint_later()}
  end

  defp on_call({:insert_at, pos, text, src, author, locals}, _from, state) do
    # locals first: do_insert broadcasts, and the frame it paints must
    # already see them
    offloaded = BufferView.offload_locals(state.name, locals, state.locals)
    state = %{state | locals: Map.merge(state.locals, offloaded)}

    {:reply, :ok,
     state |> do_insert(pos, text, src, author) |> touch_state() |> checkpoint_later()}
  end

  defp on_call({:insert_at_local, local, text, src, author}, _from, state) do
    size = Rope.byte_size(state.rope)
    pos = min(Map.get(state.locals, local) || size, size)
    new_pos = pos + Kernel.byte_size(text)

    state =
      case marker_type(state, local) do
        # a declared marker moves inside do_insert, before the broadcast —
        # setting it here too would move it twice
        :advance ->
          do_insert(state, pos, text, src, author)

        :stay ->
          state |> do_insert(pos, text, src, author) |> put_local_state(local, new_pos)

        # an undeclared local moves by hand, before the insert: the frame
        # the broadcast paints must not see a stale position
        nil ->
          %{state | locals: Map.put(state.locals, local, new_pos)}
          |> do_insert(pos, text, src, author)
      end

    {:reply, new_pos, state |> touch_state() |> checkpoint_later()}
  end

  defp on_call({:declare_marker_local, local, type}, _from, state) do
    decl =
      (Map.get(state.locals, "marker-locals") || [])
      |> marker_pairs()
      |> List.keystore(local, 0, {local, type})
      |> Enum.flat_map(fn {n, t} -> [{:sym, n}, {:sym, to_string(t)}] end)

    {:reply, :ok,
     %{state | locals: Map.put(state.locals, "marker-locals", decl)} |> checkpoint_later()}
  end

  defp on_call({:delete_range, pos, len, src, author}, _from, state) do
    size = Rope.byte_size(state.rope)

    if pos < 0 or len < 0 or pos + len > size do
      # Invalid editor metadata must fail the operation, not the buffer
      # process. A crashed buffer disappears from desktop persistence and a
      # stale window can otherwise resurrect its name as an empty shell.
      {:reply, {:error, :out_of_bounds}, state}
    else
      {:reply, :ok,
       state |> do_delete(pos, len, src, author) |> touch_state() |> checkpoint_later()}
    end
  end

  defp on_call({:replace_range, pos, len, text, src, author}, from, state),
    do: on_call({:replace_range, pos, len, text, src, author, nil}, from, state)

  defp on_call({:replace_range, pos, len, text, src, author, expected_version}, _from, state) do
    size = Rope.byte_size(state.rope)

    cond do
      is_integer(expected_version) and state.version != expected_version ->
        {:reply, {:error, :conflict}, state}

      pos < 0 or len < 0 or pos + len > size ->
        {:reply, {:error, :out_of_bounds}, state}

      # the rope holds UTF-8 only: raw bytes fail the edit, not the buffer
      not String.valid?(text) ->
        {:reply, {:error, :invalid_text}, state}

      true ->
        # one snapshot for the pair: the whole replacement is one undo step
        state = close_undo_step(state)
        state = if len > 0, do: do_delete(state, pos, len, src, author, false), else: state
        state = if text != "", do: do_insert(state, pos, text, src, author, false), else: state
        # never a self-insert run: the next typed char starts its own undo step
        state = %{state | insert_run: 0}
        # The pair is one step, so it closes here rather than between its halves.
        state = if batchable?(src), do: state, else: settle(state)
        {:reply, :ok, state |> touch_state() |> checkpoint_later()}
    end
  end

  defp on_call({:delete_char, n, src, author}, _from, state) do
    {text, state} = fetch_text(state)

    {pos, len} =
      if n >= 0 do
        {state.point, chars_len(text, state.point, n)}
      else
        start = back_up(text, state.point, -n)
        {start, state.point - start}
      end

    deleted = binary_part(text, pos, len)
    state = do_delete(state, pos, len, src, author)
    {:reply, {:ok, deleted}, state |> Map.put(:point, pos) |> touch_state() |> checkpoint_later()}
  end

  defp on_call(:authors, _from, state),
    do: {:reply, resolve_spans(state.authors, state.origins), state}

  defp on_call(:author_fold, _from, state),
    do: {:reply, %{spans: state.authors, origins: state.origins}, state}

  defp on_call(:author_lines, _from, state) do
    {text, state} = fetch_text(state)
    {:reply, line_rows(text, state.authors, state.origins), state}
  end

  defp on_call(:edit_log, _from, state), do: {:reply, state.edit_log, state}

  defp on_call({:map_since, v, byte}, _from, state),
    do: {:reply, Authorship.map_through(state.edit_log, state.version, v, byte), state}

  defp on_call(:provenance, _from, state) do
    state = flush_provenance(state)
    {:reply, state.provenance, state}
  end

  defp on_call(:history, _from, state) do
    state = state |> flush_provenance() |> close_undo_step()
    {:reply, state.history, state}
  end

  defp on_call({:anchor, pos}, _from, state) do
    {:reply, take_anchor(state, pos), state}
  end

  defp on_call({:anchor_pos, anchor}, _from, state) do
    {:reply, read_anchor(state, anchor), state}
  end

  defp on_call(:version_token, _from, state) do
    state = state |> flush_provenance() |> close_undo_step()
    {:reply, state.history && History.version(state.history), state}
  end

  defp on_call({:updates_since, _token}, _from, %{history: nil} = state),
    do: {:reply, {:error, :no_history}, state}

  defp on_call({:updates_since, token}, _from, state) do
    # Close the open change first: a replica must never be told about work
    # this buffer has not finished writing.
    state = state |> flush_provenance() |> close_undo_step()

    reply =
      case token do
        nil -> History.export_all(state.history)
        from -> History.export_updates(state.history, from)
      end

    {:reply, reply, state}
  end

  defp on_call({:merge, _bytes}, _from, %{history: nil} = state),
    do: {:reply, {:error, :no_history}, state}

  defp on_call({:merge, bytes}, _from, state) do
    # Our own work closes before theirs arrives, so the merge cannot fold a
    # half-written local change together with a remote one.
    state = state |> flush_provenance() |> close_undo_step()
    {before, state} = fetch_text(state)

    case History.import(state.history, bytes) do
      {:error, reason} ->
        Logger.error("merge refused in #{state.name}: #{inspect(reason)}")
        {:reply, {:error, reason}, state}

      _len ->
        state = apply_history_text(state, merge_actor(state), :remote)
        {text, state} = fetch_text(state)

        # Their change is already committed on the replica that made it, so
        # this only puts the bytes in our log.
        state = persist_history(state)
        {:reply, {:ok, text != before}, checkpoint_later(state)}
    end
  end

  defp on_call({:provenance_start, src, author, opts}, _from, state) do
    state = flush_provenance(state)
    actor = resolve_actor(author, src)
    policy_source = policy_of(opts)

    state = %{
      state
      | provenance: %{state.provenance | enabled: true, policy_source: policy_source, gap: false}
    }

    # Edits made while recording was off never reached the history, so it is
    # behind the rope. One change bridges the interval, attributed to whoever
    # started recording rather than to whoever typed: nobody recorded that.
    {text, state} = fetch_text(state)

    state =
      state
      |> mirror_update(text)
      |> claim(%{actor | id: "system:gap", kind: "system"})
      |> commit_history()

    {:reply, :ok, checkpoint_later(state)}
  end

  defp on_call({:provenance_stop, _src, _author, opts}, _from, state) do
    state = flush_provenance(state)
    policy_source = policy_of(opts)

    if policy_source == "mode" and state.provenance.policy_source == "user" do
      {:reply, :ok, state}
    else
      # Everything recorded so far is committed and on disk before recording
      # stops, so stopping never loses the work behind it.
      state = settle(state)

      state = %{
        state
        | provenance: %{state.provenance | enabled: false, policy_source: policy_source}
      }

      {:reply, :ok, checkpoint_later(state)}
    end
  end

  # A mode's discard yields to a user's explicit policy the way a mode's
  # stop does. Otherwise: recording off, weave gone, log file gone. The
  # next checkpoint carries the text, because nothing mirrors it any more.
  defp on_call({:provenance_discard, _src, _author, opts}, _from, state) do
    policy_source = policy_of(opts)

    if policy_source == "mode" and state.provenance.policy_source == "user" do
      {:reply, :ok, state}
    else
      state = flush_provenance(state)
      BufferHistoryStore.forget(state.id)

      state = %{
        state
        | provenance: %{state.provenance | enabled: false, policy_source: policy_source},
          history: nil,
          history_persisted: nil,
          log_current: false
      }

      {:reply, :ok, checkpoint_later(state)}
    end
  end

  defp on_call({:provenance_checkpoint, _src, _author, _opts}, _from, state) do
    if state.provenance.enabled,
      do: {:reply, :ok, state |> settle() |> checkpoint_later()},
      else: {:reply, {:error, :not_recording}, state}
  end

  defp on_call({:motion, motion}, _from, state) do
    {text, state} = fetch_text(state)

    state =
      if motion in [:next_line, :prev_line] do
        # goal column: crossing a short line must not lose the column. The
        # column counts graphemes, not bytes: a byte column lands inside a
        # multibyte character on a line of CJK or emoji.
        {bol, _} = Text.line_bounds(text, state.point)

        %{
          state
          | goal_col: state.goal_col || String.length(binary_part(text, bol, state.point - bol))
        }
      else
        %{state | goal_col: nil}
      end

    point = apply_motion(motion, text, state.point, state.goal_col)

    # line motion may not land inside a fold — keep going in the same
    # direction; if the fold runs to a buffer edge, stay where we were.
    # Every tag's ranges hide, so motion reads the union.
    hidden = hidden_union(state)

    point =
      if motion in [:next_line, :prev_line] and in_hidden?(point, hidden),
        do: skip_hidden(motion, text, point, state.goal_col, hidden, state.point),
        else: point

    # An embedded image replaces its backing URL in the display. Treat that
    # range as one cursor position too, so line/character motion cannot spend
    # keypresses walking through invisible URL bytes.
    point = snap_atomic_overlay(point, motion, state)

    {:reply, point, state |> Map.put(:point, point) |> checkpoint_later()}
  end

  # One undo tree per buffer: every actor that writes content - the user, an
  # agent, an editor command - lands on the same "user" scope. C-/ walks back
  # through all of it, agent text included, the way Emacs keeps a single undo
  # list for a buffer.
  #
  # The Emacs model survives on top of that. A run of consecutive undos keeps
  # walking back; any other command breaks the run, after which undo replays
  # the undos, which is Emacs's redo.
  defp on_call({:undo, src, author}, _from, state) do
    actor = resolve_actor(author, src)

    if state.history == nil do
      {:reply, {:error, :no_undo}, state}
    else
      # Close the open step, so the work being undone is a complete change.
      state = state |> close_undo_step() |> ensure_undo_actor(actor)
      id = undo_scope(actor)

      case undo_or_redo(state, id) do
        {:ok, _} ->
          state = state |> apply_history_text(actor) |> Map.put(:undo_run, true)
          {:reply, :ok, checkpoint_later(state)}

        :none ->
          {:reply, {:error, :no_undo}, state}

        {:error, reason} ->
          Logger.error("undo failed for #{state.name}: #{inspect(reason)}")
          {:reply, {:error, :no_undo}, state}
      end
    end
  end

  # Redo only: it replays what undo took back and never undoes. The run stays
  # open, so an undo after it takes the redo back again.
  defp on_call({:redo, src, author}, _from, state) do
    actor = resolve_actor(author, src)

    if state.history == nil do
      {:reply, {:error, :no_redo}, state}
    else
      state = state |> close_undo_step() |> ensure_undo_actor(actor)
      id = undo_scope(actor)
      {_undos, redos} = History.undo_count(state.history, id)

      case redos > 0 and result(History.redo(state.history, id)) do
        {:ok, _} ->
          state = state |> apply_history_text(actor) |> Map.put(:undo_run, true)
          {:reply, :ok, checkpoint_later(state)}

        {:error, reason} ->
          Logger.error("redo failed for #{state.name}: #{inspect(reason)}")
          {:reply, {:error, :no_redo}, state}

        _ ->
          {:reply, {:error, :no_redo}, state}
      end
    end
  end

  # everything the renderer needs, in one round trip; line geometry is
  # O(log n) rope lookups, not text scans
  defp on_call({:render_snapshot, win_id}, _from, state) do
    blocks_mode? =
      Map.get(state.locals, "render-mode") == "blocks" and
        case Map.get(state.locals, "render-blocks") do
          [_ | _] -> true
          other -> BufferView.big_ref?(other)
        end

    {text, state} =
      if blocks_mode?, do: {Map.get(state, :bin) || "", state}, else: fetch_text(state)

    {point, mark} =
      case win_id && state.win_points[win_id] do
        # undo swaps the rope wholesale under stored points — clamp on read
        %{point: p, mark: m} -> {clamp(p, state), m && clamp(m, state)}
        nil -> {state.point, state.mark}
      end

    cursor_line = Rope.byte_to_line(state.rope, point)

    {:reply,
     %{
       text: text,
       size: Rope.byte_size(state.rope),
       rope: state.rope,
       edit_positions: Map.get(state, :edit_positions, []),
       fontification: Syntax.faces(state),
       point: point,
       mark: mark,
       version: state.version,
       modified: state.version != state.saved_version,
       locals: BufferView.resolve_locals(state.name, state.locals),
       overlays: if(blocks_mode?, do: [], else: all_overlays(state)),
       overlay_gen: state.overlay_gen,
       hidden: if(blocks_mode?, do: [], else: hidden_union(state)),
       narrow_range: state.narrow_range,
       path: state.path,
       read_only: state.read_only,
       total_lines: Rope.line_count(state.rope),
       cursor_line: cursor_line,
       line: cursor_line + 1,
       col: point - Rope.line_to_byte(state.rope, cursor_line)
     }, state}
  end

  defp on_call({:wp_swap_in, win_id}, _from, state) do
    case state.win_points[win_id] do
      nil ->
        # first display in this window: it inherits the buffer point
        {:reply, :ok, state}

      %{point: p, mark: m, goal: g} ->
        {:reply, :ok,
         %{
           state
           | point: clamp(p, state),
             mark: m && clamp(m, state),
             goal_col: g,
             win_points: Map.delete(state.win_points, win_id)
         }}
    end
  end

  defp on_call({:wp_save, win_id}, _from, state) do
    entry = %{point: state.point, mark: state.mark, goal: state.goal_col}
    {:reply, :ok, %{state | win_points: Map.put(state.win_points, win_id, entry)}}
  end

  defp on_call({:wp_set, win_id, pos}, _from, state) do
    entry = %{point: clamp(pos, state), mark: nil, goal: nil}
    {:reply, :ok, %{state | win_points: Map.put(state.win_points, win_id, entry)}}
  end

  defp on_call({:wp_drop, win_id}, _from, state),
    do: {:reply, :ok, %{state | win_points: Map.delete(state.win_points, win_id)}}

  defp on_call({:wp_get, win_id}, _from, state) do
    case state.win_points[win_id] do
      %{point: p} -> {:reply, clamp(p, state), state}
      nil -> {:reply, state.point, state}
    end
  end

  # A hot reload can leave a question from the code before the worker in the
  # mailbox. It gets the answer of a buffer with no language: one question
  # without an answer is better than a buffer that stops.
  defp on_call(:ts_highlight, _from, state), do: {:reply, [], state}
  defp on_call({:ts_node, _kind, _s, _e, _op}, _from, state), do: {:reply, nil, state}
  defp on_call({:ts_children, _kind, _s, _e}, _from, state), do: {:reply, [], state}

  # the worker and the version to ask it for; nil without a language
  defp on_call(:syntax, _from, state) do
    state = ensure_syntax(state)

    case state.syntax do
      %{pid: pid} -> {:reply, {pid, state.version}, state}
      _ -> {:reply, nil, state}
    end
  end

  defp on_call({:undo_group, true}, _from, state) do
    state = close_undo_step(state)
    if mirroring?(state), do: History.group(state.history, true)
    {:reply, :ok, Map.put(state, :undo_group, true)}
  end

  defp on_call({:undo_group, false}, _from, state) do
    state = Map.put(state, :undo_group, false)
    state = close_undo_step(state)
    if mirroring?(state), do: History.group(state.history, false)
    {:reply, :ok, state}
  end

  defp on_call(:break_undo_chain, _from, state),
    do: {:reply, :ok, %{state | undo_run: false}}

  # Emacs undo-boundary: the edits so far are one step, the edits after
  # this are the next, inside the running command's group
  defp on_call(:undo_boundary, _from, state) do
    grouped? = Map.get(state, :undo_group, false)
    state = state |> Map.put(:undo_group, false) |> close_undo_step()

    if grouped? and mirroring?(state) do
      History.group(state.history, false)
      History.group(state.history, true)
    end

    {:reply, :ok, Map.put(state, :undo_group, grouped?)}
  end

  # a save is not an edit, but the modified flag every view shows just
  # changed — repaint through the same phantom-change channel set_local
  # uses (:locals triggers no reactor rules)
  defp on_call(:mark_saved, _from, state) do
    state = %{state | saved_version: state.version}
    Events.broadcast_editor(:locals)
    broadcast(state, state.point, "", 0, :locals)
    {:reply, :ok, checkpoint_later(state)}
  end

  defp on_call({:save, override}, _from, state) do
    case override || state.path do
      nil ->
        {:reply, {:error, :no_path}, state}

      path ->
        {text, state} = fetch_text(state)
        BufferStore.atomic_write(path, encode_file_text(text, state.encoding))
        state = %{state | path: path, saved_version: state.version}
        Events.broadcast_editor(:locals)
        broadcast(state, state.point, "", 0, :locals)

        state =
          state
          |> flush_provenance()
          |> close_undo_step()
          |> persist_history()
          |> touch_state()
          |> checkpoint_later()

        {:reply, {:ok, path}, state}
    end
  end

  # The authorship fold wants one actor for the bytes that arrived. The change
  # itself carries the actor who really wrote it, so the fold says "elsewhere"
  # and the history says who.
  defp merge_actor(_state),
    do: local_actor("system:remote", "system", "remote", :merge)

  defp policy_of(opts), do: Keyword.get(opts, :policy_source, "user")

  # The document led, so the rope follows. Comparing the two texts gives one
  # contiguous replacement that always reaches the right result. A step that
  # touched separate regions produces a wider span than it strictly changed,
  # which costs precision in the authorship fold and nothing in the text.
  defp apply_history_text(state, actor, src \\ :undo) do
    {old, state} = fetch_text(state)

    case History.text(state.history) do
      {:error, reason} ->
        Logger.error("could not read the history in #{state.name}: #{inspect(reason)}")
        state

      new ->
        case text_delta(old, new) do
          nil -> state
          {pos, removed, inserted} -> rewrite(state, actor, pos, removed, inserted, src)
        end
    end
  end

  defp rewrite(state, actor, pos, removed, inserted, src) do
    rope = if removed > 0, do: Rope.delete(state.rope, pos, removed), else: state.rope
    rope = if inserted != "", do: Rope.insert(rope, pos, inserted), else: rope
    added = Kernel.byte_size(inserted)

    state = %{state | rope: rope, bin: nil, version: state.version + 1} |> track_edit_pos(pos)
    state = track_syntax(state, pos, pos + removed, pos + added, :reset)

    state =
      state
      |> adjust_point_delete(pos, removed)
      |> ranges_delete(pos, removed)
      |> adjust_marker_locals(marker_delete(pos, removed))
      |> adjust_point_insert(pos, added)
      |> ranges_insert(pos, added)
      |> adjust_marker_locals(marker_insert(pos, added))
      |> jit_touch(pos, pos + added)

    # An undo authors what it restores: the actor who asked for it is
    # responsible for the text coming back. A merge authors nothing new, and
    # the actor is whoever wrote the change on the replica it came from.
    {changeset, state} = open_changeset(state, actor, src)
    authors = if removed > 0, do: stamp_delete(state.authors, pos, removed), else: state.authors

    # Only stamp bytes that came back. Stamping zero of them would leave an
    # empty span behind, and an undo that only deletes leaves the surviving
    # spans exactly as their authors wrote them.
    authors =
      if added > 0,
        do: stamp_insert(authors, pos, added, stamp_id(actor, changeset)),
        else: authors

    # An undo puts the point on what it restored, because the person asked for
    # it and wants to see it. A change from elsewhere must not move the point:
    # the adjustments above already carried it past the edit.
    state = %{
      state
      | authors: authors,
        point: if(src == :undo, do: pos + added, else: state.point),
        goal_col: nil,
        last_insert_end: nil,
        insert_run: 0
    }

    state = log_edit(state, actor_label(actor), pos, added, removed)
    state = record_op(state, actor, pos, inserted, "", src, true)
    broadcast(state, 0, "", 0, src)
    # The change was written and closed elsewhere, by the undo manager or by
    # another replica, so this buffer holds no uncommitted work of its own.
    %{state | history_actor: nil, history_group: nil}
  end

  defp new_id, do: Base.url_encode64(:crypto.strong_rand_bytes(18), padding: false)

  defp restored_state(cp, {:ok, {text, weave}}) do
    version = cp[:buffer_version] || 0
    saved_version = if cp[:modified], do: max(version - 1, 0), else: version
    size = Kernel.byte_size(text)

    %__MODULE__{
      name: cp.name,
      id: cp.id,
      rope: Rope.new(text),
      history: weave,
      log_current: weave != nil,
      path: cp[:path],
      point: min(cp[:point] || 0, size),
      mark: cp[:mark],
      read_only: cp[:read_only] || false,
      encoding: cp[:encoding] || :utf8,
      locals: cp[:locals] || %{},
      hidden: hidden_trees(cp[:hidden] || %{}),
      version: version,
      saved_version: saved_version,
      authors: restored_authors(cp, size),
      origins: cp[:origins] || %{},
      provenance: cp[:provenance]
    }
  end

  # Every state mutation marks the buffer dirty here, so the flag is the
  # answer to "did anything change since the last write?".
  defp checkpoint_later(%{persistent: false, pending_ops: []} = state), do: state

  defp checkpoint_later(%{checkpoint_timer: nil} = state),
    do: %{
      state
      | dirty: true,
        checkpoint_timer: Process.send_after(self(), :checkpoint, Policy.checkpoint_debounce())
    }

  defp checkpoint_later(state), do: %{state | dirty: true}

  defp schedule_checkpoint(state), do: checkpoint_later(state)

  defp touch_state(state) do
    if state.persistent, do: BufferStore.touch(state.name)
    reset_idle_timer(state)
  end

  defp reset_idle_timer(state) do
    if state.idle_timer, do: Process.cancel_timer(state.idle_timer)
    timeout = Application.get_env(:compos_core, :buffer_idle_timeout_ms, 24 * 60 * 60 * 1_000)
    generation = state.idle_gen + 1

    %{
      state
      | idle_gen: generation,
        idle_timer:
          if(timeout > 0,
            do: Process.send_after(self(), {:idle_timeout, generation}, timeout),
            else: nil
          )
    }
  end

  # --- mutation helpers ------------------------------------------------------

  # snap?: false only inside :replace_range, which snapshots once for the pair
  defp do_insert(state, pos, text, src, author, snap? \\ true) do
    len = Kernel.byte_size(text)
    actor = resolve_actor(author, src)
    author = actor_label(actor)
    state = if snap?, do: maybe_close_undo_step(state, pos, text, src), else: state

    state = %{
      state
      | rope: Rope.insert(state.rope, pos, text),
        bin: nil,
        version: state.version + 1
    } |> track_edit_pos(pos)

    state = track_syntax(state, pos, pos, pos + len)
    state = adjust_point_insert(state, pos, len)

    state =
      state
      |> ranges_insert(pos, len)
      |> jit_touch(pos, pos + len)

    state = adjust_marker_locals(state, marker_insert(pos, len))

    # After open_changeset, never before. Opening flushes the previous actor's
    # work, and a document operation applied before that flush would be
    # committed under the previous actor's name.
    {changeset, state} = open_changeset(state, actor, src)
    state = mirror_insert(state, pos, text, actor)
    state = %{state | authors: stamp_insert(state.authors, pos, len, stamp_id(actor, changeset))}
    state = log_edit(state, author, pos, len, 0)
    state = record_op(state, actor, pos, text, "", src, snap?)

    state = %{
      state
      | goal_col: nil,
        last_insert_end: pos + len,
        undo_run: false
    }

    broadcast(state, pos, text, 0, src)
    state
  end

  # amalgamate consecutive single-char self-inserts into one undo step
  # (Emacs groups ~20) — undoing a typed word char-by-char is misery
  defp maybe_close_undo_step(state, pos, text, :user)
       when Kernel.byte_size(text) == 1 and text != "\n" do
    # amalgamate only onto a previous self-insert (insert_run > 0) â never
    # amalgamate only onto a previous self-insert (insert_run > 0) — never
    # chain onto a newline/paste/programmatic insert's undo step
    if state.last_insert_end == pos and state.insert_run > 0 and state.insert_run < 20 do
      %{state | insert_run: state.insert_run + 1}
    else
      %{close_undo_step(state) | insert_run: 1}
    end
  end

  defp maybe_close_undo_step(state, _pos, _text, _src),
    do: %{close_undo_step(state) | insert_run: 0}

  defp do_delete(state, pos, len, src, author, snap? \\ true) do
    actor = resolve_actor(author, src)
    author = actor_label(actor)
    state = if snap?, do: close_undo_step(state), else: state
    deleted = Rope.slice(state.rope, pos, len)

    state = %{
      state
      | rope: Rope.delete(state.rope, pos, len),
        bin: nil,
        version: state.version + 1
    } |> track_edit_pos(pos)

    state = track_syntax(state, pos, pos + len, pos)
    state = adjust_point_delete(state, pos, len)
    state = ranges_delete(state, pos, len)
    state = jit_touch(state, pos, pos)
    state = adjust_marker_locals(state, marker_delete(pos, len))
    # After open_changeset, for the reason given in do_insert.
    {_changeset, state} = open_changeset(state, actor, src)
    state = mirror_delete(state, pos, len, actor)
    state = %{state | authors: stamp_delete(state.authors, pos, len)}
    state = log_edit(state, author, pos, 0, len)
    state = record_op(state, actor, pos, "", deleted, src, snap?)
    state = %{state | goal_col: nil, last_insert_end: nil, insert_run: 0, undo_run: false}
    broadcast(state, pos, "", len, src)
    state
  end
  defp adjust_point_insert(state, pos, len) do
    %{
      state
      | point: adjust_insert(state.point, pos, len),
        mark: state.mark && adjust_insert(state.mark, pos, len),
        win_points: adjust_win_points(state.win_points, &adjust_insert_stay(&1, pos, len))
    }
  end

  defp adjust_point_delete(state, pos, len) do
    %{
      state
      | point: adjust_delete(state.point, pos, len),
        mark: state.mark && adjust_delete(state.mark, pos, len),
        win_points: adjust_win_points(state.win_points, &adjust_delete(&1, pos, len))
    }
  end

  defp adjust_win_points(win_points, f) do
    Map.new(win_points, fn {w, wp} ->
      {w, %{wp | point: f.(wp.point), mark: wp.mark && f.(wp.mark)}}
    end)
  end

  # Every position range moves with the text, in the same step as the
  # edit: overlays, folds and text properties are trees that shift in
  # O(log n) (`Compos.Core.Itree`); the narrowing is one pair. Text
  # inserted exactly at an end stays outside the range (Emacs rear-advance
  # nil): a closed fold must not swallow text appended at its boundary. A
  # range that a delete closes is dropped.
  defp ranges_insert(state, _pos, 0), do: state

  defp ranges_insert(state, pos, len) do
    %{
      state
      | overlays: Map.new(state.overlays, fn {tag, t} -> {tag, Itree.insert_gap(t, pos, len)} end),
        hidden: Map.new(state.hidden, fn {tag, t} -> {tag, Itree.insert_gap(t, pos, len)} end),
        props: TextProps.insert_gap(state.props, pos, len),
        narrow_range:
          shift_narrow(state.narrow_range, &adjust_insert(&1, pos, len), &adjust_insert_stay(&1, pos, len))
    }
  end

  defp ranges_delete(state, _pos, 0), do: state

  defp ranges_delete(state, pos, len) do
    # a tag that loses every fold drops out; an overlay tag keeps its key
    hidden =
      state.hidden
      |> Enum.flat_map(fn {tag, t} ->
        case Itree.delete_gap(t, pos, len) do
          nil -> []
          t -> [{tag, t}]
        end
      end)
      |> Map.new()

    %{
      state
      | overlays: Map.new(state.overlays, fn {tag, t} -> {tag, Itree.delete_gap(t, pos, len)} end),
        hidden: hidden,
        props: TextProps.delete_gap(state.props, pos, len),
        narrow_range:
          shift_narrow(state.narrow_range, &adjust_delete(&1, pos, len), &adjust_delete(&1, pos, len))
    }
  end

  defp shift_narrow(nil, _fs, _fe), do: nil

  defp shift_narrow({s, e}, fs, fe) do
    s = fs.(s)
    e = fe.(e)
    if s < e, do: {s, e}, else: nil
  end

  # An edit takes the `fontified` mark off the whole lines it touches,
  # from POS to STOP in the new text, so the next draw fontifies those
  # lines again (Emacs jit-lock-after-change).
  defp jit_touch(state, pos, stop) do
    if JitLock.marked?(state.props) do
      rope = state.rope
      size = Rope.byte_size(rope)
      ls = Rope.line_to_byte(rope, Rope.byte_to_line(rope, min(pos, size)))
      le = Rope.line_to_byte(rope, Rope.byte_to_line(rope, min(stop, size)) + 1)
      %{state | props: JitLock.touch(state.props, ls, max(le, stop))}
    else
      state
    end
  end

  defp all_overlays(state), do: Enum.flat_map(state.overlays, fn {_tag, t} -> Itree.to_list(t) end)

  defp hidden_union(state),
    do: state.hidden |> Enum.flat_map(fn {_tag, t} -> hidden_pairs(t) end) |> Enum.sort()

  defp clamp_range(start, stop, state) do
    size = Rope.byte_size(state.rope)
    {start |> max(0) |> min(size), stop |> max(0) |> min(size)}
  end

  # An overlay change repaints the views that show the buffer, the way a
  # local does. A mode that paints from the reactor (morg, markdown) sets
  # its overlays after the keystroke's own redraw; without this the last
  # typed character wears the old face until the next key. The phantom
  # :locals source triggers no reactor rule, so no paint loop starts.
  defp repainted(state, overlays) do
    state = %{state | overlays: overlays, overlay_gen: state.overlay_gen + 1}
    broadcast(state, state.point, "", 0, :locals)
    state
  end

  # overlay_gen is in the Display row key: every view builds its lines
  # again and asks jit-lock for them again.
  defp redrawn(state) do
    state = %{state | overlay_gen: state.overlay_gen + 1}
    broadcast(state, state.point, "", 0, :locals)
    state
  end

  defp broadcast(state, pos, inserted, deleted, src) do
    # The row goes out BEFORE the event that announces it. A subscriber
    # wakes on this message and reads the row without asking us, so a row
    # written after the send would let a client paint one edit behind and
    # then sit there: no further event would arrive to correct it. The
    # callback wrapper publishes again on the way out, which is one more
    # small write and the reason a caller still reads its own last write.
    # A killed buffer writes no row (see `publish/2`).
    unless state.discard, do: BufferView.put(view(state))

    change = %{
      version: state.version,
      pos: pos,
      inserted: inserted,
      deleted: deleted,
      source: src
    }

    # Stable-object subscribers follow the immutable ref across rename.
    # Name subscribers remain as a compatibility surface for UI code.
    Events.broadcast(%Ref{id: state.id}, change)
    Events.broadcast(state.name, change)
  end

  defp ro(state), do: {:reply, {:error, :read_only}, state}

  # --- the tree-sitter worker --------------------------------------------------

  defp ensure_syntax(%{syntax: :none} = state), do: state

  # a worker can be dead before its DOWN arrives
  defp ensure_syntax(%{syntax: %{pid: pid, ref: ref}} = state) do
    if Process.alive?(pid) do
      state
    else
      Process.demonitor(ref, [:flush])
      ensure_syntax(%{state | syntax: nil, syntax_edits: []})
    end
  end

  # A mode that leaves sets 'ts-lang to #f (false): no language, no worker.
  defp ensure_syntax(state) do
    case state.locals["ts-lang"] do
      lang when lang in [nil, false] -> state
      lang -> %{state | syntax: Syntax.start(state.name, lang, state.rope, state.version) || :none}
    end
  end

  # The language changed. The row loses its worker now, and with it the faces.
  defp drop_syntax(state) do
    if is_map(state.syntax), do: Syntax.stop(state.syntax)
    %{state | syntax: nil, syntax_edits: []}
  end

  defp track_syntax(state, start, old_end, new_end, tree \\ :edit)

  defp track_syntax(%{syntax: %{pid: _} = syntax} = state, start, old_end, new_end, tree) do
    edit = {state.version, start, old_end, new_end}
    Syntax.edit(syntax, edit, state.rope, tree)
    %{state | syntax_edits: Syntax.note_edit(state.syntax_edits, edit)}
  end

  defp track_syntax(state, _start, _old_end, _new_end, _tree), do: state

  defp clamp(pos, state), do: pos |> max(0) |> min(Rope.byte_size(state.rope))
end
