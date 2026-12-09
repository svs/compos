defmodule Compos.Core.BufferView.BigTable do
  @moduledoc """
  The owner of `:compos_buffer_big`, the table of large buffer locals
  (see `Compos.Core.BufferView`).

  A table dies with its owner, and a buffer holds only the stand-in of a
  large local, so the owner must outlive everything that writes the
  table. This process creates the table and then does nothing: it has no
  calls to answer and no state to lose, so it has nothing to crash on.
  It starts before `Compos.Core.BufferView`, which restarts with an empty
  view table and leaves this one alone.

  A daemon hot-loaded from before this module runs without this child.
  `Compos.Core.BufferView.big_table/0` then starts an unsupervised holder
  the first time it finds no table, and a table that holder made already
  is left to it here.
  """

  use GenServer

  @table :compos_buffer_big

  def start_link(_opts \\ []), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @doc "The table this process owns."
  def table, do: @table

  @impl true
  def init(_) do
    owner =
      try do
        :ets.new(@table, [:named_table, :public, :set, read_concurrency: true])
        :self
      rescue
        # the lazy holder made it first, in a daemon hot-loaded without this child
        ArgumentError -> :other
      end

    {:ok, owner}
  end
end
