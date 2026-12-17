defmodule Compos.Scheme.Reader do
  @moduledoc """
  S-expression reader: text -> Elixir terms.

  Value mapping:
    * symbols  -> `{:sym, "name"}`   (never atoms — user code must not grow the atom table)
    * numbers  -> integer | float
    * strings  -> binary
    * booleans -> `true` | `false`  (#t / #f)
    * lists    -> Elixir lists; a dotted pair (a . b) is the improper list [a | b]

  Four prefixes abbreviate a two-element form, as in R7RS: `'x` is
  `(quote x)`, `` `x `` is `(quasiquote x)`, `,x` is `(unquote x)`, and
  `,@x` is `(unquote-splicing x)`.
  """

  defmodule Error do
    defexception [:message]
  end

  @doc "Read all top-level forms from a string."
  def read_all(src) do
    tokens = tokenize(src)
    read_forms(tokens, [])
  end

  @doc """
  Read all top-level forms with the lines each spans: `[{form, first, last}]`,
  1-based. A native closure keeps these instead of its source, and reads
  the source again on demand. When the line scan disagrees with the reader
  on how many forms there are, FIRST and LAST are nil for every form.
  """
  def read_all_lines(src) do
    forms = read_all(src)
    spans = spans(src, 1, 0, nil, [])

    if length(spans) == length(forms),
      do: Enum.zip_with(forms, spans, fn f, {a, z} -> {f, a, z} end),
      else: Enum.map(forms, &{&1, nil, nil})
  end

  # The lexical rules are tok/2's, so a form starts and ends where the
  # tokenizer's tokens do: LINE is the line at BIN, DEPTH the open parens,
  # START the line the form being read began on.
  defp spans(<<>>, _line, _depth, _start, acc), do: Enum.reverse(acc)
  defp spans(<<"\n", rest::binary>>, line, d, st, acc), do: spans(rest, line + 1, d, st, acc)
  defp spans(<<c, rest::binary>>, line, d, st, acc) when c in ~c[ \t\r], do: spans(rest, line, d, st, acc)

  defp spans(<<";", rest::binary>> = bin, line, d, st, acc) do
    rest = skip_line(rest)
    spans(rest, line + newlines(bin, rest), d, st, acc)
  end

  defp spans(<<"(", rest::binary>>, line, d, st, acc), do: spans(rest, line, d + 1, st || line, acc)
  defp spans(<<")", rest::binary>>, line, 1, st, acc), do: spans(rest, line, 0, nil, [{st, line} | acc])
  defp spans(<<")", rest::binary>>, line, d, st, acc), do: spans(rest, line, max(d - 1, 0), st, acc)
  defp spans(<<c, rest::binary>>, line, d, st, acc) when c in ~c[',`], do: spans(rest, line, d, st || line, acc)

  defp spans(<<"\"", more::binary>> = bin, line, d, st, acc) do
    {_str, rest} = tok_string(more, [])
    span_atom(bin, rest, line, d, st, acc)
  end

  defp spans(<<"#\\", c::utf8, more::binary>> = bin, line, d, st, acc) do
    {_name, rest} = tok_atom(more, [<<c::utf8>>])
    span_atom(bin, rest, line, d, st, acc)
  end

  defp spans(bin, line, d, st, acc) do
    {_atom, rest} = tok_atom(bin, [])
    span_atom(bin, rest, line, d, st, acc)
  end

  # an atom, a string or a character: at depth 0 it is a whole form
  defp span_atom(bin, rest, line, d, st, acc) do
    last = line + newlines(bin, rest)
    if d == 0, do: spans(rest, last, 0, nil, [{st || line, last} | acc]), else: spans(rest, last, d, st, acc)
  end

  defp newlines(bin, rest) do
    consumed = binary_part(bin, 0, byte_size(bin) - byte_size(rest))
    length(:binary.matches(consumed, "\n"))
  end

  @doc "Read a single form; returns {form, remaining_tokens}."
  def read_one(src) do
    src |> tokenize() |> read_expr()
  end

  defp read_forms([], acc), do: Enum.reverse(acc)

  defp read_forms(tokens, acc) do
    {form, rest} = read_expr(tokens)
    read_forms(rest, [form | acc])
  end

  # --- tokenizer -------------------------------------------------------------

  defp tokenize(src), do: tok(src, [])

  defp tok(<<>>, acc), do: Enum.reverse(acc)
  defp tok(<<c, rest::binary>>, acc) when c in ~c[ \t\r\n], do: tok(rest, acc)
  defp tok(<<";", rest::binary>>, acc), do: tok(skip_line(rest), acc)
  defp tok(<<"(", rest::binary>>, acc), do: tok(rest, [:lparen | acc])
  defp tok(<<")", rest::binary>>, acc), do: tok(rest, [:rparen | acc])
  defp tok(<<"'", rest::binary>>, acc), do: tok(rest, [{:prefix, "quote"} | acc])
  defp tok(<<"`", rest::binary>>, acc), do: tok(rest, [{:prefix, "quasiquote"} | acc])
  defp tok(<<",@", rest::binary>>, acc), do: tok(rest, [{:prefix, "unquote-splicing"} | acc])
  defp tok(<<",", rest::binary>>, acc), do: tok(rest, [{:prefix, "unquote"} | acc])

  defp tok(<<"\"", rest::binary>>, acc) do
    {str, rest} = tok_string(rest, [])
    tok(rest, [{:str, str} | acc])
  end

  # #\a, #\space, #\( : a character literal. The first character after #\
  # is taken whatever it is, so #\( and #\; are characters, not syntax.
  defp tok(<<"#\\", c::utf8, rest::binary>>, acc) do
    {name, rest} = tok_atom(rest, [<<c::utf8>>])
    tok(rest, [{:char, name} | acc])
  end

  defp tok(bin, acc) do
    {atom, rest} = tok_atom(bin, [])
    tok(rest, [{:atom, atom} | acc])
  end

  defp skip_line(<<>>), do: <<>>
  defp skip_line(<<"\n", rest::binary>>), do: rest
  defp skip_line(<<_, rest::binary>>), do: skip_line(rest)

  defp tok_string(<<>>, _), do: raise(Error, message: "unterminated string")
  defp tok_string(<<"\"", rest::binary>>, acc), do: {acc |> Enum.reverse() |> IO.iodata_to_binary(), rest}
  defp tok_string(<<"\\\"", rest::binary>>, acc), do: tok_string(rest, ["\"" | acc])
  defp tok_string(<<"\\\\", rest::binary>>, acc), do: tok_string(rest, ["\\" | acc])
  defp tok_string(<<"\\n", rest::binary>>, acc), do: tok_string(rest, ["\n" | acc])
  defp tok_string(<<"\\t", rest::binary>>, acc), do: tok_string(rest, ["\t" | acc])
  defp tok_string(<<"\\r", rest::binary>>, acc), do: tok_string(rest, ["\r" | acc])

  # R7RS hex escape: \xHH; — the only way to write a byte a keyboard has no
  # key for. A line protocol needs CR, and a binary one needs every byte,
  # so the escape yields a raw byte rather than a codepoint.
  defp tok_string(<<"\\x", rest::binary>>, acc) do
    case hex_escape(rest, []) do
      {byte, rest} -> tok_string(rest, [byte | acc])
      :error -> raise(Error, message: "bad \\x escape in string: expected \\xHH;")
    end
  end

  defp tok_string(<<c::utf8, rest::binary>>, acc), do: tok_string(rest, [<<c::utf8>> | acc])

  defp hex_escape(<<";", rest::binary>>, [_ | _] = digits) do
    n = digits |> Enum.reverse() |> IO.iodata_to_binary() |> String.to_integer(16)
    if n <= 0xFF, do: {<<n>>, rest}, else: {<<n::utf8>>, rest}
  end

  defp hex_escape(<<c, rest::binary>>, digits)
       when c in ~c[0123456789abcdefABCDEF] and length(digits) < 6,
       do: hex_escape(rest, [<<c>> | digits])

  defp hex_escape(_, _), do: :error

  defp tok_atom(<<c, _::binary>> = bin, acc) when c in ~c[ \t\r\n()";'`,] or bin == <<>> do
    {acc |> Enum.reverse() |> IO.iodata_to_binary(), bin}
  end

  defp tok_atom(<<c::utf8, rest::binary>>, acc), do: tok_atom(rest, [<<c::utf8>> | acc])
  defp tok_atom(<<>>, acc), do: {acc |> Enum.reverse() |> IO.iodata_to_binary(), <<>>}

  # --- parser ----------------------------------------------------------------

  defp read_expr([]), do: raise(Error, message: "unexpected end of input")
  defp read_expr([:lparen | rest]), do: read_list(rest, [])
  defp read_expr([:rparen | _]), do: raise(Error, message: "unexpected )")

  defp read_expr([{:prefix, name} | rest]) do
    {form, rest} = read_expr(rest)
    {[{:sym, name}, form], rest}
  end

  defp read_expr([{:str, s} | rest]), do: {s, rest}
  defp read_expr([{:atom, a} | rest]), do: {parse_atom(a), rest}
  defp read_expr([{:char, name} | rest]), do: {char_value(name), rest}

  defp read_list([:rparen | rest], acc), do: {Enum.reverse(acc), rest}
  defp read_list([], _), do: raise(Error, message: "unterminated list")

  # (a b . c) is the improper list [a, b | c]; (a . (b)) is (a b)
  defp read_list([{:atom, "."} | _], []), do: raise(Error, message: "a dot needs an element before it")

  defp read_list([{:atom, "."} | tokens], acc) do
    {tail, rest} = read_expr(tokens)

    case rest do
      [:rparen | rest] -> {:lists.reverse(acc, tail), rest}
      _ -> raise(Error, message: "a dot takes exactly one element after it")
    end
  end

  defp read_list(tokens, acc) do
    {form, rest} = read_expr(tokens)
    read_list(rest, [form | acc])
  end

  # A character is a one-character string: there is no separate char type,
  # so (string #\a) and (string-append "x" #\a) just work.
  @char_names %{
    "space" => " ",
    "newline" => "\n",
    "linefeed" => "\n",
    "tab" => "\t",
    "return" => "\r",
    "null" => <<0>>,
    "nul" => <<0>>,
    "alarm" => <<7>>,
    "backspace" => <<8>>,
    "escape" => <<27>>,
    "altmode" => <<27>>,
    "delete" => <<127>>,
    "rubout" => <<127>>
  }

  defp char_value(name) do
    cond do
      String.length(name) == 1 ->
        name

      Map.has_key?(@char_names, name) ->
        @char_names[name]

      match?("x" <> _, name) and hex_char(name) != :error ->
        hex_char(name)

      true ->
        raise(Error, message: "unknown character #\\" <> name)
    end
  end

  defp hex_char("x" <> hex) do
    case Integer.parse(hex, 16) do
      {n, ""} when n >= 0 and n <= 0x10FFFF and n not in 0xD800..0xDFFF -> <<n::utf8>>
      _ -> :error
    end
  end

  defp parse_atom("#t"), do: true
  defp parse_atom("#f"), do: false

  defp parse_atom(a) do
    case Integer.parse(a) do
      {i, ""} ->
        i

      _ ->
        case Float.parse(a) do
          {f, ""} -> f
          _ -> {:sym, a}
        end
    end
  end
end
