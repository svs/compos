defmodule Compos.Core.Buffer.Policy do
  @moduledoc """
  The limits a buffer process lives by, read at runtime from the
  `:compos_core` application env so a deployment or a test can change them
  without a recompile. Each key falls back to the default listed here.

      config :compos_core,
        buffer_undo_limit: 500,
        buffer_edit_log_limit: 500,
        buffer_checkpoint_debounce: 1_500,
        buffer_provenance_batch_limit: 200
  """

  @defaults %{
    buffer_undo_limit: 500,
    buffer_edit_log_limit: 500,
    buffer_checkpoint_debounce: 1_500,
    buffer_provenance_batch_limit: 200
  }

  @doc "The default of every policy key."
  def defaults, do: @defaults

  @doc "Undo steps each actor keeps."
  def undo_limit, do: get(:buffer_undo_limit)

  @doc "Entries the edit journal keeps; it trims at twice this."
  def edit_log_limit, do: get(:buffer_edit_log_limit)

  @doc "Milliseconds a dirty buffer waits before it checkpoints."
  def checkpoint_debounce, do: get(:buffer_checkpoint_debounce)

  @doc "Pending provenance operations that force a settle before the checkpoint."
  def provenance_batch_limit, do: get(:buffer_provenance_batch_limit)

  defp get(key), do: Application.get_env(:compos_core, key, Map.fetch!(@defaults, key))
end
