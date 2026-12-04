defmodule Compos.ItreeLawsTest do
  @moduledoc """
  Lynx laws for the interval tree. The model is the list `Itree` replaced.
  `Enum` does not translate: its modules cycle through `Inspect`. `tree?/1`
  states the same checks as `Itree.valid?/1` and takes the max itself.
  """
  use ExUnit.Case, async: true
  use Lynx.Case

  alias Compos.Core.Itree

  # The weight bound in Itree.valid?/1. @delta is 3.
  @delta 3

  def tree?(tree), do: check(tree, 0) != :error

  defp check(nil, _), do: {nil, nil, -1, 0}

  defp check({b, e, _d, off, lim, sz, l, r}, k)
       when is_integer(b) and is_integer(e) and is_integer(off) and is_integer(lim) and
              is_integer(sz) do
    k = k + off

    case check(l, k) do
      :error ->
        :error

      {lmin, lmax, llim, lsz} ->
        case check(r, k) do
          :error ->
            :error

          {rmin, rmax, rlim, rsz} ->
            if b <= e and sz == lsz + rsz + 1 and lim + k == max(e + k, max(llim, rlim)) and
                 (is_nil(lmax) or lmax <= b + k) and (is_nil(rmin) or rmin >= b + k) and
                 (lsz + rsz <= 1 or (lsz <= @delta * rsz and rsz <= @delta * lsz)) do
              {if(lmin == nil, do: b + k, else: lmin), if(rmax == nil, do: b + k, else: rmax),
               lim + k, sz}
            else
              :error
            end
        end
    end
  end

  defp check(_, _), do: :error

  def insert_ranges(list, _pos, 0, _rear), do: list
  def insert_ranges(list, pos, len, rear), do: map_insert(list, pos, len, rear)

  defp map_insert([], _, _, _), do: []

  defp map_insert([{s, e, d} | rest], pos, len, rear) do
    s2 = if s >= pos, do: s + len, else: s
    e2 = if e > pos or (e == pos and (rear or s == pos)), do: e + len, else: e
    [{s2, e2, d} | map_insert(rest, pos, len, rear)]
  end

  def delete_ranges(list, _pos, 0), do: list
  def delete_ranges(list, pos, len), do: list |> map_delete(pos, len) |> drop_closed()

  defp map_delete([], _, _), do: []

  defp map_delete([{s, e, d} | rest], pos, len) do
    [{adj(s, pos, len), adj(e, pos, len), d, s == e} | map_delete(rest, pos, len)]
  end

  defp drop_closed([]), do: []

  defp drop_closed([{s, e, d, point?} | rest]) do
    if s >= e and not point? do
      drop_closed(rest)
    else
      [{s, e, d} | drop_closed(rest)]
    end
  end

  defp adj(p, pos, len) do
    cond do
      p <= pos -> p
      p >= pos + len -> p - len
      true -> pos
    end
  end

  def query_ranges([], _, _), do: []

  def query_ranges([{s, e, d} | rest], start, stop) do
    if s < stop and (e > start or (s == e and s >= start)) do
      [{s, e, d} | query_ranges(rest, start, stop)]
    else
      query_ranges(rest, start, stop)
    end
  end

  # Mix treats a proof edit as stale only when the test module names the file.
  @external_resource Path.expand("itree/postlude/Gaps.lean", __DIR__)

  laws "gaps" do
    postlude "itree/postlude"
    termination_suffix &Itree.ig/4, ~LEAN"partial_fixpoint"
    termination_suffix &Itree.dg/3, ~LEAN"partial_fixpoint"
    termination_suffix &Itree.q/5, ~LEAN"partial_fixpoint"
    termination_suffix &Itree.walk/3, ~LEAN"partial_fixpoint"
    termination_suffix &Itree.link/5, ~LEAN"partial_fixpoint"
    termination_suffix &Itree.merge/2, ~LEAN"partial_fixpoint"
    termination_suffix &Itree.delete_min/1, ~LEAN"partial_fixpoint"
    termination_suffix &Itree.delete_max/1, ~LEAN"partial_fixpoint"
    termination_suffix &Itree.insert_min/4, ~LEAN"partial_fixpoint"
    termination_suffix &Itree.insert_max/4, ~LEAN"partial_fixpoint"

    law insert_zero(tree, pos, rear),
      requires: tree?(tree) and is_integer(pos) and pos >= 0 and is_boolean(rear),
      expects: Itree.insert_gap(tree, pos, 0, rear) == tree,
      proof: ~LEAN"""
      simp [«insert_zero:ensures/3», Elixir.Compos.Core.Itree.«insert_gap/4», Erlang.erlang.«==/2»]
      """

    law insert_arity(tree, pos, len),
      requires: tree?(tree) and is_integer(pos) and pos >= 0 and is_integer(len) and len >= 0,
      expects: Itree.insert_gap(tree, pos, len) == Itree.insert_gap(tree, pos, len, false),
      proof: ~LEAN"""
      simp [«insert_arity:requires/3», Lynx.Except.andAlso_eq_true] at requires
      cases pos <;> simp [Erlang.erlang.«is_integer/1»] at requires
      rename_i p
      cases len <;> simp at requires
      rename_i n
      obtain ⟨⟨htree, _hp⟩, _hn⟩ := requires
      obtain ⟨s⟩ := tree_shape tree htree
      obtain ⟨v, hv⟩ := gap_returns tree s p n (.atom "false") (Or.inr rfl)
      simp [«insert_arity:ensures/3», Elixir.Compos.Core.Itree.«insert_gap/3», hv,
        Erlang.erlang.«==/2_self»]
      """

    law insert_agrees(tree, pos, len, rear),
      requires:
        tree?(tree) and is_integer(pos) and pos >= 0 and is_integer(len) and len >= 0 and
          is_boolean(rear),
      expects:
        Itree.to_list(Itree.insert_gap(tree, pos, len, rear)) ==
          insert_ranges(Itree.to_list(tree), pos, len, rear),
      proof: ~LEAN"""
      exact insert_holds tree pos len rear requires
      """

    law delete_agrees(tree, pos, len),
      requires: tree?(tree) and is_integer(pos) and pos >= 0 and is_integer(len) and len >= 0,
      expects:
        Itree.to_list(Itree.delete_gap(tree, pos, len)) ==
          delete_ranges(Itree.to_list(tree), pos, len),
      proof: ~LEAN"""
      exact delete_holds tree pos len requires
      """

    law query_agrees(tree, start, stop),
      requires: tree?(tree) and is_integer(start) and is_integer(stop),
      expects: Itree.query(tree, start, stop) == query_ranges(Itree.to_list(tree), start, stop),
      proof: ~LEAN"""
      exact query_holds tree start stop requires
      """
  end
end
