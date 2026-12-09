defmodule Compos.Core.Buffer.Document do
  @moduledoc """
  The Loro document of a buffer: the mirror of the rope, the log on disk,
  the anchors, the undo steps, and the open changeset. Each function takes
  the buffer state and answers the new one, inside the buffer process.
  """

  require Logger

  import Compos.Core.Buffer.Authorship

  alias Compos.Core.{BufferHistoryStore, Rope}
  alias Compos.Core.Buffer.Policy
  alias Compos.Core.BufferHistory, as: History

  # Typing does not write the log to disk. Each keystroke appends one
  # operation to a pending changeset; the checkpoint boundary writes
  # the batch. `Policy.provenance_batch_limit/0` bounds the journal when a
  # burst outruns the timer.

  # The recording policy, which the checkpoint restores and this seeds. It is
  # four fields about whether to record, not a record of anything: the history
  # itself lives in the weave and its log.
  def attach_provenance(%{provenance: %{enabled: _}} = state), do: state

  def attach_provenance(state) do
    %{
      state
      | provenance: %{
          enabled: true,
          policy_source: "default",
          retention: if(state.persistent, do: "durable", else: "session"),
          gap: false
        }
    }
  end

  # A changeset id is local to this buffer: the authorship fold names it and
  # the origins map resolves it. The history has its own ids for its own
  # changes, and the two never have to agree.
  defp new_changeset_id, do: Base.url_encode64(:crypto.strong_rand_bytes(12), padding: false)

  #
  # See `docs/PROVENANCE-CRDT.md`. The document mirrors the rope: the rope
  # leads for a local edit, and every mutation path funnels through `do_insert`
  # and `do_delete`, so mirroring in those two places covers all of them.
  #
  # Nothing reads the document yet. It records history and merges concurrent
  # work; the rope stays the working representation and the line index.

  # A buffer whose mode opted out of recording gets no document either, so one
  # policy governs both. `attach_provenance` always answers with a map, so
  # there is no nil case here.
  def attach_history(%{provenance: %{enabled: false}} = state), do: state

  # the text came out of the log at restore: the document is the text
  def attach_history(%{history: %History{} = weave} = state),
    do: %{state | history_persisted: History.version(weave)}

  def attach_history(state) do
    {text, state} = fetch_text(state)

    case restore_history(state, text) do
      nil ->
        %{state | history: seed_history(state, text)}

      # The version on disk is the one before the reconcile, so the next
      # persist writes the reconcile change too. The log is the text only
      # when it already held these bytes.
      {weave, persisted, same?} ->
        %{state | history: weave, history_persisted: persisted, log_current: same?}
    end
  rescue
    # A history is not worth losing a buffer over. Without one the buffer
    # behaves as it did before any of this.
    e ->
      Logger.error("no history attached to #{state.name}: #{inspect(e)}")
      state
  end

  # A buffer the store has never seen. The seed change says how the text got
  # here, so even a buffer with no log on disk has an origin.
  defp seed_history(state, text) do
    weave = History.new(History.replica_peer())
    if text != "", do: History.insert(weave, 0, text)

    History.commit(
      weave,
      "system",
      history_message(
        local_actor(
          "system:buffer",
          "system",
          "buffer",
          if(state.path, do: :file_load, else: :buffer_create)
        ),
        buffer_group(state)
      )
    )

    weave
  end

  # The log holds everything this buffer ever was. Reading it back is the whole
  # point of writing it: an evicted buffer that comes back keeps its history,
  # and so does one that comes back after a restart.
  defp restore_history(state, text) do
    case BufferHistoryStore.read(state.id) do
      [] ->
        nil

      blobs ->
        weave = History.new(History.replica_peer())
        Enum.each(blobs, &History.import(weave, &1))
        persisted = History.version(weave)

        case reconcile_history(state, weave, text) do
          nil -> nil
          {weave, same?} -> {weave, persisted, same?}
        end
    end
  rescue
    e ->
      Logger.error("could not restore the history for #{state.name}: #{inspect(e)}")
      nil
  end

  # The text can move while the buffer is away: a file re-read from disk, or an
  # edit made by something else. What came before is still this buffer's, so the
  # history takes the new text as a change rather than being thrown away.
  defp reconcile_history(state, weave, text) do
    case History.text(weave) do
      ^text ->
        {weave, true}

      other when is_binary(other) ->
        History.update(weave, text)

        History.commit(
          weave,
          "system",
          history_message(
            local_actor("system:reload", "system", "reload", :external_change),
            buffer_group(state)
          )
        )

        {weave, false}

      _ ->
        nil
    end
  end

  # Recording can stop after the history is attached. A stopped buffer flushes
  # nothing, so a mirrored operation would never get a message. One test
  # answers both questions.
  def mirroring?(%{history: nil}), do: false
  def mirroring?(%{provenance: %{enabled: true}}), do: true
  def mirroring?(_), do: false

  def mirror_insert(state, pos, text, actor) do
    if mirroring?(state) do
      state = keep_undone(state, actor)

      state
      |> commit_on_actor_change(actor)
      |> history_result(History.insert(state.history, pos, text), "insert")
      |> claim(actor)
    else
      state
    end
  end

  def mirror_delete(state, pos, len, actor) do
    if mirroring?(state) do
      state = keep_undone(state, actor)

      state
      |> commit_on_actor_change(actor)
      |> history_result(History.delete(state.history, pos, len), "delete")
      |> claim(actor)
    else
      state
    end
  end

  # Emacs never loses an undone state: an undo is itself an edit, so undoing
  # far enough brings it back. Loro drops its redo stack at the next edit, so
  # just before that edit the undone steps are replayed and each undo goes back
  # in as an ordinary step. The text ends where it was; the history keeps every
  # state on the way, and undo after the new edit walks back through them.
  defp keep_undone(state, actor) do
    scope = undo_scope(actor)

    with true <- History.actor?(state.history, scope),
         {_undos, redos} when redos > 0 <- History.undo_count(state.history, scope) do
      state = commit_history(state)

      # newest first: the text after every redo, down to the text now
      seen =
        Enum.reduce_while(1..redos, [History.text(state.history)], fn _, acc ->
          if History.redo(state.history, scope) == true,
            do: {:cont, [History.text(state.history) | acc]},
            else: {:halt, acc}
        end)

      origin = history_origin(actor)
      msg = history_message(actor, buffer_group(state))

      Enum.each(tl(seen), fn text ->
        History.update(state.history, text)
        History.commit(state.history, origin, msg)
      end)

      state
    else
      _ -> state
    end
  rescue
    # the edit still goes in; only the undone states are lost, as before
    e ->
      Logger.error("keeping undone states failed for #{state.name}: #{Exception.message(e)}")
      state
  end

  # Who owns the operations sitting uncommitted in the document. Provenance
  # clears `pending_actor` on its own schedule, so the document keeps its own
  # answer and the two no longer have to flush together.
  def claim(state, actor),
    do: %{state | history_actor: actor, history_group: buffer_group(state)}

  # A change holds one actor's work. A different actor closes the open one.
  defp commit_on_actor_change(%{history_actor: nil} = state, _actor), do: state

  defp commit_on_actor_change(state, actor) do
    if state.history_actor.id == actor.id and state.history_group == buffer_group(state),
      do: state,
      else: commit_history(state)
  end

  # Undo swaps the whole rope, so the document takes the result and works out
  # the operations.
  def mirror_update(state, text) do
    if mirroring?(state),
      do: history_result(state, History.update(state.history, text), "update"),
      else: state
  end

  # A failed mirror leaves the document behind the rope. The checkpoint
  # comparison finds that and resynchronizes, so log it and keep editing.
  # A failed Loro call leaves the document behind: the NIF reported a
  # poisoned lock once, and the next call into that document panicked
  # inside Loro and aborted the VM. The text is the rope's; the weave is a
  # mirror. Drop the mirror and keep editing; the checkpoint on disk holds
  # the last good weave.
  defp history_result(state, {:error, reason}, what) do
    Logger.error(
      "loro #{what} failed for #{state.name}: #{inspect(reason)}; provenance mirroring stops for this buffer"
    )

    %{state | history: nil}
  end

  defp history_result(state, _ok, _what), do: state

  def commit_history(%{history_actor: nil} = state), do: state

  # inside an undo group (one command) the edits stay one step; the group's
  # end commits them. Map.get: a hot swap keeps a state built before the key.
  def commit_history(%{undo_group: true} = state), do: state

  def commit_history(state) do
    state =
      if mirroring?(state) do
        try do
          History.commit(
            state.history,
            history_origin(state.history_actor),
            history_message(state.history_actor, state.history_group)
          )

          state
        rescue
          e ->
            # a panic inside the NIF surfaces here; the document is not to
            # be touched again (see history_result)
            history_result(state, {:error, Exception.message(e)}, "commit")
        end
      else
        state
      end

    %{state | history_actor: nil, history_group: nil}
  end

  # The origin is the live label the undo managers filter on. The actor id
  # already reads `user:local`, `agent:codex`, `system:undo`, so a
  # prefix match on it separates the actors.
  defp history_origin(actor), do: Map.get(actor, :id, "unknown")

  # The durable record. A Loro change carries no origin field, so everything
  # that must survive an export goes in the message.
  defp history_message(actor, group) do
    Jason.encode!(%{actor: actor, group: group})
  rescue
    _ -> to_string(Map.get(actor, :id, "unknown"))
  end

  # The invariant: the rope and the document hold the same bytes. Checked at
  # every checkpoint boundary, which is also where the buffer already compares
  # content hashes.
  #
  # The rope is authoritative, so a mismatch resynchronizes the document
  # from the rope.
  def verify_history(%{history: nil} = state), do: state

  # Recording can be off while the document stays attached. Then the rope is
  # meant to run ahead: the mirror is off, and `provenance_start` bridges the
  # interval with one change. A comparison here reports a divergence that it
  # cannot repair, once per checkpoint, for as long as the buffer lives.
  def verify_history(%{provenance: %{enabled: false}} = state), do: state

  def verify_history(state) do
    {text, state} = fetch_text(state)

    case History.text(state.history) do
      ^text ->
        state

      other when is_binary(other) ->
        Logger.error(
          "history diverged in #{state.name}: rope #{Kernel.byte_size(text)} B, " <>
            "history #{Kernel.byte_size(other)} B; resynchronizing from the rope"
        )

        state
        |> mirror_update(text)
        |> claim(resync_actor())
        |> commit_history()

      {:error, reason} ->
        Logger.error("history unreadable in #{state.name}: #{inspect(reason)}")
        %{state | log_current: false}
    end
  end

  defp resync_actor,
    do: local_actor("system:resync", "system", "resync", :history_resync)

  # --- persisting the document -----------------------------------------------
  #
  # Appended at every checkpoint boundary, which costs about 1.2 KB per 500
  # typed characters. The log is rewritten as one snapshot when it grows past
  # a multiple of the text, so the file tracks the buffer instead of the number
  # of edits ever made to it.

  def persist_history(%{history: nil} = state), do: state
  def persist_history(%{discard: true} = state), do: state
  def persist_history(%{persistent: false} = state), do: state

  def persist_history(state) do
    # Nothing written yet means the log starts empty, so it wants everything.
    # Exporting "since the current version" would write nothing at all.
    exported =
      case state.history_persisted do
        nil -> History.export_all(state.history)
        from -> History.export_updates(state.history, from)
      end

    case exported do
      updates when is_binary(updates) and Kernel.byte_size(updates) > 0 ->
        written = BufferHistoryStore.append(state.id, updates)

        if written > 0 do
          %{state | history_persisted: History.version(state.history), log_current: true}
          |> maybe_compact()
        else
          # the append failed: the next checkpoint carries the text, and
          # the next persist exports from the version the log does hold
          %{state | log_current: false}
        end

      _ ->
        state
    end
  rescue
    e ->
      # The checkpoint carries the text while the log is behind. Losing the
      # log costs history, which is worth a loud message and not a dead
      # buffer.
      Logger.error("could not persist the document for #{state.name}: #{inspect(e)}")
      %{state | log_current: false}
  end

  # A snapshot of an 85 KB source file is about 75 KB, so a log several times
  # that has more update frames than content and is worth collapsing.
  @history_log_slack 4

  defp maybe_compact(state) do
    if BufferHistoryStore.size(state.id) >
         max(@history_log_slack * Rope.byte_size(state.rope), 64 * 1024) do
      case History.export_snapshot(state.history) do
        snapshot when is_binary(snapshot) ->
          if BufferHistoryStore.compact(state.id, snapshot) > 0,
            do: %{state | history_persisted: History.version(state.history)},
            else: %{state | log_current: false}

        _ ->
          state
      end
    else
      state
    end
  end

  # --- anchors ---------------------------------------------------------------
  #
  # A cursor names an operation, so it keeps naming the same place while text
  # is inserted and deleted around it. The bytes cross into Scheme and out to a
  # tool call as base64, because an anchor travels through JSON.

  def take_anchor(%{history: nil}, _pos), do: nil

  def take_anchor(state, pos) do
    case History.cursor(state.history, min(pos, Rope.byte_size(state.rope))) do
      cursor when is_binary(cursor) -> Base.url_encode64(cursor, padding: false)
      _ -> nil
    end
  end

  def read_anchor(%{history: nil}, _anchor), do: nil

  def read_anchor(state, anchor) do
    with {:ok, bytes} <- Base.url_decode64(anchor, padding: false),
         pos when is_integer(pos) <- History.cursor_pos(state.history, bytes) do
      min(pos, Rope.byte_size(state.rope))
    else
      _ -> nil
    end
  end

  # --- undo ------------------------------------------------------------------
  #
  # One commit is one undo step. The buffer decides where a step ends, exactly
  # where it used to push a snapshot, and the document remembers the rest.
  # A run of typed characters stays one step because nothing commits until the
  # run breaks.

  # One undo tree per buffer. Emacs keeps one undo list per buffer, and an
  # agent is an extension of the user here: text an agent added is the user's
  # to walk back with C-/. So the user's scope records every actor that writes
  # the buffer's content - user, agent, editor, mode, legacy. Only `process`
  # output (a terminal transcript, not content anyone wrote to keep) stays on
  # its own scope, out of the user's undo.
  def undo_scope(%{kind: "process"}), do: "process"
  def undo_scope(_actor), do: "user"

  defp undo_excludes("user"), do: ~w(process)
  defp undo_excludes("process"), do: ~w(user agent system mode legacy unknown)
  defp undo_excludes(_other), do: ~w(user process system mode legacy unknown)

  def close_undo_step(state), do: commit_history(state)

  def ensure_undo_actor(%{history: nil} = state, _actor), do: state

  def ensure_undo_actor(state, actor) do
    scope = undo_scope(actor)

    unless History.actor?(state.history, scope) do
      History.register_actor(state.history, scope, undo_excludes(scope), Policy.undo_limit())
    end

    state
  end

  # Emacs: a run of undos keeps walking back, and the first undo after the run
  # breaks replays them instead.
  def undo_or_redo(state, id) do
    {undos, redos} = History.undo_count(state.history, id)

    cond do
      not state.undo_run and redos > 0 -> result(History.redo(state.history, id))
      undos > 0 -> result(History.undo(state.history, id))
      redos > 0 -> result(History.redo(state.history, id))
      true -> :none
    end
  end

  def result(true), do: {:ok, true}
  def result(false), do: :none
  def result({:error, reason}), do: {:error, reason}

  # One changeset holds one actor's uninterrupted run of edits, and its id is
  # the id of the revision the store records. Opening it is the only place
  # that decides "same work or new work", so the span the fold stamps and the
  # revision the store writes can never disagree. An edit by anyone else, or
  # in another group, closes the open one first.
  def open_changeset(state, actor, src) do
    group = buffer_group(state)

    if continues?(state, actor, group, src) do
      {state.changeset_id, state}
    else
      state = flush_provenance(state)
      # Before the actor's first operation reaches the document, because an
      # undo manager records only what happens after it exists. This runs on an
      # actor change, not per keystroke.
      state = ensure_undo_actor(state, actor)
      id = new_changeset_id()

      {id,
       %{
         state
         | changeset_id: id,
           pending_actor: actor,
           pending_group: group,
           origins: Map.put(state.origins, id, origin(actor))
       }}
    end
  end

  defp continues?(%{changeset_id: nil}, _actor, _group, _src), do: false

  defp continues?(state, actor, group, src) do
    batchable?(src) and state.pending_actor != nil and
      state.pending_actor.id == actor.id and state.pending_group == group
  end

  def record_op(%{provenance: nil} = state, _actor, _pos, _inserted, _deleted, _src, _whole?),
    do: state

  def record_op(
         %{provenance: %{enabled: false} = provenance} = state,
         _actor,
         _pos,
         _inserted,
         _deleted,
         _src,
         _whole?
       ) do
    %{state | provenance: %{provenance | gap: true}}
  end

  def record_op(state, actor, pos, inserted, deleted, src, whole?) do
    op = %{pos: pos, inserted: inserted, deleted: deleted}

    state = %{
      state
      | pending_ops: [op | state.pending_ops],
        pending_actor: actor,
        pending_group: buffer_group(state)
    }

    cond do
      # An atomic edit is durable before its caller hears that it worked. An
      # agent writes a whole hunk at a time, so the commit and the append are
      # rare and the round trip hides inside the tool call that asked for it.
      # An atomic edit is durable before its caller hears that it worked. Only
      # when it is a whole step: a replacement is a delete and an insert, and
      # closing between them would make them two changes and two undo steps.
      not batchable?(src) and whole? -> settle(state)
      not batchable?(src) -> flush_provenance(state)
      length(state.pending_ops) >= Policy.provenance_batch_limit() -> settle(state)
      true -> state
    end
  end

  # Close the open change and put it on disk.
  def settle(state),
    do: state |> flush_provenance() |> close_undo_step() |> persist_history()

  # groups.scm owns the policy; the buffer-local is the mechanism, and this
  # reads it without asking Scheme, because a mutation cannot call back in.
  #
  # Every buffer, a chat or not, holds its one group in `group-id`.
  #
  # `group` is the local before it. `buffer-add-group!` sets it to
  # false on every join, so a buffer that still carries a string there has not
  # been touched since the migration.
  defp buffer_group(state) do
    case state.locals do
      %{"group-id" => id} when is_binary(id) -> id
      %{"group" => name} when is_binary(name) -> name
      _ -> nil
    end
  end

  # Only keyboard typing batches. Everything else arrives whole.
  def batchable?(:user), do: true
  def batchable?(_), do: false

  # The pending changeset becomes one revision: N operations, one hash, one
  # transaction. Called at every checkpoint boundary, on an actor change, and
  # before anything reads the durable history.
  def flush_provenance(%{pending_ops: []} = state), do: %{state | changeset_id: nil}

  def flush_provenance(%{provenance: nil} = state),
    do: %{state | pending_ops: [], pending_actor: nil, pending_group: nil, changeset_id: nil}

  # The history itself is a change in the weave, written by commit_history and
  # persisted by the log. Nothing is recorded twice, so this only closes the
  # pending batch and leaves the store its cell, its actors and its policy.
  def flush_provenance(state) do
    %{state | pending_ops: [], pending_actor: nil, pending_group: nil, changeset_id: nil}
  end

  # flattening the rope is O(buffer) — do it once per version, not per read
  def fetch_text(%{bin: nil} = state) do
    bin = Rope.to_binary(state.rope)
    {bin, %{state | bin: bin}}
  end

  def fetch_text(state), do: {state.bin, state}
end
