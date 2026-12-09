defmodule Compos.ExecPathTest do
  # PATH belongs to the whole VM
  use ExUnit.Case, async: false

  alias Compos.Core.Agent.Launch
  alias Compos.Core.ExecPath

  @moduletag :tmp_dir

  setup do
    path = System.get_env("PATH")
    shell = System.get_env("SHELL")

    on_exit(fn ->
      System.put_env("PATH", path)
      if shell, do: System.put_env("SHELL", shell), else: System.delete_env("SHELL")
      Application.put_env(:compos_core, :login_shell_path, false)
    end)

    {:ok, path: path}
  end

  # a login shell whose profile runs PROFILE, then the command it was given
  defp shell(dir, profile) do
    file = Path.join(dir, "zz-shell")
    File.write!(file, "#!/bin/sh\n#{profile}\n[ \"$1\" = -ilc ] || exit 9\neval \"$2\"\n")
    File.chmod!(file, 0o755)
    file
  end

  defp program(dir, name) do
    bin = Path.join(dir, "bin")
    File.mkdir_p!(bin)
    file = Path.join(bin, name)
    File.write!(file, "#!/bin/sh\n")
    File.chmod!(file, 0o755)
    file
  end

  test "the shell's directories come first and this VM's own stay", %{tmp_dir: dir, path: path} do
    sh = shell(dir, "echo a greeting; PATH=/zz/first:/usr/bin")
    assert {:ok, ["/zz/first"]} = ExecPath.refresh(shell: sh)

    now = String.split(System.get_env("PATH"), ":")
    assert ["/zz/first", "/usr/bin" | _] = now
    assert Enum.uniq(String.split(path, ":", trim: true)) -- now == []
    assert now == Enum.uniq(now)

    assert {:ok, []} = ExecPath.refresh(shell: sh)
  end

  test "a shell that hangs ends at the limit and changes nothing", %{tmp_dir: dir, path: path} do
    sh = shell(dir, "sleep 30")
    t0 = System.monotonic_time(:millisecond)

    ExUnit.CaptureLog.capture_log(fn ->
      assert {:error, :timeout} = ExecPath.refresh(shell: sh, limits: [1])
    end)

    assert System.monotonic_time(:millisecond) - t0 < 5_000
    assert System.get_env("PATH") == path
  end

  test "a program the profile leaves running does not hold the answer", %{tmp_dir: dir} do
    sh = shell(dir, "sleep 4 &\nPATH=/zz/bg:$PATH")
    t0 = System.monotonic_time(:millisecond)
    assert {:ok, ["/zz/bg"]} = ExecPath.refresh(shell: sh)
    assert System.monotonic_time(:millisecond) - t0 < 3_000
  end

  test "callers at the same time share one probe", %{tmp_dir: dir} do
    count = Path.join(dir, "count")
    sh = shell(dir, "echo x >> '#{count}'; sleep 1; PATH=/zz/shared:$PATH")

    answers =
      1..5
      |> Enum.map(fn _ -> Task.async(fn -> ExecPath.refresh(shell: sh) end) end)
      |> Task.await_many(10_000)

    assert Enum.all?(answers, &(&1 == {:ok, ["/zz/shared"]}))
    assert File.read!(count) == "x\n"
  end

  test "add takes only directories that exist, once, at the end", %{tmp_dir: dir} do
    assert ExecPath.add([dir, "/zz/not-there", dir]) == [dir]
    assert System.get_env("PATH") |> String.split(":") |> List.last() == dir
    assert ExecPath.add([dir]) == []
  end

  test "an adapter only the shell knows starts", %{tmp_dir: dir} do
    file = program(dir, "zz-shell-adapter")
    System.put_env("SHELL", shell(dir, "PATH='#{Path.dirname(file)}':$PATH"))
    Application.put_env(:compos_core, :login_shell_path, true)

    assert {^file, ["--acp"]} = Launch.resolve("zz-shell-adapter --acp", dir)
  end

  test "a command that is a file with a space in its path is one word", %{tmp_dir: dir} do
    file = program(Path.join(dir, "Application Support"), "zz-bridge")
    assert {^file, []} = Launch.resolve(file, dir)
  end

  defmodule EnvTransport do
    def open(cmd, opts, owner) do
      send(owner, {:opened, cmd, opts[:env]})
      {:ok, :fake}
    end
  end

  test "an adapter gets the path of the user's program, unless it is set", %{tmp_dir: dir} do
    file = program(dir, "zz-user-claude")
    ExecPath.add([Path.dirname(file)])
    open = &Compos.Core.Agent.Backend.JsonLines.open(&1, "zz", EnvTransport)
    config = %{"cmd" => "zz", "env" => [["A", "1"]], "env-programs" => [["ZZ_EXE", "zz-user-claude"]]}

    open.(config)
    assert_received {:opened, "zz", [["A", "1"], ["ZZ_EXE", ^file]]}

    open.(%{config | "env" => [["ZZ_EXE", "/mine"]]})
    assert_received {:opened, "zz", [["ZZ_EXE", "/mine"]]}

    assert_raise RuntimeError, ~r/not found: zz-no-claude/, fn ->
      open.(%{config | "env-programs" => [["ZZ_EXE", "zz-no-claude"]]})
    end
  end

  test "a missing adapter says where compos looked and what installs it" do
    error = assert_raise RuntimeError, fn -> Launch.resolve("zz-no-such-adapter") end
    assert error.message =~ "agent program not found: zz-no-such-adapter"
    assert error.message =~ "setup-install-connector"
    assert error.message =~ System.get_env("PATH")
  end
end
