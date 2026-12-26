defmodule Compos.Core.Pairing do
  @moduledoc """
  Mobile device pairing: token persistence, reachable daemon URLs, and a
  dependency-free ISO/IEC 18004 QR code SVG encoder (Byte mode, EC level L,
  versions 1-10).

  Scheme (`pair.scm`) owns the `M-x pair` command and UI; this module
  supplies the token gate for `Compos.Ui.ClientSocket` / `Compos.Ui.Reach`
  and the QR SVG primitive.
  """

  import Bitwise

  @table :compos_pairing_tokens

  # {version, size, total_data, blocks: [{count, data_per_block, ec_per_block}], align_coords}
  @versions [
    {1, 21, 19, [{1, 19, 7}], []},
    {2, 25, 34, [{1, 34, 10}], [6, 18]},
    {3, 29, 55, [{1, 55, 15}], [6, 22]},
    {4, 33, 80, [{1, 80, 20}], [6, 26]},
    {5, 37, 108, [{1, 108, 26}], [6, 30]},
    {6, 41, 136, [{2, 68, 18}], [6, 34]},
    {7, 45, 156, [{2, 78, 20}], [6, 22, 38]},
    {8, 49, 194, [{2, 97, 24}], [6, 24, 42]},
    {9, 53, 232, [{2, 116, 30}], [6, 26, 46]},
    {10, 57, 274, [{2, 68, 18}, {2, 69, 18}], [6, 28, 50]}
  ]

  @format_bits_l %{
    0 => 0x77C4,
    1 => 0x72F3,
    2 => 0x7DAA,
    3 => 0x789D,
    4 => 0x662F,
    5 => 0x6318,
    6 => 0x6C41,
    7 => 0x6976
  }

  @version_bits %{
    7 => 0x07C94,
    8 => 0x085BC,
    9 => 0x09A99,
    10 => 0x0A4D3
  }

  # ── Scheme primitives ──────────────────────────────────────────────

  def primitives do
    %{
      {"pair-create", "(pair-create [PORT]) -> plist of (uri urls token svg-data-uri) for QR pairing"} =>
        fn args ->
          port =
            case args do
              [p | _] when is_integer(p) and p > 0 -> p
              _ -> detect_port()
            end

          info = create_pairing(port)

          [
            {:sym, "uri"}, info.uri,
            {:sym, "urls"}, info.urls,
            {:sym, "token"}, info.token,
            {:sym, "svg-data-uri"}, info.svg_data_uri,
            {:sym, "port"}, info.port
          ]
        end,
      {"pair-revoke-all!", "(pair-revoke-all!) -> revoke every paired mobile token"} =>
        fn _args ->
          revoke_all()
          true
        end,
      {"pair-tokens-count", "(pair-tokens-count) -> number of active paired mobile tokens"} =>
        fn _args -> length(list_tokens()) end
    }
  end

  # ── Pairing tokens & URLs ──────────────────────────────────────────

  @doc "Create and persist a new pairing token, discover URLs, and encode a QR SVG."
  def create_pairing(port \\ nil) do
    port = port || detect_port()
    token = create_token()
    urls = reachable_urls(port)
    query = Enum.map_join(urls, "&", &("u=" <> URI.encode_www_form(&1))) <> "&t=" <> token
    uri = "compos://pair?" <> query
    svg = qr_svg(uri)
    svg_data_uri = "data:image/svg+xml;base64," <> Base.encode64(svg)
    %{uri: uri, urls: urls, token: token, port: port, svg: svg, svg_data_uri: svg_data_uri}
  end

  @doc "Generate and persist a new 24-byte URL-safe device token."
  def create_token do
    ensure_table()
    token = :crypto.strong_rand_bytes(24) |> Base.url_encode64(padding: false)
    :ets.insert(@table, {token, System.system_time(:second)})
    persist_tokens()
    token
  end

  @doc "True when TOKEN matches an active paired device token."
  def valid_token?(token) when is_binary(token) and byte_size(token) >= 16 do
    ensure_table()

    list_tokens()
    |> Enum.any?(fn stored ->
      byte_size(stored) == byte_size(token) and :crypto.hash_equals(stored, token)
    end)
  end

  def valid_token?(_), do: false

  @doc "List active tokens."
  def list_tokens do
    ensure_table()
    :ets.tab2list(@table) |> Enum.map(fn {t, _ts} -> t end)
  end

  @doc "Revoke all paired tokens."
  def revoke_all do
    ensure_table()
    :ets.delete_all_objects(@table)
    persist_tokens()
    :ok
  end

  @doc "Reachable URLs for this daemon on port PORT: Tailscale first, then LAN IPv4."
  def reachable_urls(port) when is_integer(port) do
    ips =
      case :inet.getifaddrs() do
        {:ok, ifs} ->
          ifs
          |> Enum.flat_map(fn {_name, opts} ->
            for {:addr, {a, b, c, d}} <- opts, do: {a, b, c, d}
          end)
          |> Enum.uniq()

        _ ->
          []
      end

    tailscale = Enum.filter(ips, fn {a, b, _, _} -> a == 100 and b >= 64 and b <= 127 end)

    lan =
      Enum.filter(ips, fn
        {192, 168, _, _} -> true
        {10, _, _, _} -> true
        {172, b, _, _} when b >= 16 and b <= 31 -> true
        _ -> false
      end)

    chosen =
      case tailscale ++ lan do
        [] -> [{127, 0, 0, 1}]
        list -> list
      end

    Enum.map(chosen, fn {a, b, c, d} -> "http://#{a}.#{b}.#{c}.#{d}:#{port}" end)
  end

  defp detect_port do
    case Application.get_env(:compos_ui, Compos.Ui.Endpoint) do
      cfg when is_list(cfg) ->
        case Keyword.get(cfg, :http) do
          http when is_list(http) -> Keyword.get(http, :port, 4004)
          _ -> 4004
        end

      _ ->
        4004
    end
  end

  defp tokens_path do
    Path.join(Compos.Core.state_dir(), "paired-tokens.json")
  end

  defp ensure_table do
    case :ets.whereis(@table) do
      :undefined ->
        try do
          :ets.new(@table, [:named_table, :public, :set, read_concurrency: true])
          load_tokens()
        rescue
          ArgumentError -> :ok
        end

      _ ->
        :ok
    end
  end

  defp load_tokens do
    path = tokens_path()

    with {:ok, raw} <- File.read(path),
         {:ok, list} when is_list(list) <- Jason.decode(raw) do
      Enum.each(list, fn
        %{"token" => t, "at" => at} when is_binary(t) -> :ets.insert(@table, {t, at})
        t when is_binary(t) -> :ets.insert(@table, {t, 0})
        _ -> :ok
      end)
    else
      _ -> :ok
    end
  end

  defp persist_tokens do
    path = tokens_path()
    File.mkdir_p!(Path.dirname(path))

    data =
      @table
      |> :ets.tab2list()
      |> Enum.map(fn {t, at} -> %{"token" => t, "at" => at} end)
      |> Jason.encode!()

    File.write!(path, data)
    File.chmod(path, 0o600)
    :ok
  rescue
    _ -> :ok
  end

  # ── ISO/IEC 18004 QR Code (Byte mode, EC level L, versions 1-10) ──

  @doc "Encode DATA as a crisp black-on-white SVG QR code."
  def qr_svg(data, module_px \\ 6) when is_binary(data) do
    {size, grid} = qr_matrix(data)
    quiet = 4
    total = (size + quiet * 2) * module_px

    rects =
      for r <- 0..(size - 1),
          c <- 0..(size - 1),
          Map.get(grid, {r, c}) == 1 do
        x = (c + quiet) * module_px
        y = (r + quiet) * module_px
        "M#{x} #{y}h#{module_px}v#{module_px}h-#{module_px}z"
      end

    ~s(<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 #{total} #{total}" width="240" height="240" shape-rendering="crispEdges"><rect width="100%" height="100%" fill="#ffffff"/><path fill="#000000" d="#{Enum.join(rects)}"/></svg>)
  end

  @doc "Encode DATA into `{size, %{{r, c} => 0 | 1}}`."
  def qr_matrix(data) when is_binary(data) do
    bytes = :binary.bin_to_list(data)
    len = length(bytes)

    {version, size, total_data, blocks_spec, align} =
      Enum.find(@versions, fn {v, _s, cap, _bs, _al} ->
        hdr = if v <= 9, do: 2, else: 3
        len + hdr <= cap
      end) || raise ArgumentError, "QR payload too long (#{len} bytes, max 271)"

    codewords = encode_codewords(bytes, version, total_data, blocks_spec)
    bits = Enum.flat_map(codewords, fn b -> for i <- 7..0//-1, do: (b >>> i) &&& 1 end)

    {base, reserved} = place_functions(size, version, align)
    placed = place_data(base, reserved, size, bits)

    {best_mask, best_grid} =
      0..7
      |> Enum.map(fn mask ->
        masked = apply_mask(placed, reserved, size, mask)
        final = write_format(masked, size, mask)
        {mask, final, penalty(final, size)}
      end)
      |> Enum.min_by(fn {_m, _g, p} -> p end)
      |> then(fn {m, g, _p} -> {m, g} end)

    _ = best_mask
    {size, best_grid}
  end

  defp encode_codewords(bytes, version, total_data, blocks_spec) do
    len = length(bytes)
    count_bits = if version <= 9, do: 8, else: 16

    bit_list =
      [0, 1, 0, 0] ++
        for(i <- (count_bits - 1)..0//-1, do: (len >>> i) &&& 1) ++
        Enum.flat_map(bytes, fn b -> for i <- 7..0//-1, do: (b >>> i) &&& 1 end)

    max_bits = total_data * 8
    term_len = min(4, max(0, max_bits - length(bit_list)))
    bit_list = bit_list ++ List.duplicate(0, term_len)
    rem_bits = rem(length(bit_list), 8)
    bit_list = if rem_bits == 0, do: bit_list, else: bit_list ++ List.duplicate(0, 8 - rem_bits)

    data_bytes =
      bit_list
      |> Enum.chunk_every(8)
      |> Enum.map(fn chunk -> Enum.reduce(chunk, 0, fn b, acc -> (acc <<< 1) ||| b end) end)

    pad_count = total_data - length(data_bytes)

    pads =
      if pad_count > 0 do
        for i <- 0..(pad_count - 1), do: if(rem(i, 2) == 0, do: 0xEC, else: 0x11)
      else
        []
      end

    full_data = data_bytes ++ pads

    {blocks, _rest} =
      Enum.flat_map_reduce(blocks_spec, full_data, fn {count, dlen, eclen}, acc ->
        Enum.map_reduce(1..count, acc, fn _, rem_data ->
          {chunk, tail} = Enum.split(rem_data, dlen)
          {{chunk, rs_encode(chunk, eclen)}, tail}
        end)
      end)

    data_blocks = Enum.map(blocks, &elem(&1, 0))
    ec_blocks = Enum.map(blocks, &elem(&1, 1))
    interleave(data_blocks) ++ interleave(ec_blocks)
  end

  defp interleave(lists) do
    max_len = lists |> Enum.map(&length/1) |> Enum.max(fn -> 0 end)

    for i <- 0..(max_len - 1),
        list <- lists,
        val = Enum.at(list, i),
        not is_nil(val) do
      val
    end
  end

  # GF(256) with primitive polynomial 0x11D
  defp gf_tables do
    {exp_map, log_map, _} =
      Enum.reduce(0..254, {%{}, %{}, 1}, fn i, {exps, logs, x} ->
        nx = x <<< 1
        nx = if nx >= 256, do: bxor(nx, 0x11D), else: nx
        {Map.put(exps, i, x), Map.put(logs, x, i), nx}
      end)

    {exp_map, log_map}
  end

  defp gf_mul(0, _b, _t), do: 0
  defp gf_mul(_a, 0, _t), do: 0

  defp gf_mul(a, b, {exp_map, log_map}) do
    Map.fetch!(exp_map, rem(Map.fetch!(log_map, a) + Map.fetch!(log_map, b), 255))
  end

  defp rs_generator(degree, {exp_map, _} = tables) do
    Enum.reduce(0..(degree - 1), [1], fn i, poly ->
      factor = [1, Map.fetch!(exp_map, i)]
      poly_mul(poly, factor, tables)
    end)
  end

  defp poly_mul(p1, p2, tables) do
    len = length(p1) + length(p2) - 1
    zero = List.duplicate(0, len)

    p1
    |> Enum.with_index()
    |> Enum.reduce(zero, fn {a, i}, acc ->
      p2
      |> Enum.with_index()
      |> Enum.reduce(acc, fn {b, j}, acc2 ->
        idx = i + j
        List.update_at(acc2, idx, &bxor(&1, gf_mul(a, b, tables)))
      end)
    end)
  end

  defp rs_encode(data, ec_len) do
    tables = gf_tables()
    gen = rs_generator(ec_len, tables)
    # Leading 1 of generator is implicit during division
    gen_tail = tl(gen)
    init = List.duplicate(0, ec_len)

    Enum.reduce(data, init, fn byte, [head | tail] ->
      factor = bxor(byte, head)
      shifted = tail ++ [0]

      Enum.zip_with(shifted, gen_tail, fn r, g ->
        bxor(r, gf_mul(factor, g, tables))
      end)
    end)
  end

  defp place_functions(size, version, align) do
    grid = %{}
    res = MapSet.new()

    {grid, res} =
      [{0, 0}, {0, size - 7}, {size - 7, 0}]
      |> Enum.reduce({grid, res}, fn {r0, c0}, {g, rs} ->
        place_finder(g, rs, size, r0, c0)
      end)

    # Timing patterns
    {grid, res} =
      Enum.reduce(8..(size - 9), {grid, res}, fn i, {g, rs} ->
        bit = if rem(i, 2) == 0, do: 1, else: 0
        g = g |> Map.put({6, i}, bit) |> Map.put({i, 6}, bit)
        rs = rs |> MapSet.put({6, i}) |> MapSet.put({i, 6})
        {g, rs}
      end)

    # Dark module
    grid = Map.put(grid, {size - 8, 8}, 1)
    res = MapSet.put(res, {size - 8, 8})

    # Alignment patterns
    centers =
      for r <- align,
          c <- align,
          not ((r == 6 and c == 6) or (r == 6 and c == size - 7) or (r == size - 7 and c == 6)),
          do: {r, c}

    {grid, res} =
      Enum.reduce(centers, {grid, res}, fn {cr, cc}, {g, rs} ->
        place_alignment(g, rs, cr, cc)
      end)

    # Reserve format info strips
    res =
      Enum.reduce(0..8, res, fn i, rs ->
        rs
        |> MapSet.put({8, i})
        |> MapSet.put({i, 8})
      end)

    res =
      Enum.reduce(0..7, res, fn i, rs ->
        rs
        |> MapSet.put({8, size - 1 - i})
        |> MapSet.put({size - 1 - i, 8})
      end)

    # Version info for v >= 7
    {grid, res} =
      if version >= 7 do
        vbits = Map.fetch!(@version_bits, version)

        Enum.reduce(0..17, {grid, res}, fn i, {g, rs} ->
          bit = (vbits >>> i) &&& 1
          r = div(i, 3)
          c = size - 11 + rem(i, 3)
          g = g |> Map.put({r, c}, bit) |> Map.put({c, r}, bit)
          rs = rs |> MapSet.put({r, c}) |> MapSet.put({c, r})
          {g, rs}
        end)
      else
        {grid, res}
      end

    {grid, res}
  end

  defp place_finder(grid, res, size, r0, c0) do
    Enum.reduce(-1..7, {grid, res}, fn dr, {g, rs} ->
      Enum.reduce(-1..7, {g, rs}, fn dc, {g2, rs2} ->
        r = r0 + dr
        c = c0 + dc

        if r >= 0 and r < size and c >= 0 and c < size do
          dark =
            cond do
              dr in [-1, 7] or dc in [-1, 7] -> 0
              dr in [0, 6] or dc in [0, 6] -> 1
              dr in 2..4 and dc in 2..4 -> 1
              true -> 0
            end

          {Map.put(g2, {r, c}, dark), MapSet.put(rs2, {r, c})}
        else
          {g2, rs2}
        end
      end)
    end)
  end

  defp place_alignment(grid, res, cr, cc) do
    Enum.reduce(-2..2, {grid, res}, fn dr, {g, rs} ->
      Enum.reduce(-2..2, {g, rs}, fn dc, {g2, rs2} ->
        dark = if max(abs(dr), abs(dc)) in [0, 2], do: 1, else: 0
        {Map.put(g2, {cr + dr, cc + dc}, dark), MapSet.put(rs2, {cr + dr, cc + dc})}
      end)
    end)
  end

  defp place_data(grid, reserved, size, bits) do
    cols = build_col_pairs(size - 1, [])

    coords =
      cols
      |> Enum.with_index()
      |> Enum.flat_map(fn {{c1, c2}, idx} ->
        rows = if rem(idx, 2) == 0, do: (size - 1)..0//-1, else: 0..(size - 1)

        for r <- rows, c <- [c1, c2], not MapSet.member?(reserved, {r, c}) do
          {r, c}
        end
      end)

    {final_grid, _} =
      Enum.reduce(coords, {grid, bits}, fn coord, {g, rem_bits} ->
        case rem_bits do
          [b | rest] -> {Map.put(g, coord, b), rest}
          [] -> {Map.put(g, coord, 0), []}
        end
      end)

    final_grid
  end

  defp build_col_pairs(c, acc) when c < 0, do: Enum.reverse(acc)
  defp build_col_pairs(6, acc), do: build_col_pairs(5, acc)
  defp build_col_pairs(c, acc), do: build_col_pairs(c - 2, [{c, c - 1} | acc])

  defp apply_mask(grid, reserved, size, mask) do
    Enum.reduce(0..(size - 1), grid, fn r, g ->
      Enum.reduce(0..(size - 1), g, fn c, g2 ->
        if MapSet.member?(reserved, {r, c}) do
          g2
        else
          flip = mask_fn(mask, r, c)
          if flip, do: Map.update!(g2, {r, c}, &bxor(&1, 1)), else: g2
        end
      end)
    end)
  end

  defp mask_fn(0, r, c), do: rem(r + c, 2) == 0
  defp mask_fn(1, r, _c), do: rem(r, 2) == 0
  defp mask_fn(2, _r, c), do: rem(c, 3) == 0
  defp mask_fn(3, r, c), do: rem(r + c, 3) == 0
  defp mask_fn(4, r, c), do: rem(div(r, 2) + div(c, 3), 2) == 0
  defp mask_fn(5, r, c), do: rem(r * c, 2) + rem(r * c, 3) == 0
  defp mask_fn(6, r, c), do: rem(rem(r * c, 2) + rem(r * c, 3), 2) == 0
  defp mask_fn(7, r, c), do: rem(rem(r + c, 2) + rem(r * c, 3), 2) == 0

  defp write_format(grid, size, mask) do
    bits = Map.fetch!(@format_bits_l, mask)

    # Top-left format strip (bit 14 at (8,0) .. bit 0 at (0,8))
    tl_coords = [
      {8, 0}, {8, 1}, {8, 2}, {8, 3}, {8, 4}, {8, 5}, {8, 7}, {8, 8},
      {7, 8}, {5, 8}, {4, 8}, {3, 8}, {2, 8}, {1, 8}, {0, 8}
    ]

    # Bottom-left + top-right format strip (bit 14 at (size-1,8) .. bit 0 at (8,size-1))
    br_coords =
      for(r <- (size - 1)..(size - 7)//-1, do: {r, 8}) ++
        for(c <- (size - 8)..(size - 1), do: {8, c})

    grid =
      tl_coords
      |> Enum.with_index()
      |> Enum.reduce(grid, fn {coord, i}, g ->
        Map.put(g, coord, (bits >>> (14 - i)) &&& 1)
      end)

    br_coords
    |> Enum.with_index()
    |> Enum.reduce(grid, fn {coord, i}, g ->
      Map.put(g, coord, (bits >>> (14 - i)) &&& 1)
    end)
  end

  defp penalty(grid, size) do
    # Rule 1: 5+ consecutive same-color modules in rows and columns
    row_pen =
      Enum.reduce(0..(size - 1), 0, fn r, acc ->
        acc + run_penalty(for c <- 0..(size - 1), do: Map.get(grid, {r, c}, 0))
      end)

    col_pen =
      Enum.reduce(0..(size - 1), 0, fn c, acc ->
        acc + run_penalty(for r <- 0..(size - 1), do: Map.get(grid, {r, c}, 0))
      end)

    # Rule 2: 2x2 same-color blocks
    box_pen =
      Enum.reduce(0..(size - 2), 0, fn r, acc ->
        Enum.reduce(0..(size - 2), acc, fn c, acc2 ->
          v = Map.get(grid, {r, c}, 0)

          if v == Map.get(grid, {r, c + 1}, 0) and
               v == Map.get(grid, {r + 1, c}, 0) and
               v == Map.get(grid, {r + 1, c + 1}, 0) do
            acc2 + 3
          else
            acc2
          end
        end)
      end)

    row_pen + col_pen + box_pen
  end

  defp run_penalty(vals) do
    {pen, _, run} =
      Enum.reduce(vals, {0, -1, 0}, fn v, {p, prev, r} ->
        if v == prev do
          {p, v, r + 1}
        else
          p = if r >= 5, do: p + 3 + (r - 5), else: p
          {p, v, 1}
        end
      end)

    if run >= 5, do: pen + 3 + (run - 5), else: pen
  end
end
