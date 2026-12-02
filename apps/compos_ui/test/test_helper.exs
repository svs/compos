# Stale checkpoints in the shared test home slow every catalog read; see
# apps/compos_core/test/test_helper.exs. Each app runs in its own VM, so each
# one clears the directory it would otherwise leave behind.
File.rm_rf!(Compos.Core.BufferStore.dir())

# This run's home, socket and desktop file go when the VM exits.
if Code.ensure_loaded?(Compos.TestRun), do: Compos.TestRun.clean_at_exit()

# Every test names its temp folders by System.unique_integer, which starts
# over in each VM: a folder an earlier run left behind came back under the
# same name, with its old repo or index in it, and the test read that. This
# run gets a temp folder of its own, gone when the suite ends.
run_tmp =
  Path.join(System.tmp_dir!(), "compos-test-run-#{System.pid()}-#{System.os_time(:millisecond)}")

File.mkdir_p!(run_tmp)
System.put_env("TMPDIR", run_tmp)
ExUnit.after_suite(fn _ -> File.rm_rf(run_tmp) end)

defmodule Compos.Ui.PreviewMarkup do
  @moduledoc """
  A preview page without its source bookkeeping. Every element names its
  byte range and every run of text sits in a span that names its first
  byte. A test that reads the page as a reader sees it removes both.
  """

  def shown(html) do
    html
    |> String.replace(~r/ data-(?:src|s)="[^"]*"/, "")
    |> String.replace(~r/<span class="s">(.*?)<\/span>/s, "\\1")
  end

  @doc "The markdown preview of TEXT, as `shown/1` answers it."
  def preview(text, point, mark \\ nil, overlays \\ [], opts \\ []),
    do:
      shown(
        Compos.Ui.EditorLive.preview_doc(
          "markdown",
          text,
          point,
          mark,
          %{},
          false,
          overlays,
          opts
        )
      )
end

ExUnit.start()

# UI agent fixtures must not create worktrees of the repository under test.
{:ok, _} =
  Compos.Core.Session.eval("(customize-set! 'agent-worktree-isolation #f)")

# The first model lookup loads the bundled LLM catalog under a global lock
# (several seconds here). SchemeWarmup starts that at boot, but the tests
# start before it ends, so the first chat turn waited on the lock: the rich
# chat test took 4.5 to 9 s. Wait for it once, before any test.
Compos.Core.ModelCatalog.warm()

# The first frame a fresh home attaches shows the Welcome page
# (setup-show-welcome-once!). Here that is whichever test mounts first, so its
# window showed *setup* instead of its own buffer and the test failed by order.
{:ok, _} =
  Compos.Core.Session.eval(
    "(when (boundp 'setup-mark-welcome-seen!) (setup-mark-welcome-seen!))"
  )
