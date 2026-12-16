defmodule Compos.Core.MetaDb do
  @moduledoc """
  Buffer metadata as SQLite rows, `meta.db` in the home: what a listing
  filters, searches and annotates, read with one query, never by asking
  each buffer.

  Core writes the facts. A buffer reports a change from the one place it
  publishes its row (`Events.broadcast_meta/2`), and a dropped row reports
  itself from `BufferView.forget/1`. This process reads each named row
  again from `BufferView`: a row there is written, a row gone is deleted.
  A burst is one transaction, and nothing waits on a timer. A start
  rebuilds every row from `BufferView`, so the file is derived: delete it
  and it comes back.

  Scheme writes what only Scheme knows: a buffer's icon, project and
  workspace (`put_labels/1`, when the buffer changes), and each group's
  label, face and note (`put_groups/1`). A rebuild keeps them.
  """

  use GenServer

  require Logger

  alias Compos.Core.{BufferView, Events}
  alias Exqlite.Sqlite3

  # what a buffer's annotation reads; `where/1` filters it
  @annotation_select "SELECT b.name, b.icon, b.mode, b.group_id, g.label, g.face, g.note, " <>
                       "b.project, b.workspace, b.path FROM buffers b " <>
                       "LEFT JOIN groups g ON g.id = b.group_id"

  # the fields a row can carry, each a column; any other name is #f
  @columns %{
    "name" => "b.name",
    "id" => "b.id",
    "path" => "b.path",
    "mode" => "b.mode",
    "title" => "coalesce(b.title, b.name)",
    "group" => "b.group_id",
    "group-id" => "b.group_id",
    "group-label" => "g.label",
    "modified" => "b.modified",
    "read-only" => "b.read_only",
    "agent" => "b.agent",
    "chat-id" => "b.chat_id",
    "icon" => "b.icon",
    "project" => "b.project",
    "workspace" => "b.workspace",
    "size" => "b.size",
    "summary" => "b.summary",
    "chat-log-id" => "b.chat_log_id",
    "chat-log-size" => "b.chat_log_size",
    "subagent-parent" => "b.subagent_parent",
    "workspace-root" => "b.workspace_root",
    "app-id" => "b.app_id",
    "render-mode" => "b.render_mode",
    "owner-parent" => "coalesce(op.name, b.owner_parent)",
    "attached" => "b.attached",
    "chat-was-running" => "b.chat_was_running",
    "buffer-selected" => "b.buffer_selected"
  }

  # the version `migrate/1` brings a file to; a running process behind it
  # (a hot reload keeps the old one) migrates on the next `ensure_started`
  @schema 3

  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  def path, do: Path.join(Compos.Core.state_dir(), "meta.db")

  @doc """
  Start it under the core supervisor when it is not running: a session
  that loaded this module after its start has no MetaDb yet.
  """
  def ensure_started do
    cond do
      !Process.whereis(__MODULE__) ->
        Supervisor.start_child(Compos.Core.Supervisor, __MODULE__)

      :persistent_term.get({__MODULE__, :schema}, 0) < @schema ->
        GenServer.call(__MODULE__, :migrate)

      true ->
        :ok
    end

    :ok
  end

  @doc "Scheme's labels for some buffers: `[[name, icon, project, workspace]]`."
  def put_labels(rows), do: GenServer.cast(__MODULE__, {:labels, rows})

  @doc "Every group: `[[id, label, face, note]]`. An unchanged list writes nothing."
  def put_groups(groups), do: GenServer.cast(__MODULE__, {:groups, groups})

  @doc """
  What the buffer annotator reads of each of NAMES, in order, as `[name,
  icon, mode, group, label, face, note, project, workspace, path]`; the
  columns are Scheme's. ICON is nil for a buffer with no labels yet.
  """
  def annotations(names), do: GenServer.call(__MODULE__, {:annotations, names})

  @doc """
  `annotations/1` for the rows OPTS selects (`query/1`'s filters and
  sort), in the database's order: a buffer prompt's whole candidate list
  from one query.
  """
  def candidates(opts), do: GenServer.call(__MODULE__, {:candidates, opts})

  @doc """
  `{TOTAL, ROWS}` for OPTS, a map with string keys:

    * `names`, `ids`, `paths`, `modes`, `groups`, `chat-ids` - only these
    * `exclude-names`, `exclude-modes`, `exclude-groups` - leave these out
    * `modified`, `has-path`, `ungrouped` - boolean row filters
    * `match` - space-separated terms; each is a case-blind substring of
      the name, title, path, mode, group label, project or workspace
    * `hidden`, `context-only` - keep those buffers too
    * `sort` - `recent` (default: `Compos.Core.Recent`'s order) or `name`
    * `offset`, `limit` - the page

  The filter, the sort and the page are SQL, all of them.
    * `fields` - what each row carries after its name: path mode title
      id group group-label modified read-only agent chat-id icon project
      workspace
  """
  def query(opts), do: GenServer.call(__MODULE__, {:query, opts})

  @impl true
  def init(opts) do
    path = Keyword.get(opts, :path, path())
    File.mkdir_p!(Path.dirname(path))
    {:ok, db} = Sqlite3.open(path)

    :ok =
      Sqlite3.execute(db, """
      PRAGMA journal_mode = WAL;
      PRAGMA synchronous = NORMAL;
      CREATE TABLE IF NOT EXISTS buffers (
        name TEXT PRIMARY KEY, id TEXT,
        path TEXT, mode TEXT, title TEXT, group_id TEXT,
        modified INTEGER, read_only INTEGER, context_only INTEGER,
        icon TEXT, project TEXT, workspace TEXT, agent TEXT,
        chat_id TEXT, size INTEGER, summary TEXT,
        chat_log_id TEXT, chat_log_size INTEGER, subagent_parent TEXT,
        workspace_root TEXT, app_id TEXT, render_mode TEXT,
        owner_parent TEXT, attached INTEGER,
        chat_was_running INTEGER, buffer_selected INTEGER);
      CREATE INDEX IF NOT EXISTS buffers_mode ON buffers (mode);
      CREATE INDEX IF NOT EXISTS buffers_group ON buffers (group_id);
      CREATE INDEX IF NOT EXISTS buffers_path ON buffers (path);
      CREATE TABLE IF NOT EXISTS groups (
        id TEXT PRIMARY KEY, label TEXT, face TEXT, note TEXT);
      """)

    migrate(db)
    Events.subscribe_meta()
    {:ok, %{db: db, groups: nil}, {:continue, :rebuild}}
  end

  @impl true
  def handle_continue(:rebuild, state) do
    names = BufferView.table() |> :ets.select([{{:"$1", :_}, [{:is_binary, :"$1"}], [:"$1"]}])
    known = state |> all("SELECT name FROM buffers", []) |> Enum.map(&hd/1)
    transaction(state, fn -> Enum.each(Enum.uniq(names ++ known), &sync(state, &1)) end)
    {:noreply, state}
  rescue
    ArgumentError -> {:noreply, state}
  end

  @impl true
  def handle_cast({:labels, rows}, state) do
    transaction(state, fn ->
      for [name, icon, project, workspace] <- rows do
        if absent?(state, name), do: sync(state, name)

        run(state, "UPDATE buffers SET icon = ?2, project = ?3, workspace = ?4 WHERE name = ?1", [
          name,
          str(icon),
          str(project),
          str(workspace)
        ])
      end
    end)

    {:noreply, state}
  end

  def handle_cast({:groups, groups}, %{groups: groups} = state), do: {:noreply, state}

  def handle_cast({:groups, groups}, state) do
    result =
      transaction(state, fn ->
        run(state, "DELETE FROM groups", [])

        for [id, label, face, note] <- groups, is_binary(id) do
          run(
            state,
            "INSERT OR REPLACE INTO groups (id, label, face, note) VALUES (?1, ?2, ?3, ?4)",
            [id, str(label), str(face), str(note)]
          )
        end
      end)

    # a refused write keeps the old list, so the same list tries again
    {:noreply, if(result == :ok, do: %{state | groups: groups}, else: state)}
  end

  @impl true
  def handle_call(:migrate, _from, state) do
    migrate(state.db)
    {:noreply, state} = handle_continue(:rebuild, state)
    {:reply, :ok, state}
  end

  def handle_call({:annotations, names}, _from, state) do
    state = catch_up(state)
    rows = annotation_rows(state)
    missing = Enum.reject(names, &Map.has_key?(rows, &1))

    rows =
      if missing == [] do
        rows
      else
        transaction(state, fn -> Enum.each(missing, &sync(state, &1)) end)
        annotation_rows(state)
      end

    {:reply, Enum.map(names, &[&1 | rows[&1] || []]), state}
  end

  def handle_call({:candidates, opts}, _from, state) do
    state = catch_up(state)
    join = recent_join(state, opts["sort"])
    {where, args} = where(opts)
    {:reply, all(state, @annotation_select <> join <> where <> order(opts["sort"]), args), state}
  end

  def handle_call({:query, opts}, _from, state) do
    state = catch_up(state)
    join = recent_join(state, opts["sort"])
    {where, args} = where(opts)
    from = " FROM buffers b LEFT JOIN groups g ON g.id = b.group_id" <> join <> where
    [[total]] = all(state, "SELECT count(*)" <> from, args)
    fields = List.wrap(opts["fields"] || [])
    bucket = opts["bucket"]

    owner_join =
      if "owner-parent" in fields or bucket == "owner-parent",
        do: " LEFT JOIN buffers op ON op.id = b.owner_parent",
        else: ""

    select_from =
      " FROM buffers b LEFT JOIN groups g ON g.id = b.group_id" <> owner_join <> join <> where

    cols = Enum.map(fields ++ List.wrap(bucket || []), &Map.get(@columns, &1, "NULL"))

    sql =
      "SELECT " <>
        Enum.join(["b.name" | cols], ", ") <>
        select_from <>
        order(opts["sort"], opts["group-by"]) <> " LIMIT ? OFFSET ?"

    rows = all(state, sql, args ++ [opts["limit"] || -1, opts["offset"] || 0])

    reply =
      if is_binary(bucket),
        do: buckets(rows),
        else: Enum.map(rows, fn [n | vs] -> [n | Enum.zip_with(fields, vs, &out/2)] end)

    {:reply, {total, reply}, state}
  end

  @impl true
  def handle_info({:buffer_meta, name, diff}, state) do
    {:noreply, write_events(state, drain([{name, diff}]))}
  end

  def handle_info(_, state), do: {:noreply, state}

  @impl true
  def terminate(_reason, state), do: Sqlite3.close(state.db)

  # a file from an older schema gets each column once
  defp migrate(db) do
    _ = Sqlite3.execute(db, "ALTER TABLE buffers ADD COLUMN agent TEXT")
    # the buffer's id is its stable key: a layout names its buffers by id
    _ = Sqlite3.execute(db, "ALTER TABLE buffers ADD COLUMN id TEXT")
    # a chat's id never changes; its name and its agent slug can
    _ = Sqlite3.execute(db, "ALTER TABLE buffers ADD COLUMN chat_id TEXT")
    _ = Sqlite3.execute(db, "ALTER TABLE buffers ADD COLUMN size INTEGER")
    _ = Sqlite3.execute(db, "ALTER TABLE buffers ADD COLUMN summary TEXT")
    _ = Sqlite3.execute(db, "ALTER TABLE buffers ADD COLUMN chat_log_id TEXT")
    _ = Sqlite3.execute(db, "ALTER TABLE buffers ADD COLUMN chat_log_size INTEGER")
    _ = Sqlite3.execute(db, "ALTER TABLE buffers ADD COLUMN subagent_parent TEXT")
    _ = Sqlite3.execute(db, "ALTER TABLE buffers ADD COLUMN workspace_root TEXT")
    _ = Sqlite3.execute(db, "ALTER TABLE buffers ADD COLUMN app_id TEXT")
    _ = Sqlite3.execute(db, "ALTER TABLE buffers ADD COLUMN render_mode TEXT")
    _ = Sqlite3.execute(db, "ALTER TABLE buffers ADD COLUMN owner_parent TEXT")
    _ = Sqlite3.execute(db, "ALTER TABLE buffers ADD COLUMN attached INTEGER")
    _ = Sqlite3.execute(db, "ALTER TABLE buffers ADD COLUMN chat_was_running INTEGER")
    _ = Sqlite3.execute(db, "ALTER TABLE buffers ADD COLUMN buffer_selected INTEGER")
    :ok = Sqlite3.execute(db, "CREATE INDEX IF NOT EXISTS buffers_id ON buffers (id)")
    :ok = Sqlite3.execute(db, "CREATE INDEX IF NOT EXISTS buffers_chat_id ON buffers (chat_id)")
    :ok = Sqlite3.execute(db, "CREATE INDEX IF NOT EXISTS buffers_workspace_root ON buffers (workspace_root)")
    :ok = Sqlite3.execute(db, "CREATE INDEX IF NOT EXISTS buffers_app_id ON buffers (app_id)")
    :ok = Sqlite3.execute(db, "CREATE INDEX IF NOT EXISTS buffers_render_mode ON buffers (render_mode)")
    :persistent_term.put({__MODULE__, :schema}, @schema)
  end

  # A batch the file refused (busy) stays pending and goes first in the
  # next write: the next event or the next read, which catches up before
  # it answers. No timer retries it. After @busy_tries refusals in a row
  # the batch is dropped, and the drop is logged as an error with its names.
  @busy_tries 5

  defp write_events(state, events) do
    batch = Map.get(state, :pending, []) ++ events

    case write_batch(state, batch) do
      :ok ->
        state |> Map.put(:pending, []) |> Map.put(:busy, 0)

      {:error, why} ->
        tries = Map.get(state, :busy, 0) + 1

        if tries >= @busy_tries do
          names = batch |> Enum.flat_map(fn {n, d} -> names_of(n, d) end) |> Enum.uniq()

          Logger.error(
            "meta-db: dropped a batch of #{length(names)} rows after #{tries} tries (#{why}): " <>
              Enum.join(Enum.take(names, 20), ", ")
          )

          state |> Map.put(:pending, []) |> Map.put(:busy, 0)
        else
          state |> Map.put(:pending, batch) |> Map.put(:busy, tries)
        end
    end
  end

  defp write_batch(state, events) do
    transaction(state, fn ->
      # a rename moves the old row, so the buffer keeps what Scheme wrote
      # of it; a row for the new name already there wins
      for {n, d} <- events, {was, now} <- renames(n, d) do
        run(state, "UPDATE OR IGNORE buffers SET name = ?2 WHERE name = ?1", [was, now])
      end

      events
      |> Enum.flat_map(fn {n, d} -> names_of(n, d) end)
      |> Enum.uniq()
      |> Enum.each(&sync(state, &1))
    end)
  end

  # A buffer reports a change before it answers whoever changed it, so a
  # reader that has just changed a buffer finds the report queued here.
  # Every read writes what is queued first, and never answers stale.
  # A batch still pending from a busy file is written here too.
  defp catch_up(state) do
    case {drain([]), Map.get(state, :pending, [])} do
      {[], []} -> state
      {events, _} -> write_events(state, events)
    end
  end

  # everything already queued joins the burst, oldest first
  defp drain(acc) do
    receive do
      {:buffer_meta, name, diff} -> drain([{name, diff} | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  # a rename names both rows

  defp names_of(name, %{was: was}) when is_binary(was), do: [name, was]
  defp names_of(name, _), do: [name]

  defp renames(name, %{was: was}) when is_binary(was), do: [{was, name}]
  defp renames(_, _), do: []

  # The row BufferView holds now is the truth: written when it is there,
  # deleted when it is gone. The labels stay with a written row.
  defp sync(state, name) do
    case facts(name) do
      {:ok, facts} ->
        run(
          state,
          """
          INSERT INTO buffers (name, path, mode, title, group_id, modified, read_only, context_only, agent, id, chat_id,
            size, summary, chat_log_id, chat_log_size, subagent_parent, workspace_root, app_id, render_mode,
            owner_parent, attached, chat_was_running, buffer_selected)
          VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12, ?13, ?14, ?15, ?16, ?17, ?18, ?19, ?20, ?21, ?22, ?23)
          ON CONFLICT (name) DO UPDATE SET id = excluded.id, path = excluded.path, mode = excluded.mode,
            title = excluded.title, group_id = excluded.group_id, modified = excluded.modified,
            read_only = excluded.read_only, context_only = excluded.context_only,
            agent = excluded.agent, chat_id = excluded.chat_id,
            size = excluded.size, summary = excluded.summary,
            chat_log_id = excluded.chat_log_id, chat_log_size = excluded.chat_log_size,
            subagent_parent = excluded.subagent_parent, workspace_root = excluded.workspace_root,
            app_id = excluded.app_id, render_mode = excluded.render_mode,
            owner_parent = excluded.owner_parent, attached = excluded.attached,
            chat_was_running = excluded.chat_was_running, buffer_selected = excluded.buffer_selected
          """,
          facts
        )

      :error ->
        run(state, "DELETE FROM buffers WHERE name = ?1", [name])
    end
  end

  defp facts(name) do
    keys =
      ~w(mode-name group-id list-title chat-title context-only agent-slug chat-id
         chat-summary chat-log-id chat-log-size subagent-parent workspace-root
         app-id render-mode relations chat-was-running buffer-selected)

    case BufferView.project(name, [:path, :modified, :read_only, :id, :size], keys) do
      {:ok,
       [
         path,
         modified,
         ro,
         id,
         size,
         mode,
         gid,
         title,
         chat_title,
         ctx,
         agent,
         chat_id,
         summary,
         log_id,
         log_size,
         sub_parent,
         ws_root,
         app_id,
         render_mode,
         rels,
         was_running,
         selected
       ]} ->
        {:ok,
         [
           name,
           str(path),
           str(mode),
           title_of(name, title, chat_title),
           str(gid),
           flag(modified),
           flag(ro),
           flag(ctx),
           str(agent),
           str(id),
           str(chat_id),
           int(size),
           str(summary),
           str(log_id),
           int(log_size),
           str(sub_parent),
           str(ws_root),
           str(app_id),
           str(render_mode),
           relation_parent(rels, "owner"),
           attached_flag(rels),
           flag(was_running),
           flag(selected)
         ]}

      _ ->
        :error
    end
  end

  defp relation_parent(rels, kind) when is_list(rels) do
    Enum.find_value(rels, fn
      [{:sym, ^kind}, parent | _] when is_binary(parent) -> parent
      [^kind, parent | _] when is_binary(parent) -> parent
      _ -> nil
    end)
  end

  defp relation_parent(_, _), do: nil

  defp attached_flag(rels) do
    if relation_parent(rels, "companion") || relation_parent(rels, "inline"), do: 1, else: 0
  end

  # a list names a row by its `list-title`, a chat by its `chat-title`
  defp title_of(name, title, chat_title),
    do: Enum.find([title, chat_title], name, &(is_binary(&1) and &1 != ""))

  defp absent?(state, name), do: all(state, "SELECT 1 FROM buffers WHERE name = ?1", [name]) == []

  defp annotation_rows(state) do
    state |> all(@annotation_select, []) |> Map.new(fn [n | r] -> {n, r} end)
  end

  defp where(opts) do
    {clauses, args} =
      [
        in_clause("b.name", opts["names"]),
        in_clause("b.id", opts["ids"]),
        in_clause("b.path", opts["paths"]),
        modes_clause(opts["modes"], opts["agents"] == true),
        in_clause("coalesce(b.mode, '')", opts["exclude-modes"], "NOT IN"),
        in_clause("b.group_id", opts["groups"]),
        in_clause("coalesce(b.group_id, '')", opts["exclude-groups"], "NOT IN"),
        in_clause("b.chat_id", opts["chat-ids"]),
        in_clause("b.workspace_root", opts["workspace-roots"]),
        in_clause("b.app_id", opts["app-ids"]),
        if(opts["has-app"] == true, do: {"b.app_id IS NOT NULL AND b.app_id <> ''", []}, else: nil),
        in_clause("b.render_mode", opts["render-modes"]),
        if(opts["chat-was-running"] == true, do: {"coalesce(b.chat_was_running, 0) = 1", []}, else: nil),
        if(opts["selected"] == true, do: {"coalesce(b.buffer_selected, 0) = 1", []}, else: nil),
        in_clause("b.name", opts["exclude-names"], "NOT IN"),
        dirs_clause(opts["dirs"]),
        if(opts["modified"] == true, do: {"coalesce(b.modified, 0) = 1", []}, else: nil),
        if(opts["has-path"] == true, do: {"b.path IS NOT NULL AND b.path <> ''", []}, else: nil),
        if(opts["ungrouped"] == true, do: {"(b.group_id IS NULL OR b.group_id = '')", []}, else: nil),
        if(opts["hidden"] == true, do: nil, else: {"substr(b.name, 1, 1) <> ' '", []}),
        if(opts["context-only"] == true, do: nil, else: {"coalesce(b.context_only, 0) = 0", []})
        | match_clauses(opts["match"])
      ]
      |> Enum.reject(&is_nil/1)
      |> Enum.reduce({[], []}, fn {c, a}, {cs, as} -> {[c | cs], as ++ a} end)

    case clauses do
      [] -> {"", args}
      cs -> {" WHERE " <> Enum.join(Enum.reverse(cs), " AND "), args}
    end
  end

  # the modes, and with AGENTS every agent's buffer whatever its mode
  defp modes_clause(modes, agents?) do
    case {in_clause("b.mode", modes), agents?} do
      {nil, false} -> nil
      {nil, true} -> {"b.agent IS NOT NULL", []}
      {c, false} -> c
      {{c, a}, true} -> {"(" <> c <> " OR b.agent IS NOT NULL)", a}
    end
  end

  # a buffer with no path is under every directory
  defp dirs_clause(v) when v in [nil, false, []], do: nil

  defp dirs_clause(dirs) do
    ds = List.wrap(dirs)
    c = Enum.map_join(ds, " OR ", fn _ -> "substr(b.path, 1, length(?)) = ?" end)
    {"(b.path IS NULL OR " <> c <> ")", Enum.flat_map(ds, &[&1, &1])}
  end

  defp in_clause(col, v, op \\ "IN")
  defp in_clause(_col, v, _op) when v in [nil, false, []], do: nil

  defp in_clause(col, v, op) do
    vs = List.wrap(v)
    {col <> " " <> op <> " (" <> Enum.map_join(vs, ", ", fn _ -> "?" end) <> ")", vs}
  end

  @searched ~w(b.name b.title b.path b.mode g.label b.project b.workspace)

  defp match_clauses(q) when is_binary(q) do
    for term <- String.split(q, " ", trim: true) do
      like = "%" <> String.replace(term, ["\\", "%", "_"], &("\\" <> &1)) <> "%"
      c = Enum.map_join(@searched, " OR ", &(&1 <> " LIKE ? ESCAPE '\\'"))
      {"(" <> c <> ")", List.duplicate(like, length(@searched))}
    end
  end

  defp match_clauses(_), do: []

  # the sections first, when the rows come section by section
  defp order(sort, section \\ nil) do
    by =
      case sort do
        "name" -> "lower(coalesce(b.title, b.name)), b.name"
        _recent -> "coalesce(r.seq, 0) DESC, b.name"
      end

    case section do
      "group" -> " ORDER BY coalesce(b.group_id, ''), " <> by
      "mode" -> " ORDER BY coalesce(b.mode, ''), " <> by
      _ -> " ORDER BY " <> by
    end
  end

  # The recent sort ranks by `Compos.Core.Recent`, the one owner of the
  # order: a temp table takes its ranks before each query, one insert
  defp recent_join(_state, "name"), do: ""

  defp recent_join(state, _recent) do
    ranks = Jason.encode!(Enum.map(Compos.Core.Recent.ranks(), &Tuple.to_list/1))

    :ok =
      Sqlite3.execute(state.db, """
      CREATE TEMP TABLE IF NOT EXISTS recent (name TEXT PRIMARY KEY, seq INTEGER);
      DELETE FROM temp.recent;
      """)

    run(state, "INSERT OR REPLACE INTO temp.recent SELECT value ->> 0, value ->> 1 FROM json_each(?)", [ranks])
    " LEFT JOIN temp.recent r ON r.name = b.name"
  end

  # rows whose last value is the key, as `[KEY | NAMES]` in the order of
  # their first row; a row with no key is in none
  defp buckets(rows) do
    {order, by} =
      Enum.reduce(rows, {[], %{}}, fn [n | vs], {order, acc} ->
        case List.last(vs) do
          nil -> {order, acc}
          k when is_map_key(acc, k) -> {order, Map.update!(acc, k, &[n | &1])}
          k -> {[k | order], Map.put(acc, k, [n])}
        end
      end)

    order |> Enum.reverse() |> Enum.map(&[&1 | Enum.reverse(by[&1])])
  end

  defp out(f, v)
       when f in ["modified", "read-only", "attached", "chat-was-running", "buffer-selected"],
       do: v == 1

  defp out(_f, v), do: v

  defp int(v) when is_integer(v), do: v
  defp int(_), do: nil

  defp str(v) when is_binary(v), do: v
  defp str(_), do: nil

  defp flag(v) when v in [nil, false], do: 0
  defp flag(_), do: 1

  # One batch, all or nothing: `:ok`, or `{:error, WHY}` after a rollback.
  # Another connection on the file (a second VM, a test run beside the
  # daemon) can hold the write lock; SQLite then waits up to the busy
  # timeout for it, and a batch that still finds it held answers the error
  # instead of losing its rows. BEGIN IMMEDIATE takes the lock first, so a
  # busy file fails before any row is written.
  defp transaction(state, f) do
    try do
      :ok =
        Sqlite3.execute(
          state.db,
          "PRAGMA busy_timeout = " <> Integer.to_string(busy_timeout_ms())
        )

      :ok = Sqlite3.execute(state.db, "BEGIN IMMEDIATE")
      f.()
      :ok = Sqlite3.execute(state.db, "COMMIT")
    rescue
      e ->
        Sqlite3.execute(state.db, "ROLLBACK")
        Logger.warning("meta-db: " <> Exception.message(e))
        {:error, Exception.message(e)}
    end
  end

  defp busy_timeout_ms, do: Application.get_env(:compos_core, :meta_db_busy_timeout_ms, 1_000)

  defp run(state, sql, args) do
    {:ok, stmt} = Sqlite3.prepare(state.db, sql)

    try do
      :ok = Sqlite3.bind(stmt, args)
      :done = Sqlite3.step(state.db, stmt)
      :ok
    after
      Sqlite3.release(state.db, stmt)
    end
  end

  defp all(state, sql, args) do
    {:ok, stmt} = Sqlite3.prepare(state.db, sql)

    try do
      :ok = Sqlite3.bind(stmt, args)
      {:ok, rows} = Sqlite3.fetch_all(state.db, stmt)
      rows
    after
      Sqlite3.release(state.db, stmt)
    end
  end
end
