defmodule Compos.Core.Buffer.Checkpoint do
  @moduledoc """
  The checkpoint of a buffer: what the file holds, when it holds the text,
  and how the bytes of a visited file become the text of a buffer.
  """

  import Compos.Core.Buffer.Authorship, only: [prune_origins: 1]
  import Compos.Core.Buffer.Document

  alias Compos.Core.{BufferHistoryStore, BufferStore, Itree, Rope}
  alias Compos.Core.BufferHistory, as: History

  def hidden_trees(by_tag) when is_map(by_tag),
    do: Map.new(by_tag, fn {tag, v} -> {tag, hidden_tree(v)} end)

  def hidden_trees(_), do: %{}

  def hidden_tree(list) when is_list(list), do: Itree.from_list(Enum.map(list, fn {s, e} -> {s, e, nil} end))
  def hidden_tree(tree), do: tree

  def hidden_pairs(tree), do: tree |> Itree.to_list() |> Enum.map(fn {s, e, _} -> {s, e} end)

  def read_checkpoint(nil), do: nil

  # Version 1 carries the text. Version 2 carries the text only when the
  # log could not answer for it (see `checkpoint/1`).
  def read_checkpoint(path) do
    with {:ok, bin} <- File.read(path),
         %{version: v} = cp when v in [1, 2] <- :erlang.binary_to_term(bin),
         do: cp,
         else: (_ -> nil)
  rescue
    _ -> nil
  end

  # Where the text is: in the checkpoint when it carries one, else in the
  # log, which then becomes the document as well. A checkpoint without
  # text whose log is missing, unreadable or corrupt is an error: the
  # buffer does not start, rather than start empty and write that empty
  # text over a log that may only be unreadable for now.
  def restored_text(%{text: text}) when is_binary(text), do: {:ok, {text, nil}}

  def restored_text(%{id: id}) do
    case BufferHistoryStore.load_text(id, History.replica_peer()) do
      {:ok, weave, text} -> {:ok, {text, weave}}
      {:error, reason} -> {:error, reason}
    end
  end

  # A checkpoint written before the fold existed restores no spans, and a
  # span cannot outlive the text it describes: a file re-read from disk can
  # be shorter than the buffer that wrote the checkpoint.
  def restored_authors(cp, size) do
    (cp[:authors] || [])
    |> Enum.map(fn {s, e, id} -> {min(s, size), min(e, size), id} end)
    |> Enum.reject(fn {s, e, _} -> s >= e end)
  end

  # The log is the text. The checkpoint carries the text only when the log
  # cannot answer for it: a mode that opted out of recording, a mirror
  # that failed, or a log write that failed. `write_checkpoint/1` runs
  # `verify_history` and `persist_history` first, so "the log is current"
  # means the log on disk holds the same bytes as the rope.
  defp checkpoint(state) do
    modified = state.version != state.saved_version

    base = %{
      version: 2,
      id: state.id,
      name: state.name,
      path: state.path,
      size: Rope.byte_size(state.rope),
      point: state.point,
      mark: state.mark,
      read_only: state.read_only,
      encoding: state.encoding,
      locals: BufferStore.checkpoint_locals(state.locals, modified),
      hidden: Map.new(state.hidden, fn {tag, tree} -> {tag, hidden_pairs(tree)} end),
      buffer_version: state.version,
      modified: modified,
      provenance: state.provenance,
      authors: state.authors,
      origins: Map.take(state.origins, Enum.map(state.authors, fn {_, _, id} -> id end))
    }

    if log_holds_text?(state) do
      base
    else
      {text, _} = fetch_text(state)
      Map.put(base, :text, text)
    end
  end

  defp log_holds_text?(state) do
    mirroring?(state) and Map.get(state, :log_current, false) and
      BufferHistoryStore.size(state.id) > 0
  end

  # Provenance flushes on every checkpoint boundary, including the ones that
  # write no state: a dormant, unsaved, or discarded buffer still owns its
  # history.
  def write_checkpoint(state),
    do:
      state
      |> flush_provenance()
      |> close_undo_step()
      |> verify_history()
      |> persist_history()
      |> prune_origins()
      |> write_state_checkpoint()

  defp write_state_checkpoint(%{discard: true} = state), do: state
  defp write_state_checkpoint(%{persistent: false} = state), do: state

  # Nothing changed since the last write, so the file on disk is current.
  # A forced checkpoint of a clean buffer costs one comparison, not one
  # serialization of the whole text.
  defp write_state_checkpoint(%{dirty: false} = state), do: state

  defp write_state_checkpoint(state) do
    BufferStore.atomic_write(
      BufferStore.checkpoint_path(state.id),
      :erlang.term_to_binary(checkpoint(state))
    )

    %{state | dirty: false}
  rescue
    _ -> state
  end

  # The rope stores UTF-8. Map arbitrary file bytes through Latin-1 so every
  # byte has a reversible representation, and keep such buffers read-only to
  # prevent ordinary text edits from silently changing a binary file.
  def decode_file_bytes(bytes) do
    if String.valid?(bytes),
      do: {bytes, :utf8},
      else: {:unicode.characters_to_binary(bytes, :latin1, :utf8), :latin1}
  end

  def encode_file_text(text, :utf8), do: text

  def encode_file_text(text, :latin1) do
    case :unicode.characters_to_binary(text, :utf8, :latin1) do
      bytes when is_binary(bytes) -> bytes
      {:error, _, _} -> raise ArgumentError, "binary buffer contains characters outside Latin-1"
      {:incomplete, _, _} -> raise ArgumentError, "binary buffer contains incomplete UTF-8"
    end
  end
end
