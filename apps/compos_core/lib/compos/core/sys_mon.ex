defmodule Compos.Core.SysMon do
  @moduledoc """
  Samples of the VM and the host for the `*perf*` buffer.

  This module is mechanism. It reads the BEAM counters and os_mon, keeps
  the previous sample so it can report rates, and returns Scheme plists.
  The Scheme package `perf.scm` decides what to show and how.

  Rates need the previous counters. They live in one public ETS table
  that a small holder process owns, so a lane worker that dies does not
  take the table with it. `persistent_term` is the wrong place: every
  update of a persistent term scans every process.
  """

  @table :compos_sysmon
  @holder :compos_sysmon_holder

  # --- the sample --------------------------------------------------------------

  @doc """
  One sample of the VM and the host as a Scheme plist.

  Percentages are integers 0..100. Rates are integers per second. Byte
  counts are integers. The first sample after boot reports zero rates.
  """
  def sample do
    ensure_wall_time()
    now = System.monotonic_time(:millisecond)
    wall = :erlang.statistics(:scheduler_wall_time_all) |> Enum.sort()
    {reds, _} = :erlang.statistics(:reductions)
    {{:input, io_in}, {:output, io_out}} = :erlang.statistics(:io)
    {gcs, gc_words, _} = :erlang.statistics(:garbage_collection)
    {ctx, _} = :erlang.statistics(:context_switches)
    {uptime, _} = :erlang.statistics(:wall_clock)

    raw = %{
      time: now,
      wall: wall,
      reds: reds,
      io_in: io_in,
      io_out: io_out,
      gcs: gcs,
      gc_words: gc_words,
      ctx: ctx
    }

    last = swap(:sample, raw)
    dt = if last, do: max(now - last.time, 1), else: 0
    utils = utilization(wall, last && last.wall)
    normal = :erlang.system_info(:schedulers)
    dirty_cpu = :erlang.system_info(:dirty_cpu_schedulers)
    {sched, rest} = Enum.split(utils, normal)
    {dcpu, dio} = Enum.split(rest, dirty_cpu)
    memory = :erlang.memory()

    to_plist(%{
      uptime_ms: uptime,
      host: hostname(),
      node: to_string(node()),
      otp: to_string(:erlang.system_info(:otp_release)),
      logical_processors: int_or_zero(:erlang.system_info(:logical_processors)),
      schedulers: sched,
      dirty_cpu: dcpu,
      dirty_io: dio,
      sched_util: mean(sched),
      dirty_cpu_util: mean(dcpu),
      dirty_io_util: mean(dio),
      run_queue: :erlang.statistics(:total_run_queue_lengths),
      process_count: :erlang.system_info(:process_count),
      port_count: :erlang.system_info(:port_count),
      fds: fd_count(),
      fd_limit: fd_limit(),
      atom_count: :erlang.system_info(:atom_count),
      ets_count: length(:ets.all()),
      reductions_rate: rate(reds, last && last.reds, dt),
      context_switch_rate: rate(ctx, last && last.ctx, dt),
      gc_rate: rate(gcs, last && last.gcs, dt),
      gc_words_rate: rate(gc_words, last && last.gc_words, dt),
      io_in_rate: rate(io_in, last && last.io_in, dt),
      io_out_rate: rate(io_out, last && last.io_out, dt),
      memory: %{
        total: memory[:total],
        processes: memory[:processes],
        system: memory[:system],
        atom: memory[:atom],
        binary: memory[:binary],
        code: memory[:code],
        ets: memory[:ets]
      },
      os: os_sample()
    })
  end

  # scheduler utilization since the previous sample, one integer percent
  # per scheduler; a first sample reports zeros
  defp utilization(wall, nil), do: Enum.map(wall, fn _ -> 0 end)

  defp utilization(wall, last) do
    previous = Map.new(last, fn {id, active, total} -> {id, {active, total}} end)

    Enum.map(wall, fn {id, active, total} ->
      case previous do
        %{^id => {a0, t0}} when total > t0 -> div((active - a0) * 100, total - t0) |> clamp()
        _ -> 0
      end
    end)
  end

  defp clamp(v), do: v |> max(0) |> min(100)

  defp mean([]), do: 0
  defp mean(xs), do: div(Enum.sum(xs), length(xs))

  defp rate(_now, nil, _dt), do: 0
  defp rate(now, then, dt) when dt > 0, do: div(max(now - then, 0) * 1000, dt)
  defp rate(_now, _then, _dt), do: 0

  defp ensure_wall_time do
    if :erlang.system_flag(:scheduler_wall_time, true) == false do
      # the flag was off: the first sample has no baseline. Nothing to do,
      # the next sample reports real numbers.
      :ok
    end

    :ok
  rescue
    _ -> :ok
  end

  defp hostname do
    case :inet.gethostname() do
      {:ok, name} -> to_string(name)
      _ -> "localhost"
    end
  end

  # os_mon: each reader is guarded, because the application can be down
  # in a test or a release without it. A missing value reads as 0. The
  # calls go through apply: os_mon belongs to compos_ui, so this app
  # cannot name its modules at compile time.
  @doc "The open descriptors and the limit, as `{count, limit}`. Cheap: no rates move."
  def fds, do: {fd_count(), fd_limit()}

  # The descriptors this OS process holds: macOS lists them in /dev/fd,
  # Linux in /proc/self/fd. The listing opens one descriptor of its own.
  defp fd_count do
    dir = if File.dir?("/proc/self/fd"), do: "/proc/self/fd", else: "/dev/fd"

    case File.ls(dir) do
      {:ok, names} -> max(length(names) - 1, 0)
      _ -> 0
    end
  end

  # The most descriptors the VM can hold: the soft limit it started with
  defp fd_limit do
    :erlang.system_info(:check_io)
    |> List.wrap()
    |> Enum.find_value(0, fn info -> is_list(info) && Keyword.get(info, :max_fds) end)
  rescue
    _ -> 0
  end

  @doc """
  The open ports, grouped by name, most first: a list of `{name, count}`.

  A port is an external program, a socket, or a driver. Each one holds
  descriptors, so a group that grows is the one that leaks them. The name
  of an external program is its command line, cut to 120 characters.
  """
  def ports(limit \\ 20) do
    Port.list()
    |> Enum.map(fn port ->
      case Port.info(port, :name) do
        {:name, name} -> name |> to_string() |> String.slice(0, 120)
        _ -> "closed"
      end
    end)
    |> Enum.frequencies()
    |> Enum.sort_by(fn {name, n} -> {-n, name} end)
    |> Enum.take(limit)
  end

  @doc """
  The ETS tables that hold the most memory, largest first: a list of
  `{name, owner, rows, bytes}`. NAME is the table's name, or its id for an
  unnamed table; OWNER is the name of the process that owns it.
  """
  def ets(limit \\ 30) do
    word = :erlang.system_info(:wordsize)

    :ets.all()
    |> Enum.flat_map(fn table ->
      # a table can die between :ets.all and :ets.info
      case :ets.info(table) do
        info when is_list(info) ->
          owner = info[:owner]
          # @info_keys is defined below this function, so name the keys here
          owner_info = Process.info(owner, [:registered_name, :initial_call]) || []
          [{inspect(info[:name]), process_name(owner, owner_info), info[:size], info[:memory] * word}]

        _ ->
          []
      end
    end)
    |> Enum.sort_by(fn {_, _, _, bytes} -> -bytes end)
    |> Enum.take(limit)
  end

  @doc """
  The refc binaries each ETS table points at, which `:ets.info(_, :memory)`
  does not count: {NAME, ROWS, BINARIES, BYTES}, largest first. BYTES is the
  size of each off-heap binary's whole buffer, so binaries that share one
  buffer count it more than once. Walks every row: a diagnostic.
  """
  def ets_binaries(limit \\ 15) do
    :ets.all()
    |> Enum.flat_map(fn table ->
      try do
        {n, bytes} = :ets.foldl(fn row, acc -> bin_walk(row, acc) end, {0, 0}, table)
        [{inspect(:ets.info(table, :name)), :ets.info(table, :size), n, bytes}]
      rescue
        _ -> []
      end
    end)
    |> Enum.sort_by(fn {_, _, _, b} -> -b end)
    |> Enum.take(limit)
  end

  defp bin_walk(b, {n, s}) when is_binary(b) and byte_size(b) > 64,
    do: {n + 1, s + :binary.referenced_byte_size(b)}

  defp bin_walk(t, acc) when is_tuple(t), do: bin_walk(Tuple.to_list(t), acc)
  defp bin_walk([h | t], acc), do: bin_walk(t, bin_walk(h, acc))
  defp bin_walk(m, acc) when is_map(m), do: bin_walk(Map.to_list(m), acc)
  defp bin_walk(_, acc), do: acc

  @doc """
  What the Scheme environment table holds, for a leak hunt: its frames, its
  bindings, the bindings of the global frame, and the binding names that
  hold the most memory summed over every frame that binds them, as
  `{frames, vars, global_vars, rows}` with rows `{name, count, global_count,
  bytes}`. A name bound in thousands of frames is a closure kept alive by
  something that never let it go. It copies every row once, so it is a
  diagnostic, not a sampler.
  """
  def scheme_env(limit \\ 25) do
    %{store: %{tid: tid}, global: global} = Compos.Core.Session.interp()
    word = :erlang.system_info(:wordsize)

    {frames, vars, globals, by_name} =
      :ets.foldl(
        fn
          {{:frame, _ref}, _parent}, {f, v, g, acc} ->
            {f + 1, v, g, acc}

          {{:var, ref, name}, val}, {f, v, g, acc} ->
            bytes = :erts_debug.flat_size(val) * word
            gl = if ref == global, do: 1, else: 0
            acc = Map.update(acc, name, {1, gl, bytes}, fn {n, gn, b} -> {n + 1, gn + gl, b + bytes} end)
            {f, v + 1, g + gl, acc}

          _, acc ->
            acc
        end,
        {0, 0, 0, %{}},
        tid
      )

    rows =
      by_name
      |> Enum.map(fn {name, {n, gn, b}} -> {env_name(name), n, gn, b} end)
      |> Enum.sort_by(fn {_, _, _, b} -> -b end)
      |> Enum.take(limit)

    {frames, vars, globals, rows}
  end

  defp env_name(name) when is_binary(name), do: name
  defp env_name(name), do: inspect(name)

  
  

  defp os_sample do
    %{
      cpu_util: guard(fn -> os(:cpu_sup, :util) |> round() |> clamp() end, 0),
      load1: guard(fn -> load(os(:cpu_sup, :avg1)) end, "0.00"),
      load5: guard(fn -> load(os(:cpu_sup, :avg5)) end, "0.00"),
      load15: guard(fn -> load(os(:cpu_sup, :avg15)) end, "0.00"),
      mem_total: guard(fn -> os_mem(:total) end, 0),
      mem_free: guard(fn -> os_mem(:free) end, 0),
      disks:
        guard(
          fn ->
            for {id, kb, pct} <- os(:disksup, :get_disk_data) do
              %{id: to_string(id), kbytes: kb, pct: clamp(pct)}
            end
          end,
          []
        )
    }
  end

  defp os(module, fun), do: apply(module, fun, [])

  defp load(avg) when is_integer(avg) do
    :erlang.float_to_binary(avg / 256, decimals: 2)
  end

  defp os_mem(which) do
    data = os(:memsup, :get_system_memory_data)

    case which do
      :total -> data[:system_total_memory] || data[:total_memory] || 0
      :free -> data[:available_memory] || data[:free_memory] || 0
    end
  end

  defp guard(fun, default) do
    fun.()
  rescue
    _ -> default
  catch
    _, _ -> default
  end

  defp int_or_zero(v) when is_integer(v), do: v
  defp int_or_zero(_), do: 0

  # --- processes ---------------------------------------------------------------

  @info_keys [
    :registered_name,
    :reductions,
    :memory,
    :message_queue_len,
    :status,
    :current_function,
    :initial_call
  ]

  @sorts %{"reds" => :reds, "memory" => :memory, "queue" => :queue, "name" => :name}

  @doc """
  The processes that match FILTER, sorted by SORT, at most LIMIT rows.

  SORT is one of "reds", "memory", "queue", or "name". FILTER is a
  substring of the name or the pid; "" matches every process. `reds` is
  the reductions per second since the previous call, so the first call
  reports zeros. The result is a plist with `rows`, `count` (every
  process) and `matched` (every process the filter kept).
  """
  def processes(limit, sort, filter) when is_integer(limit) do
    now = System.monotonic_time(:millisecond)
    last_time = get(:processes_time)
    dt = if last_time, do: max(now - last_time, 1), else: 0
    put(:processes_time, now)
    filter = String.downcase(filter || "")
    sort = Map.get(@sorts, sort || "reds", :reds)

    rows =
      for pid <- Process.list(), info = Process.info(pid, @info_keys), info != nil do
        reds = info[:reductions]
        then = get({:reds, pid})
        put({:reds, pid}, reds)
        name = process_name(pid, info)

        %{
          pid: pid_string(pid),
          name: name,
          reds: if(then, do: rate(reds, then, dt), else: 0),
          reds_total: reds,
          memory: info[:memory],
          queue: info[:message_queue_len],
          status: to_string(info[:status]),
          current: mfa(info[:current_function])
        }
      end

    prune(rows)

    matched =
      if filter == "" do
        rows
      else
        Enum.filter(rows, fn r ->
          String.contains?(String.downcase(r.name), filter) or String.contains?(r.pid, filter)
        end)
      end

    shown =
      matched
      |> sort_rows(sort)
      |> Enum.take(max(limit, 0))

    to_plist(%{rows: shown, count: length(rows), matched: length(matched)})
  end

  defp sort_rows(rows, :name), do: Enum.sort_by(rows, &String.downcase(&1.name))
  defp sort_rows(rows, key), do: Enum.sort_by(rows, &{-Map.fetch!(&1, key), &1.pid})

  # forget the reductions of processes that are gone
  defp prune(rows) do
    live = MapSet.new(rows, & &1.pid)

    for {{:reds, pid} = key, _} <- :ets.tab2list(table()),
        not MapSet.member?(live, pid_string(pid)) do
      :ets.delete(table(), key)
    end

    :ok
  end

  defp process_name(pid, info) do
    case info[:registered_name] do
      name when is_atom(name) and name != nil and name != [] ->
        inspect(name)

      _ ->
        # a process that set a label (a Scheme task names its thunk) shows it
        case :proc_lib.get_label(pid) do
          label when is_binary(label) ->
            label

          _ ->
            case initial_call(pid, info[:initial_call]) do
              {m, f, a} -> "#{inspect(m)}.#{f}/#{a}"
              _ -> "?"
            end
        end
    end
  end

  # proc_lib processes (GenServer, Task, Supervisor) hide their real entry
  # point behind proc_lib:init_p; the translation reads the process dictionary
  defp initial_call(pid, {:proc_lib, :init_p, _}) do
    case :proc_lib.translate_initial_call(pid) do
      {_, _, _} = mfa -> mfa
      _ -> nil
    end
  rescue
    _ -> nil
  end

  defp initial_call(_pid, {_, _, _} = mfa), do: mfa
  defp initial_call(_pid, _), do: nil

  defp mfa({m, f, a}), do: "#{inspect(m)}.#{f}/#{a}"
  defp mfa(_), do: ""

  @doc "Everything Process.info tells about PID, as a plist; #f for a dead pid."
  def process_info(pid_text) when is_binary(pid_text) do
    with {:ok, pid} <- parse_pid(pid_text),
         info when is_list(info) <-
           Process.info(pid, [
             :registered_name,
             :initial_call,
             :current_function,
             :status,
             :message_queue_len,
             :messages,
             :links,
             :monitors,
             :monitored_by,
             :trap_exit,
             :priority,
             :reductions,
             :memory,
             :heap_size,
             :total_heap_size,
             :stack_size,
             :garbage_collection,
             :group_leader,
             :dictionary,
             :current_stacktrace
           ]) do
      dict = info[:dictionary] || []

      to_plist(%{
        pid: pid_text,
        name: process_name(pid, info),
        registered: registered(info[:registered_name]),
        initial_call: mfa(initial_call(pid, info[:initial_call])),
        current: mfa(info[:current_function]),
        status: to_string(info[:status]),
        queue: info[:message_queue_len],
        messages: info[:messages] |> Enum.take(5) |> Enum.map(&inspect(&1, limit: 12, printable_limit: 80)),
        links: length(info[:links] || []),
        monitors: length(info[:monitors] || []),
        monitored_by: length(info[:monitored_by] || []),
        trap_exit: info[:trap_exit] == true,
        priority: to_string(info[:priority]),
        reductions: info[:reductions],
        memory: info[:memory],
        heap_words: info[:heap_size],
        total_heap_words: info[:total_heap_size],
        stack_words: info[:stack_size],
        minor_gcs: Keyword.get(info[:garbage_collection] || [], :minor_gcs, 0),
        group_leader: pid_string(info[:group_leader]),
        lane: inspect(Keyword.get(dict, :compos_scheme_lane)),
        lane_job: lane_job(pid),
        stack: Enum.map(info[:current_stacktrace] || [], &Exception.format_stacktrace_entry/1),
        ancestors: dict |> Keyword.get(:"$ancestors", []) |> Enum.map(&ancestor/1)
      })
    else
      _ -> false
    end
  end

  # the label of the lane job PID runs, from the lane's jobs table
  defp lane_job(pid) do
    case :ets.match(Compos.Core.Lane.jobs_table(), {:_, pid, :"$1", :_}) do
      [[label] | _] -> to_string(label)
      _ -> ""
    end
  end

  defp registered(name) when is_atom(name) and name != nil, do: inspect(name)
  defp registered(_), do: ""

  defp ancestor(a) when is_atom(a), do: inspect(a)
  defp ancestor(p) when is_pid(p), do: pid_string(p)
  defp ancestor(other), do: inspect(other)

  @doc """
  What the state of a waiting gen_server holds, for a memory hunt: the
  state term split by map key, struct field and small-tuple slot, to DEPTH
  levels, as `{path, bytes}` rows of at least MIN_BYTES, largest first.
  The first row, path "", is the whole state. Sizes count shared data
  once within a row, but two rows that share data each count it. A
  process that does not answer within 2 s, or a dead pid, gives `[]`.
  """
  def state_sizes(text, depth \\ 3, min_bytes \\ 16_384) do
    word = :erlang.system_info(:wordsize)

    with {:ok, pid} <- parse_pid(text),
         {:ok, state} <- get_state(pid) do
      [{"", :erts_debug.size(state) * word} | split_state("", state, depth, word)]
      |> Enum.filter(fn {path, bytes} -> path == "" or bytes >= min_bytes end)
      |> Enum.sort_by(fn {path, bytes} -> {-bytes, path} end)
    else
      _ -> []
    end
  end

  defp get_state(pid) do
    {:ok, :sys.get_state(pid, 2000)}
  catch
    _, _ -> :error
  end

  defp split_state(_path, _term, 0, _word), do: []

  defp split_state(path, %{__struct__: _} = s, depth, word),
    do: split_state(path, Map.from_struct(s), depth, word)

  defp split_state(path, m, depth, word) when is_map(m),
    do: Enum.flat_map(m, fn {k, v} -> state_row(path, state_key(k), v, depth, word) end)

  defp split_state(path, t, depth, word) when is_tuple(t) and tuple_size(t) <= 8 do
    t
    |> Tuple.to_list()
    |> Enum.with_index()
    |> Enum.flat_map(fn {v, i} -> state_row(path, Integer.to_string(i), v, depth, word) end)
  end

  defp split_state(_path, _term, _depth, _word), do: []

  defp state_row(path, key, value, depth, word) do
    p = path <> "/" <> key
    [{p, :erts_debug.size(value) * word} | split_state(p, value, depth - 1, word)]
  end

  defp state_key(k) when is_atom(k), do: Atom.to_string(k)
  defp state_key(k) when is_binary(k) and byte_size(k) <= 40, do: k
  defp state_key(k), do: inspect(k, limit: 4, printable_limit: 40)

  @doc """
  Collect the heap of each process that waits for a message and holds
  more than MIN_BYTES. An idle process keeps its garbage until its next
  collection, and a process that gets few messages has none for hours.
  Answers `{processes, bytes_freed}`.
  """
  def collect(min_bytes) when is_integer(min_bytes) do
    before = :erlang.memory(:processes)

    count =
      Enum.count(Process.list(), fn pid ->
        with true <- pid != self(),
             [memory: memory, status: :waiting] <- Process.info(pid, [:memory, :status]),
             true <- memory > min_bytes do
          :erlang.garbage_collect(pid)
        else
          _ -> false
        end
      end)

    {count, max(before - :erlang.memory(:processes), 0)}
  end

  @doc "Exit PID with reason kill. Returns true when the pid parsed and was alive."
  def kill(pid_text) when is_binary(pid_text) do
    case parse_pid(pid_text) do
      {:ok, pid} ->
        alive = Process.alive?(pid)
        if alive, do: Process.exit(pid, :kill)
        alive

      _ ->
        false
    end
  end

  defp pid_string(pid) when is_pid(pid), do: pid |> :erlang.pid_to_list() |> to_string()
  defp pid_string(_), do: ""

  defp parse_pid(text) do
    text = String.trim(text)
    text = if String.starts_with?(text, "<"), do: text, else: "<#{text}>"
    {:ok, :erlang.list_to_pid(String.to_charlist(text))}
  rescue
    _ -> :error
  end

  # --- the previous sample -----------------------------------------------------

  defp swap(key, value) do
    old = get(key)
    put(key, value)
    old
  end

  defp get(key) do
    case :ets.lookup(table(), key) do
      [{^key, value}] -> value
      _ -> nil
    end
  end

  defp put(key, value), do: :ets.insert(table(), {key, value})

  # the table lives in a holder process that only waits; a second caller
  # that races the first finds the table on its retry
  defp table do
    case :ets.whereis(@table) do
      :undefined ->
        start_holder()
        table()

      tid ->
        tid
    end
  end

  defp start_holder do
    parent = self()

    pid =
      spawn(fn ->
        try do
          :ets.new(@table, [:named_table, :public, :set])
          Process.register(self(), @holder)
          send(parent, {:sysmon_table, :ok})
          hold()
        rescue
          _ -> send(parent, {:sysmon_table, :exists})
        end
      end)

    receive do
      {:sysmon_table, _} -> :ok
    after
      1_000 -> Process.exit(pid, :kill)
    end
  end

  # the table dies with the holder; the holder only sleeps
  defp hold do
    receive do
      :stop -> :ok
    end
  end

  @doc """
  BEAM `alloc_util` carrier usage and fragmentation, plus `:persistent_term`
  and `mseg_alloc` cached segments, as a Scheme plist.
  """
  def allocators do
    rows =
      :erlang.system_info(:alloc_util_allocators)
      |> Enum.flat_map(&allocator_row/1)
      |> Enum.sort_by(&(-&1.carriers))

    {blocks, carriers, mbcs_blocks, mbcs_carriers, sbcs_carriers, pool_carriers} =
      Enum.reduce(rows, {0, 0, 0, 0, 0, 0}, fn r, {b, c, mb, mc, sc, pc} ->
        {b + r.blocks, c + r.carriers, mb + r.mbcs_blocks, mc + r.mbcs_carriers,
         sc + r.sbcs_carriers, pc + r.pool_carriers}
      end)

    pt = :persistent_term.info()

    to_plist(%{
      total_blocks: blocks,
      total_carriers: carriers,
      utilization: alloc_pct(blocks, carriers),
      mbcs_blocks: mbcs_blocks,
      mbcs_carriers: mbcs_carriers,
      sbcs_carriers: sbcs_carriers,
      pool_carriers: pool_carriers,
      mseg_cached: mseg_cached(),
      persistent_term: %{count: pt.count, bytes: pt.memory},
      allocators:
        Enum.map(rows, fn r ->
          [
            r.name,
            r.instances,
            r.blocks,
            r.carriers,
            r.utilization,
            r.mbcs_blocks,
            r.mbcs_carriers,
            r.sbcs_carriers,
            r.pool_carriers
          ]
        end)
    })
  end

  defp allocator_row(name) do
    case :erlang.system_info({:allocator, name}) do
      instances when is_list(instances) ->
        {count, mb, mc, sb, sc, pb, pc} =
          Enum.reduce(instances, {0, 0, 0, 0, 0, 0, 0}, fn
            {:instance, _n, props}, {cnt, mb, mc, sb, sc, pb, pc} when is_list(props) ->
              {m_b, m_c} = section_usage(Keyword.get(props, :mbcs, []))
              {s_b, s_c} = section_usage(Keyword.get(props, :sbcs, []))
              {p_b, p_c} = section_usage(Keyword.get(props, :mbcs_pool, []))
              {cnt + 1, mb + m_b, mc + m_c, sb + s_b, sc + s_c, pb + p_b, pc + p_c}

            _, acc ->
              acc
          end)

        blocks = mb + sb + pb
        carriers = mc + sc + pc

        [
          %{
            name: Atom.to_string(name),
            instances: count,
            blocks: blocks,
            carriers: carriers,
            utilization: alloc_pct(blocks, carriers),
            mbcs_blocks: mb,
            mbcs_carriers: mc,
            sbcs_carriers: sc,
            pool_carriers: pc
          }
        ]

      _ ->
        []
    end
  end

  defp section_usage(props) when is_list(props) do
    carriers =
      case List.keyfind(props, :carriers_size, 0) do
        {:carriers_size, cur, _, _} -> cur
        {:carriers_size, cur} -> cur
        _ -> 0
      end

    blocks =
      case List.keyfind(props, :blocks, 0) do
        {:blocks, entries} when is_list(entries) ->
          Enum.reduce(entries, 0, fn
            {_type, entry_props}, acc when is_list(entry_props) ->
              case List.keyfind(entry_props, :size, 0) do
                {:size, cur, _, _} -> acc + cur
                {:size, cur} -> acc + cur
                _ -> acc
              end

            {_type, {:size, cur, _, _}, _}, acc ->
              acc + cur

            _, acc ->
              acc
          end)

        _ ->
          case List.keyfind(props, :blocks_size, 0) do
            {:blocks_size, cur, _, _} -> cur
            {:blocks_size, cur} -> cur
            _ -> 0
          end
      end

    {blocks, carriers}
  end

  defp section_usage(_), do: {0, 0}

  defp mseg_cached do
    case :erlang.system_info({:allocator, :mseg_alloc}) do
      instances when is_list(instances) ->
        Enum.reduce(instances, 0, fn
          {:instance, _n, props}, acc when is_list(props) ->
            Enum.reduce(props, acc, fn
              {:memkind, mk}, a when is_list(mk) ->
                status = Keyword.get(mk, :status, [])

                case List.keyfind(status, :cached_segments, 0) do
                  {:cached_segments, n} when is_integer(n) -> a + n
                  _ -> a
                end

              _, a ->
                a
            end)

          _, acc ->
            acc
        end)

      _ ->
        0
    end
  end

  defp alloc_pct(_used, 0), do: 0
  defp alloc_pct(used, total), do: round(used * 100 / total)

  @doc """
  Diagnostic breakdown of `:persistent_term`, process-referenced refc
  binaries, and loaded BEAM code by module prefix.
  """
  def memory_breakdown(limit \\ 20) do
    word = :erlang.system_info(:wordsize)

    pt_rows =
      :persistent_term.get()
      |> Enum.map(fn {k, v} ->
        bytes = :erts_debug.flat_size(v) * word
        {inspect(k, limit: 8, printable_limit: 80), bytes}
      end)
      |> Enum.sort_by(fn {_, b} -> -b end)

    {bin_proc_rows, unique_proc_bins} =
      Process.list()
      |> Enum.reduce({[], %{}}, fn pid, {rows, seen} ->
        case Process.info(pid, [:binary, :registered_name, :initial_call]) do
          [{:binary, bins}, {:registered_name, reg}, {:initial_call, ic}] when bins != [] ->
            {sum, seen} =
              Enum.reduce(bins, {0, seen}, fn {id, size, _refc}, {s, acc} ->
                {s + size, Map.put_new(acc, id, size)}
              end)

            if sum >= 65_536 do
              label =
                case reg do
                  [] -> inspect(ic)
                  name -> inspect(name)
                end

              {[{pid_string(pid), label, length(bins), sum} | rows], seen}
            else
              {rows, seen}
            end

          _ ->
            {rows, seen}
        end
      end)

    bin_proc_rows =
      bin_proc_rows
      |> Enum.sort_by(fn {_, _, _, b} -> -b end)
      |> Enum.take(limit)
      |> Enum.map(&Tuple.to_list/1)

    unique_proc_bin_bytes = unique_proc_bins |> Map.values() |> Enum.sum()

    code_groups =
      :code.all_loaded()
      |> Enum.reduce(%{}, fn {mod, path}, acc ->
        bytes =
          case path do
            p when is_list(p) ->
              case File.stat(p) do
                {:ok, %{size: sz}} -> sz
                _ -> 0
              end

            _ ->
              0
          end

        group = code_group(Atom.to_string(mod))
        Map.update(acc, group, {1, bytes}, fn {c, b} -> {c + 1, b + bytes} end)
      end)
      |> Enum.map(fn {g, {c, b}} -> [g, c, b] end)
      |> Enum.sort_by(fn [_, _, b] -> -b end)
      |> Enum.take(limit)

    to_plist(%{
      persistent_term_count: length(pt_rows),
      persistent_term_top: pt_rows |> Enum.take(limit) |> Enum.map(&Tuple.to_list/1),
      binary_total: :erlang.memory(:binary),
      binary_in_procs_unique: unique_proc_bin_bytes,
      binary_procs_top: bin_proc_rows,
      code_memory: :erlang.memory(:code),
      code_modules_count: length(:code.all_loaded()),
      code_by_prefix_disk: code_groups
    })
  end

  defp code_group("Elixir." <> rest) do
    case String.split(rest, ".") do
      ["Compos", "Scheme", "Native" | _] -> "Compos.Scheme.Native"
      ["Compos", sub | _] -> "Compos." <> sub
      [top | _] -> top
    end
  end

  defp code_group(other), do: ":" <> (other |> String.split("_") |> hd())

  # --- Scheme values -----------------------------------------------------------

  @doc "A map as a Scheme plist: keys become symbols, underscores become dashes."
  def to_plist(map) when is_map(map) do
    Enum.flat_map(map, fn {k, v} -> [{:sym, key(k)}, value(v)] end)
  end

  defp key(k), do: k |> to_string() |> String.replace("_", "-")

  defp value(v) when is_map(v), do: to_plist(v)
  defp value(v) when is_list(v), do: Enum.map(v, &value/1)
  defp value(nil), do: false
  defp value(v) when is_atom(v) and v not in [true, false], do: to_string(v)
  defp value(v), do: v
end
