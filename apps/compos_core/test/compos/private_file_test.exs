defmodule Compos.PrivateFileTest do
  use ExUnit.Case, async: true

  setup do
    dir = Path.join(System.tmp_dir!(), "compos-private-" <> Integer.to_string(System.unique_integer([:positive])))
    on_exit(fn -> File.rm_rf!(dir) end)
    %{dir: dir, path: Path.join(dir, "secret")}
  end

  defp write(path, bytes),
    do: Compos.Core.SchemeAPI.primitives()["raw-write-private-file!"].([path, bytes])

  test "it writes raw bytes that only the owner can read", %{path: path} do
    bytes = <<1, 255, 0, 200>> <> :crypto.strong_rand_bytes(64)
    assert write(path, bytes)
    assert File.read!(path) == bytes
    assert Bitwise.band(File.stat!(path).mode, 0o777) == 0o600
  end

  test "it replaces an open file with a private one and leaves nothing beside it", %{dir: dir, path: path} do
    File.mkdir_p!(dir)
    File.write!(path, "old")
    File.chmod!(path, 0o644)
    assert write(path, "new")
    assert File.read!(path) == "new"
    assert Bitwise.band(File.stat!(path).mode, 0o777) == 0o600
    assert File.ls!(dir) == ["secret"]
  end
end
