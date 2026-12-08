defmodule Compos.SchemeCryptoTest do
  use ExUnit.Case, async: true

  alias Compos.Scheme

  @key "(define k (string-append \"0123456789abcdef\" \"0123456789abcdef\"))"

  defp run(src) do
    {:ok, value, _} = Scheme.eval_string(Scheme.new(), src)
    value
  end

  test "random-bytes gives N bytes, new ones each time" do
    assert byte_size(run("(random-bytes 32)")) == 32
    refute run("(random-bytes 32)") == run("(random-bytes 32)")
    assert {:error, _} = Scheme.eval_string(Scheme.new(), "(random-bytes 0)")
  end

  test "unseal opens only what the same key and context sealed" do
    assert run(@key <> ~S|(unseal k (seal k "token" "ctx") "ctx")|) == "token"
    assert run(@key <> ~S|(unseal k (seal k "token" "ctx") "other")|) == false
    assert run(@key <> ~S|(unseal k "short" "ctx")|) == false
    assert run(@key <> ~S|(equal? (seal k "token" "ctx") (seal k "token" "ctx"))|) == false
  end

  test "a key of the wrong size is an error that does not show the key" do
    assert {:error, message} = Scheme.eval_string(Scheme.new(), ~S|(seal "hunter2" "t" "c")|)
    refute inspect(message) =~ "hunter2"
  end

  test "the layout is iv, tag, cipher: the token files on disk hold it" do
    key = String.duplicate("0123456789abcdef", 2)
    <<iv::binary-size(12), tag::binary-size(16), cipher::binary>> =
      run(@key <> ~S|(seal k "token" "compos-google-v1")|)

    assert :crypto.crypto_one_time_aead(:aes_256_gcm, key, iv, cipher, "compos-google-v1", tag, false) ==
             "token"
  end
end
