# A checkpoint outlives the run that wrote it, so the test home fills up.
# Every test that reads the buffer catalog then walks all of them: 1438 stale
# checkpoints took one 7-test file from 0.6s to 140s. Start each run empty.
File.rm_rf!(Compos.Core.BufferStore.dir())

# The same failure, one directory over. A leaked fixture outlives its run and
# fills the system temp directory. The file prompt lists that directory and
# annotates every entry, so 5558 entries cost 2.1s on the :ui lane, per
# keystroke that changes the directory. Sweep our own fixtures at the start.
#
# Two guards keep this safe: the prefix list names test fixtures only, never
# a directory the daemon owns, and the age floor spares anything recent, so
# the four parallel partitions cannot delete each other's live fixtures.
defmodule Compos.TestTmp do
  @prefixes ~w(nm-stub- compos-wt- chat-flat- chat-cxs- chat-revive-)
  @max_age_s 3600

  def sweep do
    tmp = System.tmp_dir!()
    now = System.os_time(:second)

    for name <- File.ls!(tmp),
        String.starts_with?(name, @prefixes),
        path = Path.join(tmp, name),
        stale?(path, now) do
      File.rm_rf(path)
    end
  end

  defp stale?(path, now) do
    case File.stat(path, time: :posix) do
      {:ok, %{mtime: mtime}} -> now - mtime > @max_age_s
      _ -> false
    end
  end
end

Compos.TestTmp.sweep()

# Every test names its temp folders by System.unique_integer, which starts
# over in each VM: a folder an earlier run left behind came back under the
# same name, with its old repo or index in it, and the test read that. This
# run gets a temp folder of its own, gone when the suite ends.
run_tmp =
  Path.join(System.tmp_dir!(), "compos-test-run-#{System.pid()}-#{System.os_time(:millisecond)}")

File.mkdir_p!(run_tmp)
System.put_env("TMPDIR", run_tmp)
ExUnit.after_suite(fn _ -> File.rm_rf(run_tmp) end)

# Each run owns its home, socket and desktop file (config/config.exs). Clear
# what dead runs left, and remove this run's files when it exits.
Compos.TestRun.sweep_dead()
Compos.TestRun.clean_at_exit()

# A tree-sitter grammar is a compiled artifact, not a fixture, so a test
# that needs one is excluded where it is missing rather than passing on an
# empty answer. The run then says "excluded", which a silent skip never
# does. Grammars live in the machine cache; a test run has its own, empty, so load
# the real ones read-only when they are there.
markdown_grammar? =
  Enum.all?(["markdown", "markdown-inline"], fn name ->
    # the machine cache; a compos from before the home split kept them in ~/.compos
    dir = Enum.find(["~/.cache/compos/grammars", "~/.compos/grammars"], &File.dir?(Path.expand(&1))) |> Kernel.||("~/.cache/compos/grammars") |> Path.expand()
    lib = Path.join(dir, name <> if(:os.type() |> elem(1) == :darwin, do: ".dylib", else: ".so"))
    query = Path.join(dir, name <> "-highlights.scm")

    File.exists?(lib) and File.exists?(query) and
      Compos.Core.TS.ts_load_grammar(name, lib, File.read!(query)) == "ok"
  end)

# The package tests (scheme/packages/**/NAME-test.scm) run apart from the
# kernel's: `mix test --include packages test/compos/package_suite_test.exs`.
# A test that kills the Session leaves every later test a fresh interpreter,
# without what this helper loads below and what earlier tests defined, so in
# a random order it fails a different hundred tests each run. Those run apart:
# `mix test --only session_restart`.
# The permissions red team (red_team) attacks the permissions and stays red
# until the permissions core lands: bin/red-team runs it and prints the score.
ExUnit.configure(
  exclude:
    [:packages, :load_order, :session_restart, :red_team] ++
      if(markdown_grammar?, do: [], else: [:markdown_grammar])
)

# The model catalog loads on its first lookup and takes seconds, so the test
# that looks first would wear that cost. Load it once here, beside the app
# loads below.
llmdb = Task.async(fn -> Compos.Core.ModelCatalog.warm() end)

# The apps the stock boot leaves out (see priv/init.scm) still have tests;
# the suite loads them once here, so a test sees the same world a user
# init that names them would.
for app <- ~w(title decide) do
  {:ok, _} = Compos.Core.Session.eval(~s{(load "#{app}.scm")})
end

# One adapter per chat in the suite: a shared adapter outlives its test by a
# linger and would hold the previous test's transport. acp_hub_test turns
# sharing back on for itself.
Application.put_env(:compos_core, :acp_share_adapters, false)

Task.await(llmdb, 60_000)

ExUnit.start()

# Most agent tests exercise chat behavior against this repository checkout.
# Disable automatic checkout creation unless a test covers worktree policy.
{:ok, _} =
  Compos.Core.Session.eval("(customize-set! 'agent-worktree-isolation #f)")
