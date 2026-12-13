defmodule Compos.SmtpServerTest do
  use ExUnit.Case, async: false

  alias Compos.Core.{Session, SmtpServer}

  defp eval!(source) do
    case Session.eval(source) do
      {:ok, value} -> value
      {:error, message} -> flunk(message)
    end
  end

  defp start_server(name, handler, spec \\ "'(port 0)") do
    eval!("(smtp-server-start! \"#{name}\" #{spec} #{handler})")
    detail = SmtpServer.detail(name)
    on_exit(fn -> SmtpServer.stop(name) end)
    detail
  end

  test "a Scheme handler receives mail sent with smtp-send-raw!" do
    eval!("(define *test-smtp-got* #f)")

    detail =
      start_server(
        "mail-rx",
        """
        (lambda (msg)
          (set! *test-smtp-got* msg)
          "queued-123")
        """,
        "'(port 0 domain \"ludwig.local\")"
      )

    raw = "From: vidura@vidura.local\r\nTo: bugs@ludwig.local\r\nSubject: Crash on split\r\n\r\nSteps to reproduce.\r\n"

    result =
      eval!("""
      (smtp-send-raw!
        (list 'relay "127.0.0.1" 'port #{detail.port} 'tls "never" 'auth "never")
        "vidura@vidura.local"
        '("bugs@ludwig.local")
        #{inspect(raw)})
      """)

    assert result =~ "(ok "
    assert result =~ "queued-123"

    assert eval!("(plist-get *test-smtp-got* 'from)") == "\"vidura@vidura.local\""
    assert eval!("(plist-get *test-smtp-got* 'to)") == "(\"bugs@ludwig.local\")"
    assert eval!("(plist-get *test-smtp-got* 'peer)") == "\"127.0.0.1\""
    assert eval!("(plist-get *test-smtp-got* 'server)") == "\"mail-rx\""
    assert eval!("(plist-get *test-smtp-got* 'raw)") =~ "Subject: Crash on split"
  end

  test "a Scheme handler can reject mail with an SMTP error code" do
    detail =
      start_server(
        "mail-reject",
        ~s{(lambda (msg) (list 'status 550 'body "no such mailbox"))}
      )

    result =
      eval!("""
      (smtp-send-raw!
        (list 'relay "127.0.0.1" 'port #{detail.port} 'tls "never" 'auth "never")
        "a@local"
        "nobody@local"
        "Subject: test\r\n\r\nhi\r\n")
      """)

    assert result =~ "(error "
    assert result =~ "550"
    assert result =~ "no such mailbox"
  end

  test "servers use distinct ephemeral ports, appear in conn-list, and stop independently" do
    first = start_server("smtp-first", ~s{(lambda (m) "first")})
    second = start_server("smtp-second", ~s{(lambda (m) "second")})

    assert first.port != second.port

    names = eval!("(map (lambda (c) (plist-get c 'name)) (conn-list \"smtp-server\"))")
    assert names =~ "smtp-first"
    assert names =~ "smtp-second"

    assert :ok = SmtpServer.stop("smtp-first")
    assert SmtpServer.detail("smtp-first") == nil
    assert SmtpServer.detail("smtp-second").port == second.port
  end

  test "duplicate names fail without replacing the running handler" do
    detail = start_server("smtp-dup", ~s{(lambda (m) "original")})

    assert {:error, message} =
             Session.eval(
               ~s{(smtp-server-start! "smtp-dup" '(port 0) (lambda (m) "new"))}
             )

    assert message =~ "already exists"

    result =
      eval!("""
      (smtp-send-raw!
        (list 'relay "127.0.0.1" 'port #{detail.port} 'tls "never" 'auth "never")
        "a@local"
        "b@local"
        "Subject: dup\r\n\r\nbody\r\n")
      """)

    assert result =~ "(ok "
    assert result =~ "original"
  end

  test "a server enforces max-body before invoking the Scheme handler" do
    eval!("(define *test-smtp-ran* #f)")

    detail =
      start_server(
        "smtp-limit",
        ~s{(lambda (m) (set! *test-smtp-ran* #t) "ok")},
        "'(port 0 max-body 32)"
      )

    big = String.duplicate("x", 200)

    result =
      eval!("""
      (smtp-send-raw!
        (list 'relay "127.0.0.1" 'port #{detail.port} 'tls "never" 'auth "never")
        "a@local"
        "b@local"
        "Subject: big\r\n\r\n#{big}\r\n")
      """)

    assert result =~ "(error "
    assert result =~ "552"
    assert eval!("*test-smtp-ran*") == "#f"
  end
end
