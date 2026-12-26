defmodule Compos.Core.PairingTest do
  use ExUnit.Case, async: false

  alias Compos.Core.Pairing

  setup do
    Pairing.revoke_all()
    on_exit(fn -> Pairing.revoke_all() end)
    :ok
  end

  test "create_pairing produces valid token, urls, and SVG QR data URI" do
    info = Pairing.create_pairing(4104)
    assert String.starts_with?(info.uri, "compos://pair?")
    assert String.contains?(info.uri, info.token)
    assert is_list(info.urls) and length(info.urls) >= 1
    assert String.starts_with?(info.svg_data_uri, "data:image/svg+xml;base64,")
    assert String.contains?(info.svg, "<svg")
    assert Pairing.valid_token?(info.token)
    refute Pairing.valid_token?("wrong-token-1234567890")

    Pairing.revoke_all()
    refute Pairing.valid_token?(info.token)
  end

  test "qr_matrix generates valid finder and timing modules across versions" do
    for payload <- ["HELLO", String.duplicate("compos://pair?u=http://100.93.101.79:4104&", 3)] do
      {size, grid} = Pairing.qr_matrix(payload)
      assert rem(size - 17, 4) == 0
      # Top-left finder corners are dark
      assert Map.get(grid, {0, 0}) == 1
      assert Map.get(grid, {0, 6}) == 1
      assert Map.get(grid, {6, 0}) == 1
      assert Map.get(grid, {6, 6}) == 1
      assert Map.get(grid, {3, 3}) == 1
      # Dark module is always 1
      assert Map.get(grid, {size - 8, 8}) == 1
    end
  end
end
