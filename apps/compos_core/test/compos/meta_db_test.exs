defmodule Compos.Core.MetaDbTest do
  use ExUnit.Case, async: false

  alias Compos.Core.{Buffer, MetaDb}
  alias Exqlite.Sqlite3

  # Another connection on meta.db (a second VM, a test run beside the
  # daemon) holds the write lock. A batch that finds the file busy used to
  # roll back and lose its rows; now it stays pending and the next read
  # writes it before it answers.
  test "a busy write is kept and its rows land when the file is free" do
    MetaDb.ensure_started()
    was = Application.get_env(:compos_core, :meta_db_busy_timeout_ms)
    # fail at once on the lock: no wait, so the refusal is certain
    Application.put_env(:compos_core, :meta_db_busy_timeout_ms, 0)
    {:ok, other} = Sqlite3.open(MetaDb.path())

    try do
      :ok = Sqlite3.execute(other, "BEGIN IMMEDIATE")
      name = "zz-mdb-busy-#{System.unique_integer([:positive])}"
      Compos.Core.create_buffer(name)
      id = Buffer.id(name)

      # the buffer reported before create answered: this waits for the write
      state = :sys.get_state(MetaDb)
      assert Map.get(state, :busy, 0) >= 1, "the write found the file busy"
      assert Map.get(state, :pending, []) != [], "and kept the batch"

      :ok = Sqlite3.execute(other, "ROLLBACK")

      assert {1, [[^name]]} =
               MetaDb.query(%{"ids" => [id], "hidden" => true, "context-only" => true})

      assert Map.get(:sys.get_state(MetaDb), :pending, []) == []
    after
      Sqlite3.close(other)

      if was,
        do: Application.put_env(:compos_core, :meta_db_busy_timeout_ms, was),
        else: Application.delete_env(:compos_core, :meta_db_busy_timeout_ms)
    end
  end

  # A layout names its buffers by id; a buffer just made, never changed,
  # must already have its row.
  test "a new buffer has its row before its first change" do
    MetaDb.ensure_started()
    name = "zz-mdb-new-#{System.unique_integer([:positive])}"
    Compos.Core.create_buffer(name)
    id = Buffer.id(name)

    assert {1, [[^name]]} =
             MetaDb.query(%{"ids" => [id], "hidden" => true, "context-only" => true})
  end

  # The recent order has one owner, Compos.Core.Recent. A move there, with
  # no word to meta.db, is the order the recent sort answers.
  test "the recent sort is Recent's order" do
    MetaDb.ensure_started()
    n = System.unique_integer([:positive])
    [a, b] = names = ["zz-mdb-ra-#{n}", "zz-mdb-rb-#{n}"]
    Enum.each(names, &Compos.Core.create_buffer/1)
    q = %{"names" => names, "sort" => "recent"}

    Compos.Core.Recent.bump(a)
    Compos.Core.Recent.bump(b)
    assert {2, [[^b], [^a]]} = MetaDb.query(q)
    assert [^b, ^a] = Enum.map(MetaDb.candidates(q), &hd/1)

    Compos.Core.Recent.bump(a)
    assert {2, [[^a], [^b]]} = MetaDb.query(q)

    Compos.Core.Recent.bury(a)
    assert {2, [[^b], [^a]]} = MetaDb.query(q)
  end

  test "query filters by paths, has-path, modified, ungrouped, and exclude-groups" do
    MetaDb.ensure_started()
    n = System.unique_integer([:positive])
    file_path = "/tmp/zz-mdb-file-#{n}.txt"
    File.write!(file_path, "hello\n")

    on_exit(fn -> File.rm(file_path) end)

    {:ok, file_buf} = Compos.Core.open_file(file_path)
    plain_buf = "zz-mdb-plain-#{n}"
    grouped_buf = "zz-mdb-grouped-#{n}"
    names = [file_buf, plain_buf, grouped_buf]

    Buffer.insert(file_buf, "edit")
    Compos.Core.create_buffer(plain_buf)
    Compos.Core.create_buffer(grouped_buf)
    Buffer.set_local(grouped_buf, "group-id", "grp-a-#{n}")

    assert {1, [[^file_buf]]} =
             MetaDb.query(%{"names" => names, "paths" => [file_path]})

    assert {1, [[^file_buf]]} =
             MetaDb.query(%{"names" => names, "has-path" => true})

    assert {1, [[^file_buf]]} =
             MetaDb.query(%{"names" => names, "has-path" => true, "modified" => true})

    assert {2, ungrouped} =
             MetaDb.query(%{"names" => names, "ungrouped" => true, "sort" => "name"})

    assert Enum.sort(Enum.map(ungrouped, &hd/1)) == Enum.sort([file_buf, plain_buf])

    assert {2, excluded} =
             MetaDb.query(%{
               "names" => names,
               "exclude-groups" => ["grp-a-#{n}"],
               "sort" => "name"
             })

    assert Enum.sort(Enum.map(excluded, &hd/1)) == Enum.sort([file_buf, plain_buf])
  end

  test "query projects and filters extended listing metadata columns" do
    MetaDb.ensure_started()
    n = System.unique_integer([:positive])
    buf = "zz-mdb-ext-#{n}"
    Compos.Core.create_buffer(buf)
    Buffer.append(buf, "hello world")

    Buffer.set_locals(buf, %{
      "chat-summary" => "brief summary",
      "chat-log-id" => "log-#{n}",
      "chat-log-size" => 4096,
      "subagent-parent" => "a0",
      "workspace-root" => "/tmp/ws-#{n}",
      "app-id" => "app:#{n}",
      "render-mode" => "app",
      "chat-was-running" => true,
      "buffer-selected" => true,
      "relations" => [
        [{:sym, "owner"}, "*parent*", []],
        [{:sym, "companion"}, "*doc*", []]
      ]
    })

    assert {1,
            [[
              ^buf,
              11,
              "brief summary",
              log_id,
              4096,
              "a0",
              ws,
              app,
              "app",
              "*parent*",
              true,
              true,
              true
            ]]} =
             MetaDb.query(%{
               "names" => [buf],
               "fields" => [
                 "size",
                 "summary",
                 "chat-log-id",
                 "chat-log-size",
                 "subagent-parent",
                 "workspace-root",
                 "app-id",
                 "render-mode",
                 "owner-parent",
                 "attached",
                 "chat-was-running",
                 "buffer-selected"
               ]
             })

    assert log_id == "log-#{n}"
    assert ws == "/tmp/ws-#{n}"
    assert app == "app:#{n}"

    assert {1, [[^buf]]} = MetaDb.query(%{"names" => [buf], "workspace-roots" => [ws]})
    assert {1, [[^buf]]} = MetaDb.query(%{"names" => [buf], "app-ids" => [app]})
    assert {1, [[^buf]]} = MetaDb.query(%{"names" => [buf], "has-app" => true})
    assert {1, [[^buf]]} = MetaDb.query(%{"names" => [buf], "render-modes" => ["app"]})
    assert {1, [[^buf]]} = MetaDb.query(%{"names" => [buf], "chat-was-running" => true})
    assert {1, [[^buf]]} = MetaDb.query(%{"names" => [buf], "selected" => true})
  end

  test "owner-parent resolves a buffer id to the parent's current name across renames" do
    MetaDb.ensure_started()
    n = System.unique_integer([:positive])
    parent = "zz-mdb-parent-\#{n}"
    renamed = "zz-mdb-parent-renamed-\#{n}"
    child = "zz-mdb-child-\#{n}"
    Compos.Core.create_buffer(parent)
    Compos.Core.create_buffer(child)

    on_exit(fn ->
      for b <- [parent, renamed, child], Buffer.exists?(b), do: Compos.Core.kill_buffer(b)
    end)

    pid = Buffer.id(parent)
    Buffer.set_local(child, "relations", [[{:sym, "owner"}, pid, []]])

    assert {1, [[^child, ^parent]]} =
             MetaDb.query(%{"names" => [child], "fields" => ["owner-parent"]})

    {:ok, ^renamed} = Compos.Core.rename_buffer(parent, renamed)

    assert {1, [[^child, ^renamed]]} =
             MetaDb.query(%{"names" => [child], "fields" => ["owner-parent"]})
  end
end
