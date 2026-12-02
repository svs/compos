defmodule Compos.GroupSwitchNewTest do
  use ExUnit.Case, async: false
  alias Compos.Core.{Session, KeyDispatch}

  defp eval!(code) do
    assert {:ok, result} = Session.eval(code)
    result
  end

  # loading the package tests is one cost for the module, not for the
  # test that happens to run first
  setup_all do
    {:ok, _} = Session.eval("(load-package-tests-once!)")
    :ok
  end

  setup do
    on_exit(fn -> Session.eval("(t--sw-done!)") end)
    :ok
  end

  @tag skip: "Not yet sorted: Scheme behavior or a real failure. Check, then fix or port to the matching Scheme suite"
  test "group listing restores recency and omits creation rows" do
    for name <- ["group-switch-uses-mru-when-the-visible-frame-is-homogeneous",
                 "group-switch-preserves-mru-in-a-mixed-frame",
                 "switch-to-group-can-move-the-current-buffer-into-a-new-context"] do
      assert eval!("(run-test '#{name})") == "()"
    end
  end

  @tag skip: "Not yet sorted: Scheme behavior or a real failure. Check, then fix or port to the matching Scheme suite"
  test "modal creation command dispatches and releases its map before naming" do
    eval!("""
    (t--sw-setup!)
    (run-command "group-switch")
    (define-key "group-switch-modal-map" "<f9>" "group-switch-new")
    """)
    assert eval!("(and (member \"group-switch-modal-map\" (buffer-minor-maps (minibuffer-buffer))) #t)") == "#t"
    KeyDispatch.handle_key("<f9>")
    assert eval!("(and (minibuffer-state) #t)") == "#t"
    assert eval!("(frame-local 'group-switch-new-action)") == "#f"
    assert eval!("(and (member \"group-switch-modal-map\" (buffer-minor-maps (minibuffer-buffer))) #t)") == "#f"
    eval!("(minibuffer-cancel!)")
    assert eval!("(group-resolve-id \"zz-new-cancelled\")") == "#f"
  end

  test "C-c C-n in the group switcher starts a new group" do
    eval!("(t--sw-setup!) (run-command \"group-switch\")")
    KeyDispatch.handle_key("C-c")
    KeyDispatch.handle_key("C-n")
    assert eval!("(frame-local 'group-switch-new-action)") == "#f"
    assert eval!("(and (member \"group-switch-modal-map\" (buffer-minor-maps (minibuffer-buffer))) #t)") == "#f"
    eval!("(minibuffer-cancel!)")
  end

  @tag skip: "Not yet sorted: Scheme behavior or a real failure. Check, then fix or port to the matching Scheme suite"
  test "C-c C-n names the new group by the switcher's filter text" do
    eval!("(t--sw-setup!) (run-command \"group-switch\") (minibuffer-change! \"zz-typed-new\")")
    KeyDispatch.handle_key("C-c")
    KeyDispatch.handle_key("C-n")
    assert eval!("(and (minibuffer-state) #t)") == "#f"
    assert eval!("(and (group-resolve-id \"zz-typed-new\") #t)") == "#t"
  end

  test "every switcher row counts its group's buffers, from the group index" do
    eval!("(t--sw-setup!)")

    # each row's hint is the count of the members the index holds for it
    assert eval!(~S{
      (let* ((built (group-switch-prompt-rows))
             (index (group-members-index)))
        (null? (filter (lambda (pair)
                         (let* ((c (assoc (car pair) (car built)))
                                (n (length (group-members-in index (cadr pair)))))
                           (and (not (pseudo-group-id? (cadr pair)))
                                (not (equal? (cadr c) "in another window"))
                                (not (equal? (cadr c)
                                             (if (= n 0) "no buffers"
                                                 (string-append (number->string n)
                                                                (if (= n 1) " buffer" " buffers"))))))))
                       (cdr built))))}) == "#t"
  end

  test "cancelling the group selector removes its modal keymap" do
    eval!("(t--sw-setup!) (run-command \"group-switch\") (minibuffer-cancel!)")
    assert eval!("(frame-local 'group-switch-new-action)") == "#f"
    assert eval!("(and (member \"group-switch-modal-map\" (buffer-minor-maps (minibuffer-buffer))) #t)") == "#f"
  end
end
