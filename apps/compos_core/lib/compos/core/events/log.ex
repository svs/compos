defmodule Compos.Core.Events.Log do
  @moduledoc """
  The durable half of `Compos.Core.Events`: an append-only log of events
  and the saved position of each subscriber, in one SQLite file.

  An event is a sequence number, a topic ("mail:svs", "whatsapp:JID",
  "chat:..."), a kind, data and a time in seconds. Kind and data are
  Scheme values (strings, numbers, `{:sym, name}`, lists), kept as terms,
  so what Scheme publishes reads back the same.

  A write is on disk before `append/3` returns. The log keeps
  `:events_retain_days` of events (default 7) and drops older ones at
  start and once a day. The newest event of each topic always stays, and
  what is dropped is first counted into `daily` (day, topic family, kind,
  count), so trends outlive the window. Positions are never dropped: a subscriber further
  behind than the retention simply starts at the oldest event kept.

  The log does not run subscribers. After a burst of appends it tells
  Scheme once (`events-arrived!`), and Scheme reads what it has not yet
  delivered. Scheme owns subscribers, views and policy
  (`scheme/packages/events.scm`).

  Workflows (`Compos.Core.Workflow`) consume the log in Elixir. Each append
  reaches them as a message, `{:event_appended, seq, topic}`, and a
  workflow's batch lands through `commit/5`: its events, its once keys and
  its new position in one transaction, fenced on the position it read
  from. The `once` table keeps what `once!` recorded, for as long as the
  file lives.
  """

  use GenServer

  alias Compos.Core.Session
  alias Exqlite.Sqlite3

  @notify_ms 50
  @notify_fn "events-arrived!"
  @prune_ms 24 * 60 * 60 * 1000

  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc "Append one event. Answer its seq."
  def append(topic, kind, data, at \\ nil) when is_binary(topic),
    do: GenServer.call(__MODULE__, {:append, topic, kind, data, at})

  @doc "At most LIMIT events after SEQ whose topic PATTERN matches, oldest first. A nil PATTERN matches every topic."
  def read(after_seq, pattern, limit),
    do: GenServer.call(__MODULE__, {:read, after_seq || 0, pattern, limit})

  @doc "At most LIMIT events whose topic PATTERN matches, newest first."
  def newest(pattern, limit), do: GenServer.call(__MODULE__, {:newest, pattern, limit})

  @doc "The seq of the newest event, or 0."
  def seq, do: GenServer.call(__MODULE__, :seq)

  @doc "The daily counts of pruned events whose topic family is FAMILY (nil: every family), newest day first: {day, family, kind, n}."
  def daily(family), do: GenServer.call(__MODULE__, {:daily, family})

  @doc "At most LIMIT events after SEQ whose topic matches any of PATTERNS, oldest first."
  def read_any(after_seq, patterns, limit) when is_list(patterns),
    do: GenServer.call(__MODULE__, {:read_any, after_seq || 0, patterns, limit})

  @doc """
  Commit one workflow batch in a single transaction: EVENTS ({topic, kind,
  data}) appended, ONCES ({key, value}) recorded, and the position NAME
  moved from EXPECTED to UPTO. Nothing is written unless NAME still stands
  at EXPECTED: a rewind, or a second runner, between the read and the
  commit makes the batch a no-op. So a batch commits exactly once. Answer
  `{:ok, seqs}` or `{:error, :moved}`.
  """
  def commit(name, expected, upto, events, onces),
    do: GenServer.call(__MODULE__, {:commit, name, expected, upto, events, onces})

  @doc "The value once! recorded under KEY: `{:ok, value}`, or `:none`."
  def once(key), do: GenServer.call(__MODULE__, {:once, key})

  @doc "Record VALUE under KEY unless a value is there already. Answer the value that stands."
  def put_once(key, value), do: GenServer.call(__MODULE__, {:put_once, key, value})

  def position(name), do: GenServer.call(__MODULE__, {:position, name})
  def set_position(name, seq), do: GenServer.call(__MODULE__, {:set_position, name, seq})
  def forget(name), do: GenServer.call(__MODULE__, {:forget, name})

  @doc "Store or replace a durable event listener row. Preserves created_at on update."
  def put_listener(id, spec, cursor) when is_binary(id) and is_integer(cursor),
    do: GenServer.call(__MODULE__, {:put_listener, id, spec, cursor})

  @doc "Update the spec of an existing listener without moving its cursor."
  def update_listener_spec(id, spec) when is_binary(id),
    do: GenServer.call(__MODULE__, {:update_listener_spec, id, spec})

  @doc "Fetch one durable listener row by id, or nil."
  def get_listener(id) when is_binary(id),
    do: GenServer.call(__MODULE__, {:get_listener, id})

  @doc "All live durable listeners, oldest first."
  def list_listeners, do: GenServer.call(__MODULE__, :list_listeners)

  @doc "Delete one durable listener row."
  def delete_listener(id) when is_binary(id),
    do: GenServer.call(__MODULE__, {:delete_listener, id})

  @doc """
  Commit one listener delivery in a single SQLite transaction: append EVENTS,
  and either delete the listener (when DROP? is true) or advance its cursor
  from EXPECTED to UPTO. Nothing is written unless the listener still exists
  at EXPECTED. Answer `{:ok, seqs}` or `{:error, :moved}`.
  """
  def commit_listener(id, expected, upto, drop?, events)
      when is_binary(id) and is_integer(expected) and is_integer(upto) and is_boolean(drop?),
      do: GenServer.call(__MODULE__, {:commit_listener, id, expected, upto, drop?, events})

  @doc "Load EVENTS (maps with seq, topic, kind, data, at) and POSITIONS ({name, seq}) into an empty log. Answer how many events went in."
  def import(events, positions), do: GenServer.call(__MODULE__, {:import, events, positions}, 60_000)

  def path, do: Path.join(Compos.Core.state_dir(), "events.db")

  # --- server ----------------------------------------------------------------

  @impl true
  def init(opts) do
    path = Keyword.get(opts, :path, path())
    File.mkdir_p!(Path.dirname(path))
    {:ok, db} = Sqlite3.open(path)

    :ok =
      Sqlite3.execute(db, """
      PRAGMA journal_mode = WAL;
      PRAGMA synchronous = NORMAL;
      CREATE TABLE IF NOT EXISTS events (
        seq INTEGER PRIMARY KEY AUTOINCREMENT,
        topic TEXT NOT NULL,
        kind BLOB,
        data BLOB,
        at INTEGER NOT NULL);
      CREATE INDEX IF NOT EXISTS events_topic ON events (topic, seq);
      CREATE INDEX IF NOT EXISTS events_at ON events (at);
      CREATE TABLE IF NOT EXISTS positions (
        name BLOB PRIMARY KEY,
        seq INTEGER NOT NULL);
      CREATE TABLE IF NOT EXISTS once (
        key BLOB PRIMARY KEY,
        value BLOB,
        at INTEGER NOT NULL);
      CREATE TABLE IF NOT EXISTS listeners (
        id TEXT PRIMARY KEY,
        spec BLOB NOT NULL,
        cursor INTEGER NOT NULL,
        created_at INTEGER NOT NULL,
        updated_at INTEGER NOT NULL);
      """)

    state = %{db: db, notify: nil}
    prune(state)
    Process.send_after(self(), :prune, @prune_ms)
    {:ok, state}
  end

  @impl true
  def handle_call({:append, topic, kind, data, at}, _from, state) do
    seq = insert_event(state, topic, kind, data, at || System.os_time(:second))
    announce([{seq, topic}])
    {:reply, seq, arm(state)}
  end

  def handle_call({:read_any, after_seq, patterns, limit}, _from, state) do
    {where, args} = topics_where(patterns)

    rows =
      all(
        state,
        "SELECT seq, topic, kind, data, at FROM events WHERE seq > ?1" <>
          where <> " ORDER BY seq LIMIT ?2",
        [after_seq, limit] ++ args
      )

    {:reply, Enum.map(rows, &event/1), state}
  end

  def handle_call({:commit, name, expected, upto, events, onces}, _from, state) do
    ensure_once(state)

    if position_of(state, name) != expected do
      {:reply, {:error, :moved}, state}
    else
      :ok = Sqlite3.execute(state.db, "BEGIN IMMEDIATE")

      try do
        at = System.os_time(:second)
        appended = for {topic, kind, data} <- events, do: {insert_event(state, topic, kind, data, at), topic}

        for {key, value} <- onces do
          run(state, "INSERT OR IGNORE INTO once (key, value, at) VALUES (?1, ?2, ?3)", [
            key(key),
            {:blob, :erlang.term_to_binary(value)},
            at
          ])
        end

        put_position(state, name, upto)
        :ok = Sqlite3.execute(state.db, "COMMIT")
        announce(appended)
        {:reply, {:ok, Enum.map(appended, &elem(&1, 0))}, arm(state)}
      rescue
        e ->
          Sqlite3.execute(state.db, "ROLLBACK")
          {:reply, {:error, Exception.message(e)}, state}
      end
    end
  end

  def handle_call({:once, key}, _from, state) do
    ensure_once(state)

    case all(state, "SELECT value FROM once WHERE key = ?1", [key(key)]) do
      [[value]] -> {:reply, {:ok, :erlang.binary_to_term(value)}, state}
      [] -> {:reply, :none, state}
    end
  end

  def handle_call({:put_once, key, value}, _from, state) do
    ensure_once(state)

    run(state, "INSERT OR IGNORE INTO once (key, value, at) VALUES (?1, ?2, ?3)", [
      key(key),
      {:blob, :erlang.term_to_binary(value)},
      System.os_time(:second)
    ])

    [[stands]] = all(state, "SELECT value FROM once WHERE key = ?1", [key(key)])
    {:reply, :erlang.binary_to_term(stands), state}
  end

  def handle_call({:read, after_seq, pattern, limit}, _from, state) do
    {where, args} = topic_where(pattern)

    rows =
      all(
        state,
        "SELECT seq, topic, kind, data, at FROM events WHERE seq > ?1" <>
          where <> " ORDER BY seq LIMIT ?2",
        [after_seq, limit] ++ args
      )

    {:reply, Enum.map(rows, &event/1), state}
  end

  def handle_call({:newest, pattern, limit}, _from, state) do
    {:reply, Enum.map(newest(state, pattern, limit), &event/1), state}
  end

  def handle_call(:seq, _from, state) do
    [[seq]] = all(state, "SELECT coalesce(max(seq), 0) FROM events", [])
    {:reply, seq, state}
  end

  def handle_call({:daily, family}, _from, state) do
    ensure_daily(state)
    {where, args} = if family, do: {"WHERE family = ?1", [family]}, else: {"", []}

    rows =
      for [day, fam, kind, n] <- all(state, "SELECT day, family, kind, n FROM daily #{where} ORDER BY day DESC, family", args),
          do: {day, fam, :erlang.binary_to_term(kind), n}

    {:reply, rows, state}
  end

  def handle_call({:position, name}, _from, state) do
    case all(state, "SELECT seq FROM positions WHERE name = ?1", [key(name)]) do
      [[seq]] -> {:reply, seq, state}
      [] -> {:reply, nil, state}
    end
  end

  def handle_call({:set_position, name, seq}, _from, state) do
    run(
      state,
      "INSERT INTO positions (name, seq) VALUES (?1, ?2) ON CONFLICT (name) DO UPDATE SET seq = ?2",
      [key(name), seq]
    )

    {:reply, :ok, state}
  end

  def handle_call({:forget, name}, _from, state) do
    run(state, "DELETE FROM positions WHERE name = ?1", [key(name)])
    {:reply, :ok, state}
  end

  def handle_call({:put_listener, id, spec, cursor}, _from, state) do
    ensure_listeners(state)
    now = System.os_time(:second)

    run(
      state,
      """
      INSERT INTO listeners (id, spec, cursor, created_at, updated_at)
      VALUES (?1, ?2, ?3, ?4, ?4)
      ON CONFLICT (id) DO UPDATE SET spec = ?2, cursor = ?3, updated_at = ?4
      """,
      [id, {:blob, :erlang.term_to_binary(spec)}, cursor, now]
    )

    {:reply, :ok, state}
  end

  def handle_call({:update_listener_spec, id, spec}, _from, state) do
    ensure_listeners(state)
    now = System.os_time(:second)

    case all(state, "SELECT 1 FROM listeners WHERE id = ?1", [id]) do
      [[1]] ->
        run(
          state,
          "UPDATE listeners SET spec = ?1, updated_at = ?2 WHERE id = ?3",
          [{:blob, :erlang.term_to_binary(spec)}, now, id]
        )

        {:reply, :ok, state}

      [] ->
        {:reply, {:error, :not_found}, state}
    end
  end

  def handle_call({:get_listener, id}, _from, state) do
    ensure_listeners(state)

    case all(state, "SELECT id, spec, cursor, created_at, updated_at FROM listeners WHERE id = ?1", [id]) do
      [row] -> {:reply, listener_row(row), state}
      [] -> {:reply, nil, state}
    end
  end

  def handle_call(:list_listeners, _from, state) do
    ensure_listeners(state)

    rows =
      all(state, "SELECT id, spec, cursor, created_at, updated_at FROM listeners ORDER BY created_at ASC, id ASC", [])

    {:reply, Enum.map(rows, &listener_row/1), state}
  end

  def handle_call({:delete_listener, id}, _from, state) do
    ensure_listeners(state)
    run(state, "DELETE FROM listeners WHERE id = ?1", [id])
    {:reply, :ok, state}
  end

  def handle_call({:commit_listener, id, expected, upto, drop?, events}, _from, state) do
    ensure_listeners(state)

    case all(state, "SELECT cursor FROM listeners WHERE id = ?1", [id]) do
      [[cur]] when cur == expected ->
        :ok = Sqlite3.execute(state.db, "BEGIN IMMEDIATE")

        try do
          at = System.os_time(:second)
          appended = for {topic, kind, data} <- events, do: {insert_event(state, topic, kind, data, at), topic}

          if drop? do
            run(state, "DELETE FROM listeners WHERE id = ?1", [id])
          else
            run(state, "UPDATE listeners SET cursor = ?1, updated_at = ?2 WHERE id = ?3", [upto, at, id])
          end

          :ok = Sqlite3.execute(state.db, "COMMIT")
          announce(appended)
          {:reply, {:ok, Enum.map(appended, &elem(&1, 0))}, if(appended != [], do: arm(state), else: state)}
        rescue
          e ->
            Sqlite3.execute(state.db, "ROLLBACK")
            {:reply, {:error, Exception.message(e)}, state}
        end

      _ ->
        {:reply, {:error, :moved}, state}
    end
  end

  def handle_call({:import, events, positions}, _from, state) do
    case all(state, "SELECT count(*) FROM events", []) do
      [[0]] ->
        :ok = Sqlite3.execute(state.db, "BEGIN")

        for e <- events do
          run(state, "INSERT INTO events (seq, topic, kind, data, at) VALUES (?1, ?2, ?3, ?4, ?5)", [
            e.seq,
            e.topic,
            {:blob, :erlang.term_to_binary(e.kind)},
            {:blob, :erlang.term_to_binary(e.data)},
            e.at
          ])
        end

        for {name, seq} <- positions do
          run(state, "INSERT OR REPLACE INTO positions (name, seq) VALUES (?1, ?2)", [key(name), seq])
        end

        :ok = Sqlite3.execute(state.db, "COMMIT")
        {:reply, length(events), state}

      _ ->
        {:reply, 0, state}
    end
  end

  @impl true
  def handle_info(:notify, state) do
    if Session.ready?() do
      Task.start(fn ->
        # the log says events arrived; the handlers that read them act for
        # the principal each listener stored
        Compos.Core.Principal.put({:system, :events})

        try do
          Session.call_named(@notify_fn, [], nil, 30_000)
        catch
          # the Session may be gone or busy; the next burst notifies again
          kind, reason ->
            require Logger
            Logger.warning("events: the notify failed: #{kind} #{inspect(reason)}")
        end
      end)
    end

    {:noreply, %{state | notify: nil}}
  end

  def handle_info(:prune, state) do
    prune(state)
    Process.send_after(self(), :prune, @prune_ms)
    {:noreply, state}
  end

  @impl true
  def terminate(_reason, state), do: Sqlite3.close(state.db)

  defp insert_event(state, topic, kind, data, at) do
    run(state, "INSERT INTO events (topic, kind, data, at) VALUES (?1, ?2, ?3, ?4)", [
      topic,
      {:blob, :erlang.term_to_binary(kind)},
      {:blob, :erlang.term_to_binary(data)},
      at
    ])

    {:ok, seq} = Sqlite3.last_insert_rowid(state.db)
    seq
  end

  # The processes that consume the log in Elixir (Compos.Core.Workflow)
  # hear of each event at once, by message: {:event_appended, seq, topic}.
  # Scheme still hears of a burst through events-arrived!.
  defp announce([]), do: :ok

  defp announce(appended) do
    Registry.dispatch(Compos.Core.EventRegistry, :event_log, fn entries ->
      for {pid, _} <- entries, {seq, topic} <- appended, do: send(pid, {:event_appended, seq, topic})
    end)
  end

  defp position_of(state, name) do
    case all(state, "SELECT seq FROM positions WHERE name = ?1", [key(name)]) do
      [[seq]] -> seq
      [] -> nil
    end
  end

  defp put_position(state, name, seq) do
    run(
      state,
      "INSERT INTO positions (name, seq) VALUES (?1, ?2) ON CONFLICT (name) DO UPDATE SET seq = ?2",
      [key(name), seq]
    )
  end

  # a log opened before the once table existed gets it on first use
  defp ensure_once(state) do
    unless Process.get(:events_once_table) do
      :ok =
        Sqlite3.execute(
          state.db,
          "CREATE TABLE IF NOT EXISTS once (key BLOB PRIMARY KEY, value BLOB, at INTEGER NOT NULL)"
        )

      Process.put(:events_once_table, true)
    end
  end

  defp listener_row([id, spec, cursor, created_at, updated_at]) do
    %{
      id: id,
      spec: :erlang.binary_to_term(spec),
      cursor: cursor,
      created_at: created_at,
      updated_at: updated_at
    }
  end

  defp ensure_listeners(state) do
    unless Process.get(:events_listeners_table) do
      :ok =
        Sqlite3.execute(
          state.db,
          """
          CREATE TABLE IF NOT EXISTS listeners (
            id TEXT PRIMARY KEY,
            spec BLOB NOT NULL,
            cursor INTEGER NOT NULL,
            created_at INTEGER NOT NULL,
            updated_at INTEGER NOT NULL);
          """
        )

      Process.put(:events_listeners_table, true)
    end
  end

  # any of PATTERNS: each a prefix ("demo:*") or one topic; the arguments
  # follow ?1 and ?2, which the query keeps for the seq and the limit
  defp topics_where([]), do: {" AND 0", []}

  defp topics_where(patterns) do
    {clauses, args, _} =
      Enum.reduce(patterns, {[], [], 3}, fn pattern, {cs, as, n} ->
        if String.ends_with?(pattern, "*") do
          prefix = String.trim_trailing(pattern, "*")
          c = "substr(topic, 1, ?#{n}) = ?#{n + 1}"
          {[c | cs], as ++ [String.length(prefix), prefix], n + 2}
        else
          {["topic = ?#{n}" | cs], as ++ [pattern], n + 1}
        end
      end)

    {" AND (" <> Enum.join(Enum.reverse(clauses), " OR ") <> ")", args}
  end

  # one notice per burst: Scheme reads everything new when it runs
  defp arm(%{notify: nil} = state),
    do: %{state | notify: Process.send_after(self(), :notify, @notify_ms)}

  defp arm(state), do: state

  # a log opened before the daily table existed gets it on first use
  defp ensure_daily(state) do
    :ok =
      Sqlite3.execute(state.db, """
      CREATE TABLE IF NOT EXISTS daily (
        day TEXT NOT NULL,
        family TEXT NOT NULL,
        kind BLOB,
        n INTEGER NOT NULL,
        PRIMARY KEY (day, family, kind));
      """)
  end

  defp prune(state) do
    days = Application.get_env(:compos_core, :events_retain_days, 7)
    cut = System.os_time(:second) - trunc(days * 86_400)

    # the newest event of each topic stays, so "when did X last happen"
    # (cron-last) outlives the window; what goes is first counted per day
    gone = "at < #{cut} AND seq NOT IN (SELECT max(seq) FROM events GROUP BY topic)"

    ensure_daily(state)

    :ok =
      Sqlite3.execute(state.db, """
      BEGIN IMMEDIATE;
      INSERT INTO daily (day, family, kind, n)
        SELECT date(at, 'unixepoch'), substr(topic, 1, instr(topic || ':', ':') - 1), kind, count(*)
        FROM events WHERE #{gone} GROUP BY 1, 2, 3
        ON CONFLICT (day, family, kind) DO UPDATE SET n = n + excluded.n;
      DELETE FROM events WHERE #{gone};
      COMMIT;
      """)
  end

  # A prefix walks the (topic, seq) index and keeps the newest seqs there;
  # the rowid walk would read every row of the log to find a rare topic.
  defp newest(state, pattern, limit) when is_binary(pattern) do
    if String.ends_with?(pattern, "*") do
      prefix = String.trim_trailing(pattern, "*")

      all(
        state,
        "SELECT seq, topic, kind, data, at FROM events WHERE seq IN " <>
          "(SELECT seq FROM events INDEXED BY events_topic " <>
          "WHERE topic >= ?1 AND topic < ?1 || char(1114111) " <>
          "ORDER BY seq DESC LIMIT ?2) ORDER BY seq DESC",
        [prefix, limit]
      )
    else
      all(
        state,
        "SELECT seq, topic, kind, data, at FROM events WHERE topic = ?1 ORDER BY seq DESC LIMIT ?2",
        [pattern, limit]
      )
    end
  end

  defp newest(state, _every, limit) do
    all(
      state,
      "SELECT seq, topic, kind, data, at FROM events ORDER BY seq DESC LIMIT ?1",
      [limit]
    )
  end

  # "chat:*" is a prefix, anything else one topic, nil every topic
  defp topic_where(nil), do: {"", []}
  defp topic_where(false), do: {"", []}

  defp topic_where(pattern) when is_binary(pattern) do
    if String.ends_with?(pattern, "*") do
      prefix = String.trim_trailing(pattern, "*")
      {" AND substr(topic, 1, ?3) = ?4", [String.length(prefix), prefix]}
    else
      {" AND topic = ?3", [pattern]}
    end
  end

  defp event([seq, topic, kind, data, at]) do
    %{
      seq: seq,
      topic: topic,
      kind: :erlang.binary_to_term(kind),
      data: :erlang.binary_to_term(data),
      at: at
    }
  end

  defp key(name), do: {:blob, :erlang.term_to_binary(name)}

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
