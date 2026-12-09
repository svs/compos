defmodule Compos.Core.ExecPath do
  @moduledoc """
  The PATH this daemon finds programs on. A daemon that a GUI, a LaunchAgent
  or a plain `nohup` starts does not have the PATH of the user's shell, so an
  installed agent is "not found". `refresh/1` asks the shell for its PATH and
  puts it in this VM's environment, where every child process inherits it.

  The shell runs as a login and an interactive shell, because version
  managers set PATH in `.zshrc` and `.bashrc`. It runs in a session of its
  own, without a terminal: an interactive shell in the background of a
  terminal stops itself. A time limit covers a profile that waits.

  One probe runs at a time, and a second caller gets the answer of the first.
  Scheme decides when to call (setup.scm).
  """

  require Logger

  @open "__COMPOS_PATH__"
  @close "__COMPOS_PATH_END__"

  # fork, so that setsid works; the parent holds the time limit and kills the
  # whole session. An interactive shell ignores TERM, so KILL follows.
  @detach ~S"""
  my $t = shift; my $p = fork; exit 126 unless defined $p;
  if (!$p) {
    setsid(); open STDIN, '<', '/dev/null'; open STDERR, '>', '/dev/null';
    exec { $ARGV[0] } @ARGV; exit 127;
  }
  $SIG{ALRM} = sub { kill 'TERM', -$p; sleep 1; kill 'KILL', -$p; exit 124 };
  alarm $t; waitpid $p, 0; exit($? >> 8);
  """

  @doc """
  Read PATH from the user's shell and put it before this VM's own. Answers
  {:ok, added directories} or {:error, reason}. OPTS: `limits:` the seconds of
  each try, `shell:` the shell to ask.
  """
  def refresh(opts \\ []) do
    if opts[:shell] || Application.get_env(:compos_core, :login_shell_path, true),
      do: join_probe(opts),
      else: {:error, :disabled}
  end

  @doc "Wait up to MS for a probe that runs now. Returns at once when none does."
  def await(ms \\ 6_000) do
    with pid when is_pid(pid) <- Process.whereis(__MODULE__) do
      ref = Process.monitor(pid)

      receive do
        {:DOWN, ^ref, _, _, _} -> :ok
      after
        ms -> Process.demonitor(ref, [:flush])
      end
    end

    :ok
  end

  @doc "The full path of PROGRAM, or nil. A miss reads the shell's PATH once more."
  def find(program) do
    System.find_executable(program) ||
      with false <- String.contains?(program, "/"),
           {:ok, _} <- refresh() do
        System.find_executable(program)
      else
        _ -> nil
      end
  end

  @doc "Put each directory of DIRS that exists at the end of PATH. Answers the ones added."
  def add(dirs) do
    dirs = dirs |> Enum.map(&Path.expand/1) |> Enum.filter(&File.dir?/1)
    current = entries(System.get_env("PATH"))
    put(current, current ++ dirs)
  end

  # The name is the lock: the probe that holds it answers everyone through its
  # exit reason. A probe that lost the race for the name says :busy.
  defp join_probe(opts) do
    ref =
      case Process.whereis(__MODULE__) do
        nil -> elem(spawn_monitor(fn -> run_probe(opts) end), 1)
        pid -> Process.monitor(pid)
      end

    receive do
      {:DOWN, ^ref, _, _, {:shutdown, {:answer, answer}}} -> answer
      {:DOWN, ^ref, _, _, reason} when reason in [:busy, :noproc] -> join_probe(opts)
      {:DOWN, ^ref, _, _, reason} -> {:error, reason}
    end
  end

  defp run_probe(opts) do
    try do
      Process.register(self(), __MODULE__)
    rescue
      ArgumentError -> exit(:busy)
    end

    shell = opts[:shell] || login_shell()

    answer =
      Enum.reduce_while(opts[:limits] || [5], {:error, :timeout}, fn seconds, _ ->
        case probe(shell, seconds) do
          {:error, :timeout} = late -> {:cont, late}
          other -> {:halt, other}
        end
      end)

    result =
      case answer do
        {:ok, path} ->
          current = entries(System.get_env("PATH"))
          {:ok, put(current, entries(path) ++ current)}

        {:error, reason} ->
          Logger.warning("PATH not read from #{shell}: #{inspect(reason)}")
          {:error, reason}
      end

    exit({:shutdown, {:answer, result}})
  end

  defp put(current, wanted) do
    wanted = Enum.uniq(wanted)
    if wanted != current, do: System.put_env("PATH", Enum.join(wanted, ":"))
    wanted -- current
  end

  defp entries(path), do: String.split(path || "", ":", trim: true)

  defp login_shell do
    Enum.find([System.get_env("SHELL"), "/bin/zsh", "/bin/bash"], "/bin/sh", fn shell ->
      is_binary(shell) and File.regular?(shell)
    end)
  end

  # sh prints PATH, so that fish, whose $PATH is a list, gives the same text
  defp probe(shell, seconds) do
    print = "/bin/sh -c 'printf \"#{@open}%s#{@close}\" \"$PATH\"'"
    command = [shell, "-ilc", print]

    {exe, args} =
      case System.find_executable("perl") do
        nil -> {"/bin/sh", ["-c", "exec \"$0\" \"$@\" </dev/null 2>/dev/null" | command]}
        perl -> {perl, ["-MPOSIX=setsid", "-e", @detach, to_string(seconds) | command]}
      end

    port =
      Port.open({:spawn_executable, exe}, [
        :binary,
        :exit_status,
        args: args,
        # a project directory can select its own tool versions
        cd: System.user_home() || "/",
        env: [{~c"TERM", ~c"dumb"}, {~c"DISABLE_AUTO_UPDATE", ~c"true"}]
      ])

    collect(port, System.monotonic_time(:millisecond) + seconds * 1000 + 1500, "")
  end

  # the end mark is the answer: a program the profile left in the background
  # can hold the output open
  defp collect(port, deadline, out) do
    case Regex.run(~r/#{@open}(.*)#{@close}/s, out) do
      [_, ""] -> close(port, {:error, :empty})
      [_, path] -> close(port, {:ok, path})
      nil -> collect_more(port, deadline, out)
    end
  end

  defp collect_more(port, deadline, out) do
    receive do
      {^port, {:data, data}} -> collect(port, deadline, out <> data)
      {^port, {:exit_status, 124}} -> {:error, :timeout}
      {^port, {:exit_status, status}} -> {:error, {:exit, status}}
    after
      max(deadline - System.monotonic_time(:millisecond), 0) ->
        with {:os_pid, pid} <- Port.info(port, :os_pid),
             do: System.cmd("/bin/kill", ["-KILL", to_string(pid)], stderr_to_stdout: true)

        close(port, {:error, :timeout})
    end
  end

  defp close(port, answer) do
    if Port.info(port), do: Port.close(port)
    answer
  rescue
    ArgumentError -> answer
  end
end
