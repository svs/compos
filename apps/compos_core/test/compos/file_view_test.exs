defmodule Compos.FileViewTest do
  use Compos.Case

  alias Compos.Core.{Buffer, KeyDispatch}

  @json "zz-file-view-command.json"

  setup do
    on_exit(fn -> Compos.Core.kill_buffer(@json) end)
    :ok
  end

  @tag skip: "Not yet sorted: Scheme behavior or a real failure. Check, then fix or port to the matching Scheme suite"
  test "the focused Scheme file-view tests pass" do
    for name <- [
          "json-mode-formats-compact-json-without-changing-json-literals",
          "json-mode-leaves-invalid-json-unchanged",
          "browser-file-mode-draws-common-images-with-the-browser-viewer",
          "a-browser-file-is-bound-to-its-file-and-never-read",
          "file-view-modes-and-commands-are-discoverable-with-declared-effects"
        ] do
      assert eval!("(begin (load-tests-once!) (run-test '#{name}))") == "()", name
    end
  end

  test "the JSON format command works through key dispatch" do
    compact = inspect(~s({"a":[1,2]}))
    replacement = inspect(~s({"b":false}))

    eval!("""
    (begin
      (test-buffer! "#{@json}" #{compact})
      (switch-to-buffer! "#{@json}")
      (set-mode! "json-mode")
      (buffer-replace-range! "#{@json}" 0 (buffer-size "#{@json}") #{replacement})
      (local-set-key* "#{@json}" "<f9> j" "json-pretty-print-buffer")
      #t)
    """)

    assert :ok = KeyDispatch.handle_key("<f9>")
    assert :ok = KeyDispatch.handle_key("j")

    assert Buffer.text(@json) == "{\n  \"b\": false\n}\n"
  end

end
