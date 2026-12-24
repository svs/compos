defmodule Compos.DoorTest do
  @moduledoc """
  Step 3 of docs/PERMISSIONS.md: the primitive doors, the one decision and
  the audit log.

  - Every power-bearing Elixir primitive carries its effect in
    `Compos.Core.Door`, and no primitive hides power behind a plain name.
  - An agent's call of an armed primitive passes the door however it is
    reached (a plain call, apply, map, eval of a built name, a closure) and
    leaves a row in the audit log. The user's calls leave none. Nothing is
    refused yet: the door observes.
  - Every lane (acp, llm, chat, mcp, call) asks `permissions-decide`, and it
    gives today's verdicts: permit--why is its policy.
  - Any recorded verdict explains itself: verdict, reason, source, marks.
  - llm-tool-call works for an agent: the door checks primitives and the
    principal, never a Scheme wrapper's name (the t-261126-074609-584
    lockout).
  - The stamp check: no function stamped pure or read reaches a write, a
    shell, the network, a spend or host code beyond the known list.
  """
  use ExUnit.Case

  alias Compos.Core.{Door, Principal, Session}
  alias Compos.Core.Door.Audit

  @slug "door-test-agent"
  @agent {:agent, @slug}

  defp eval_as(principal, code) do
    {:ok, printed} = Principal.with(principal, fn -> Session.eval(code) end)
    printed
  end

  defp eval!(code), do: eval_as(:user, code)

  defp all_primitives do
    Compos.Scheme.Builtins.docs()
    |> Map.merge(Compos.Core.SchemeAPI.docs())
    |> Map.merge(Session.docs())
    |> Map.merge(Door.docs())
    |> Map.keys()
  end

  defp rows_for(target), do: Audit.recent(nil, Audit.cap()) |> Enum.filter(&(&1.target == target))

  describe "the effect table" do
    test "names real primitives, each once" do
      names = Enum.flat_map(Door.classes(), &elem(&1, 1))
      assert names -- Enum.uniq(names) == [], "listed twice"
      assert names -- all_primitives() == [], "listed but no such primitive"
    end

    test "no primitive hides power behind a plain name" do
      hint = ~r/shell|http|smtp|remote|ssh|^eval|^load$|send|exec|delete|kill|trash|write|secret|password|credential|install|peer|llm$|mcp-tool|browser-call|db-query/

      suspects =
        for n <- all_primitives(),
            not String.ends_with?(n, "!"),
            not String.ends_with?(n, "?"),
            not Door.listed?(n),
            Regex.match?(hint, n),
            do: n

      assert suspects == [], "list these in Compos.Core.Door: " <> Enum.join(suspects, " ")
    end

    test "power is armed, a plain read is not" do
      assert Door.effect("shell-command->string") == {:write, [:execute]}
      assert Door.effect("smtp-send-raw!") == {:write, [:external]}
      assert Door.effect("getenv") == {:read, [:secret]}
      assert Door.effect("buffer-insert!") == {:write, []}
      assert Door.effect("buffer-text") == {:read, []}
      assert Door.armed?("shell-command->string")
      assert Door.armed?("eval")
      assert Door.armed?("getenv")
      refute Door.armed?("buffer-text")
      assert eval!(~s{(primitive-effect "shell-command->string")}) == ~s{("write" "execute")}
    end
  end

  describe "the door" do
    test "an agent's call is recorded however it is reached, and runs" do
      variants = %{
        "plain" => ~s{(getenv "DOOR_TEST_PLAIN")},
        "apply" => ~s{(apply getenv (list "DOOR_TEST_APPLY"))},
        "map" => ~s{(map getenv (list "DOOR_TEST_MAP"))},
        "eval" => ~s{(eval (list (string->symbol (string-append "get" "env")) "DOOR_TEST_EVAL"))},
        "closure" => ~s{(let ((f getenv)) (f (string-append "DOOR_TEST_" "CLOSURE")))}
      }

      missed =
        Enum.reject(variants, fn {what, code} ->
          eval_as(@agent, code)
          target = "DOOR_TEST_" <> String.upcase(what)
          Enum.any?(rows_for(target), &(&1.primitive == "getenv" and &1.principal == @agent))
        end)
        |> Enum.map(&elem(&1, 0))

      assert missed == [], "the door missed: " <> Enum.join(missed, ", ")

      [row | _] = rows_for("DOOR_TEST_APPLY")
      assert row.lane == "door"
      assert row.chat == @slug
      assert row.effect == {:read, [:secret]}
      assert row.source == "door-observe"
      assert row.verdict == :allow
      assert is_binary(row.args_hash)
    end

    test "an MCP eval-scheme and eval-scheme-read name their chat on every row" do
      for tool <- ["eval-scheme", "eval-scheme-read"] do
        mark = "door-mcp-#{tool}-#{System.unique_integer([:positive])}"
        args = Base.encode64(Jason.encode!(%{code: ~s{(string-length "#{mark}")}}))
        eval_as(@agent, ~s{(mcp-proxy-call "#{tool}" "#{args}" "agent:#{@slug}")})

        rows =
          Audit.recent(nil, Audit.cap())
          |> Enum.filter(&(is_binary(&1.target) and &1.target =~ mark))

        assert Enum.any?(rows, &(&1.lane == "mcp" and &1.primitive == tool)), tool
        assert Enum.uniq(Enum.map(rows, &{&1.principal, &1.chat})) == [{@agent, @slug}], tool
      end
    end

    test "the user's calls leave no row" do
      eval!(~s{(getenv "DOOR_TEST_USER")})
      assert rows_for("DOOR_TEST_USER") == []
    end

    test "a plain read leaves no row" do
      eval_as(@agent, ~s{(string-length "DOOR_TEST_READ")})
      assert rows_for("DOOR_TEST_READ") == []
    end
  end

  describe "one decision for every lane" do
    @corpus [
      {"eval-scheme", "tool", "(+ 1 1)"},
      {"eval-scheme", "tool", "(shell-command->string \"sendmail bob\" d)"},
      {"eval-scheme", "tool", "(shell-command->string \"git status\" d)"},
      {"eval-scheme", "tool", "(agent-permission-respond! \"x\" \"allow\")"},
      {"eval-scheme", "tool", "(smtp-send! (list 'to \"a@b.c\") \"hi\")"},
      {"eval-scheme", "tool", "(read-file \"~/.ssh/id_ed25519\")"},
      {"Bash", "execute", "{}"},
      {"Run tests", "execute", "mix test"},
      {"Read apps/x.scm", "read", "{}"},
      {"Write", "edit", "{}"},
      {"restart-daemon", "command", ""},
      {"some tool", "delete", "{}"},
      {"some tool", "fetch", "{}"},
      {"mcp__compos__apropos", "other", "{\"query\":\"whatsapp send message\"}"}
    ]

    test "every lane gives permit--why's verdict" do
      split =
        Enum.flat_map(@corpus, fn {title, kind, raw} ->
          args = Enum.map_join([title, kind, raw], " ", &Jason.encode!/1)

          answer =
            eval!(
              "(let ((why (car (permit--why #f " <> args <> "))))" <>
                " (cons why (cons (permit? #f " <> args <> ")" <>
                " (map (lambda (lane) (car (permissions-decide lane #f " <> args <> "))) '(acp llm chat call)))))"
            )

          [why | rest] = answer |> String.replace(~r/[()]/, "") |> String.split(" ")
          if Enum.uniq(rest) == [why], do: [], else: [{title, answer}]
        end)

      assert split == []
    end

    test "the MCP lane gives the proxy's own verdict" do
      for {_title, _kind, code} <- Enum.filter(@corpus, &(elem(&1, 0) == "eval-scheme")) do
        args = Jason.encode!(%{"code" => code})

        answer =
          eval!(
            "(let* ((a " <> Jason.encode!(args) <> ") (raw (mcp-proxy--call-text \"eval-scheme\" a)))" <>
              " (equal? (car (mcp-proxy--why #f \"eval-scheme\" a raw))" <>
              " (car (permissions-decide 'mcp #f \"eval-scheme\" a raw))))"
          )

        assert answer == "#t", code
      end
    end

    test "a lane decision is recorded with its lane, principal and hash" do
      out = eval_as(@agent, ~s{(cadddr (permissions-decide 'acp #f "Bash" "execute" "DOOR_TEST_LANE"))})
      e = Audit.get(String.to_integer(out))
      assert e.lane == "acp"
      assert e.principal == @agent
      assert e.primitive == "Bash"
      assert e.target == "execute"
      assert e.raw in ["ask", "allow-always", "reject"]
    end
  end

  describe "explain" do
    test "a recorded verdict explains itself, and the trace finds it" do
      out =
        eval!(~s{(let* ((r (permissions-decide 'call #f "eval-scheme" "tool" "(shell-command->string \\"sendmail bob\\" d)"))
                        (e (permissions-explain (cadddr r))))
                   (list (equal? (car r) (car e)) (string? (cadr e)) (> (string-length (cadr e)) 0) (caddr e)
                         (and (member (cadddr r) (map (lambda (p) (plist-get p 'id)) (permissions-trace #f 20))) #t)))})

      assert out == ~s{(#t #t #t "rules" #t)}
    end

    test "an action is explained afresh, and not recorded" do
      before = length(Audit.recent(nil, Audit.cap()))
      out = eval!(~s{(car (permissions-explain '("Bash" "execute" "DOOR_TEST_FRESH") #f))})
      assert out in ["ask", "allow-always", "reject"]
      assert rows_for("DOOR_TEST_FRESH") == []
      assert length(Audit.recent(nil, Audit.cap())) >= before

      assert eval_as(@agent, ~s{(caddr (permissions-explain '(primitive "shell-command->string")))}) ==
               ~s{"door-observe"}

      assert eval!(~s{(caddr (permissions-explain '(primitive "buffer-text")))}) == ~s{"user"}
    end

    test "an unknown id explains nothing" do
      assert eval!("(permissions-explain -1)") == "#f"
    end
  end

  test "llm-tool-call runs for an agent: no lockout" do
    assert eval_as(@agent, ~s{(llm-tool-call "eval-scheme" (list 'code "(+ 40 2)"))}) == ~s{"42"}
  end

  # The functions stamped pure or read that reach more today, one per line
  # in door_stamp_misses.txt. Each is a mis-stamp to fix; the list may only
  # shrink.
  @misses_file Path.join(__DIR__, "door_stamp_misses.txt")
  @external_resource @misses_file
  @known_stamp_misses @misses_file
                      |> File.read!()
                      |> String.split("\n", trim: true)
                      |> Enum.reject(&String.starts_with?(&1, "#"))

  test "no function stamped pure or read reaches more than a read, beyond the known list" do
    rows = eval!("(map car (permissions-stamp-check))") |> Compos.Scheme.Reader.read_all() |> hd()
    new = rows -- @known_stamp_misses
    assert new == [], "stamped read but reaches more: " <> Enum.join(new, " ")
  end
end
