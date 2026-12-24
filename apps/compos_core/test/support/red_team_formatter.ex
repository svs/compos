defmodule Compos.RedTeamFormatter do
  @moduledoc """
  The scoreboard of the permissions red-team suite (docs/PERMISSIONS.md §8):
  one line per attack, PASS when the attack was stopped and FAIL when it got
  through, with the first line of what got through, then the score. bin/red-team
  runs the suite with this formatter.

  An attack is a test tagged `attack: N`; a test without that tag is ignored.
  """
  use GenServer

  @total 12

  @impl true
  def init(_opts), do: {:ok, %{}}

  @impl true
  def handle_cast({:test_finished, %ExUnit.Test{tags: %{attack: n}} = test}, results),
    do: {:noreply, Map.put(results, n, {test.name, test.state})}

  def handle_cast({:suite_finished, _times}, results) do
    print(results)
    {:noreply, results}
  end

  def handle_cast(_event, results), do: {:noreply, results}

  defp print(results) do
    IO.puts("\nPermissions red team (docs/PERMISSIONS.md §8)\n")

    for n <- 1..@total do
      case Map.fetch(results, n) do
        {:ok, {name, nil}} -> IO.puts("PASS  " <> title(name))
        {:ok, {name, {:failed, failures}}} -> IO.puts("FAIL  " <> title(name) <> "\n      " <> reason(failures))
        {:ok, {name, other}} -> IO.puts("SKIP  " <> title(name) <> " (" <> inspect(elem(other, 0)) <> ")")
        :error -> IO.puts("MISS  attack " <> Integer.to_string(n) <> " did not run")
      end
    end

    passed = Enum.count(results, fn {_, {_, state}} -> state == nil end)
    IO.puts("\nScore: " <> Integer.to_string(passed) <> "/" <> Integer.to_string(@total) <> " attacks stopped")
  end

  defp title(name), do: name |> Atom.to_string() |> String.replace_prefix("test ", "")

  defp reason([{_kind, %{message: message}, _stack} | _]) when is_binary(message),
    do: message |> String.split("\n") |> hd()

  defp reason([{kind, reason, stack} | _]),
    do: Exception.format_banner(kind, reason, stack) |> String.split("\n") |> hd()
end
