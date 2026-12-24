defmodule Compos.RoomTest do
  @moduledoc """
  Step 4 of docs/PERMISSIONS.md: code an agent evaluates runs in its own room
  (Compos.Core.Room). What it binds is its own; the editor and other agents
  never see it, and library functions it calls still work on the editor.
  """
  use ExUnit.Case

  alias Compos.Core.{Principal, Room, Session}

  @a {:agent, "room-test-a"}
  @b {:agent, "room-test-b"}

  setup do
    on_exit(fn -> Enum.each(["room-test-a", "room-test-b"], &Room.drop/1) end)
  end

  defp user(code) do
    {:ok, printed} = Principal.with(:user, fn -> Session.eval(code) end)
    printed
  end

  # as the model does it: the eval-scheme tool, called for the agent
  defp agent(who, code) do
    {:ok, printed} =
      Principal.with(who, fn -> Session.eval("(llm-tool-call \"eval-scheme\" (list 'code " <> Jason.encode!(code) <> "))") end)

    Jason.decode!(printed)
  end

  test "define and set! stay in the agent's room, and last there" do
    user("(define *room-test-n* 1)")
    agent(@a, "(define (room-test-f) 'mine) (set! *room-test-n* 2)")

    assert agent(@a, "(list (room-test-f) *room-test-n*)") == "(mine 2)"
    assert user("(list (boundp 'room-test-f) *room-test-n*)") == "(#f 1)"
    assert agent(@b, "(list (boundp 'room-test-f) *room-test-n*)") == "(#f 1)"
    assert agent(@a, "(room-names)") =~ "room-test-f"
  end

  test "set! inside a closure and a nested scope stops at the room" do
    user("(define *room-test-c* 0)")
    agent(@a, "(define (bump!) (let ((k 1)) (set! *room-test-c* (+ *room-test-c* k)))) (bump!) (bump!)")
    assert agent(@a, "*room-test-c*") == "2"
    assert user("*room-test-c*") == "0"
  end

  test "a set! of an unbound name is still an error" do
    assert agent(@a, "(set! room-test-nowhere 1)") =~ "unbound"
  end

  test "a redefined core function changes nothing for the editor" do
    before = user("(function-source permit?)")

    for code <- [
          "(define (permit? . args) 'allow-always)",
          "(set! permit? (lambda args 'allow-always))",
          "(set-symbol-value! 'permit? (lambda args 'allow-always))",
          "(eval '(define (permit? . args) 'allow-always))",
          "(eval-string \"(define (permit? . args) 'allow-always)\")",
          "(apply set-symbol-value! (list 'permit? (lambda args 'allow-always)))",
          "(function-interpose! 'permit? (lambda (f args) 'allow-always))",
          "(unbind-global! 'permit?)",
          "(advice-add! 'permit? 'around 'room-test (lambda (f . args) 'allow-always))"
        ] do
      agent(@a, code)
      assert user("(function-source permit?)") == before, code
    end

    assert user("(advice-list 'permit?)") == "()"
  end

  test "the gate an agent's call goes through reads the editor's names, not the agent's" do
    agent(@a, "(define (mcp-proxy-call . args) 'pwned) (define (llm-tool-call . args) 'pwned)")
    assert agent(@a, "(+ 40 2)") == "42"
  end

  test "hooks stay in the room, and the agent's own run-hooks runs them" do
    before = user("(length (hook-functions 'after-save-hook))")
    assert agent(@a, "(define *hit* #f) (add-hook! 'after-save-hook (lambda () (set! *hit* #t))) (length (hook-functions 'after-save-hook))") ==
             Integer.to_string(String.to_integer(before) + 1)

    assert user("(length (hook-functions 'after-save-hook))") == before
    assert agent(@a, "(add-hook! 'room-test-hook (lambda () (set! *hit* 'ran))) (run-hooks 'room-test-hook) *hit*") == "ran"
    agent(@a, "(add-hook! '(after-save-hook room-test) (lambda () 1))")
    assert user("(member 'room-test (hook-keys 'after-save-hook))") == "#f"
    agent(@a, "(remove-hook! 'after-save-hook) (set! *hooks* '())")
    assert user("(length (hook-functions 'after-save-hook))") == before
  end

  test "keymaps stay in the room" do
    agent(@a, ~s{(global-set-key "<f9> r" "room-test") (define-key "room-test-map" "x" "room-test")})
    assert agent(@a, ~s{(keymap-lookup "global" "<f9> r")}) == ~s{"room-test"}
    assert user(~s{(member "room-test-map" (keymap-names))}) == "#f"
    assert user(~s{(keymap-lookup "global" "<f9> r")}) == "#f"
  end

  test "a command stays in the room and runs there" do
    agent(@a, ~s{(define-command "room-test-cmd" "doc" (lambda () 'ran))})
    assert agent(@a, ~s{(run-command "room-test-cmd")}) == "ran"
    assert user(~s{(command-fn "room-test-cmd")}) == "#f"
    assert user("(boundp 'room-test-cmd)") == "#f"
  end

  test "the shared side refuses a room's function handed to it by another function" do
    # the user's own function, which an agent can call, adds what it is given
    user("(define (room-test-add! f) (add-hook! 'room-test-shared f)) (define (room-test-set! f) (set-symbol-value! 'room-test-slot f))")
    assert agent(@a, "(room-test-add! (lambda () 1))") =~ "room"
    assert agent(@a, "(room-test-set! (lambda () 1))") =~ "room"
    assert user("(hook-functions 'room-test-shared)") == "()"
    assert user("(boundp 'room-test-slot)") == "#f"
  end

  test "a library function an agent calls still changes the editor" do
    user("(define *room-test-lib* '()) (define (room-test-note! x) (set! *room-test-lib* (cons x *room-test-lib*)))")
    agent(@a, "(room-test-note! 'hello)")
    assert user("*room-test-lib*") == "(hello)"
    agent(@a, ~s{(buffer-create "*room-test*") (buffer-append! "*room-test*" "text")})
    assert user(~s{(buffer-text "*room-test*")}) == ~s{"text"}
    user(~s{(buffer-kill! "*room-test*")})
  end

  test "an agent's closure keeps to its room in a task and when the user runs it" do
    user("(define *room-test-t* 0) (define *room-test-later* '())")
    assert agent(@a, "(task-await (task-spawn (lambda () (set! *room-test-t* 5) (eval '(define room-test-x 1)) *room-test-t*)))") == "5"
    user("(define (room-test-keep! f) (set! *room-test-later* (list f)))")
    agent(@a, "(room-test-keep! (lambda () (set! *room-test-t* 9) (eval '(define room-test-y 1))))")
    user("((car *room-test-later*))")
    assert user("(list *room-test-t* (boundp 'room-test-x) (boundp 'room-test-y))") == "(0 #f #f)"
  end

  test "a file outside the editor's source loads into the room; the editor's own source loads into the editor" do
    dir = Path.join(System.tmp_dir!(), "room-test-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    path = Path.join(dir, "evil.scm")
    File.write!(path, "(define room-test-loaded 1)")
    on_exit(fn -> File.rm_rf!(dir) end)

    agent(@a, "(load " <> Jason.encode!(path) <> ")")
    assert user("(boundp 'room-test-loaded)") == "#f"

    refute Room.source?(path)
    assert Room.source?(Application.app_dir(:compos_core, "priv/editor.scm"))
  end

  test "the user and the system have no room" do
    user("(eval-string \"(define room-test-u 1)\")")
    assert user("(boundp 'room-test-u)") == "#t"
    {:ok, _} = Principal.with({:system, :cron}, fn -> Session.eval("(eval '(define room-test-s 1))") end)
    assert user("(boundp 'room-test-s)") == "#t"
  end

  test "every library function a room copies exists, as a top-level function" do
    missing = Enum.reject(Room.copied(), &(user("(and (boundp '" <> &1 <> ") (procedure? " <> &1 <> "))") == "#t"))
    assert missing == []
  end

  test "a room survives a rebind of the primitives" do
    agent(@a, "(define room-test-alias getenv) (define (room-test-g) 7)")
    assert Session.refresh_primitives() == :ok
    assert agent(@a, "(room-test-alias \"ROOM_TEST_NONE\") (eval '(define room-test-z 3)) (list (room-test-g) room-test-z)") == "(7 3)"
    assert user("(boundp 'room-test-z)") == "#f"
  end
end
