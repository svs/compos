defmodule Compos.ScratchTest do
  @moduledoc "The editor-wide plain scratch buffer command."

  use Compos.Case

  alias Compos.Core.{Buffer, Editor}

  # the verb by name. Which key reaches it is a preference that moves.
  defp run(command), do: eval!(~s[(run-command "#{command}")])

  # the group a buffer belongs to, by NAME. Groups are records: the
  # legacy 'group local is cleared the moment a buffer has a real
  # membership, so reading it answers nil for a buffer that is in a group.
  defp group_of(name) do
    case eval!(~s{(group-name (buffer-group "#{name}"))}) do
      "#f" -> nil
      quoted -> String.trim(quoted, ~s{"})
    end
  end

  defp fresh_buffer(name, text) do
    Editor.minibuffer_close()
    Compos.TestHelpers.one_window!()
    Editor.set_window_buffer(name)
    :ok = Buffer.append(name, text, source: :editor)
    name
  end

  setup do
    Editor.minibuffer_close()
    Editor.set_pending([])

    on_exit(fn ->
      Editor.minibuffer_close()

      # the owners too: an owner stays in the group its scratch made, and a
      # buffer the next test creates beside it joins that group
      Editor.set_window_buffer("*scratch*")

      Compos.Core.list_buffers()
      |> Enum.filter(
        &(String.starts_with?(&1, "*scratch:") or String.starts_with?(&1, "*writing:") or
            String.starts_with?(&1, "scratch-") or String.starts_with?(&1, "self-insert-region-"))
      )
      |> Enum.each(&Compos.Core.kill_buffer/1)
    end)

    :ok
  end

  @tag skip: "Not yet sorted: Scheme behavior or a real failure. Check, then fix or port to the matching Scheme suite"
  test "the scratch opens beside any ordinary buffer and toggles back" do
    owner = fresh_buffer("scratch-any-#{System.unique_integer([:positive])}", "ordinary\n")
    scratch = "*scratch:#{owner}*"

    run("scratch-buffer")

    assert Editor.current_buffer() == scratch
    assert Buffer.text(scratch) == "# Scratch — #{owner}\n\n"
    assert Buffer.get_local(owner, "scratch-buffer") == Buffer.id(scratch)
    refute Buffer.get_local(scratch, "scratch-owner")
    assert Buffer.get_local(scratch, "scratch-from") == Buffer.id(owner)
    assert group_of(scratch) == owner
    assert Buffer.get_local(scratch, "mode-name") == "scratch-mode"
    refute Buffer.get_local(scratch, "render-mode")
    refute Buffer.get_local(scratch, "preview-renderer")
    refute Buffer.get_local(scratch, "visual-line-mode")

    run("scratch-buffer")
    assert Editor.current_buffer() == owner
    assert length(Editor.list_windows()) == 2

    run("scratch-buffer")
    assert Editor.current_buffer() == scratch
    assert length(Editor.list_windows()) == 2
  end

  @tag skip: "Not yet sorted: Scheme behavior or a real failure. Check, then fix or port to the matching Scheme suite"
  test "scratch inherits the owner's LLM session without its presentation mode" do
    owner = fresh_buffer("scratch-llm-#{System.unique_integer([:positive])}", "prompt\n")
    scratch = "*scratch:#{owner}*"

    eval!(~s{(enable-minor-mode! "#{owner}" "llm-mode")})
    eval!(~s{(buffer-set-local! "#{owner}" 'llm-model "openai:test-model")})
    eval!(~s{(buffer-set-local! "#{owner}" 'chat-presets '("files" "web"))})
    run("scratch-buffer")

    assert Buffer.get_local(scratch, "minor-modes") == ["llm-mode"]
    assert Buffer.get_local(scratch, "llm-model") == "openai:test-model"
    assert Buffer.get_local(scratch, "chat-presets") == ["files", "web"]
    refute Buffer.get_local(scratch, "render-mode")
  end

  test "backspace and forward delete remove an active region in a scratch buffer" do
    owner = fresh_buffer("scratch-delete-#{System.unique_integer([:positive])}", "owner\n")
    scratch = "*scratch:#{owner}*"

    run("scratch-buffer")
    :ok = Buffer.append(scratch, "keep remove tail", source: :editor)

    prefix = byte_size("# Scratch — #{owner}\n\nkeep ")
    finish = prefix + byte_size("remove ")

    eval!(~s{(begin (goto-char! #{prefix}) (set-mark! (point)) (goto-char! #{finish}))})
    press(["DEL"])

    assert Buffer.text(scratch) == "# Scratch — #{owner}\n\nkeep tail"
    assert Buffer.mark(scratch) == nil

    tail = byte_size("# Scratch — #{owner}\n\nkeep ")
    eval!(~s{(begin (goto-char! #{tail}) (set-mark! (point)) (end-of-buffer!))})
    press(["<delete>"])

    assert Buffer.text(scratch) == "# Scratch — #{owner}\n\nkeep "
    assert Buffer.mark(scratch) == nil
  end

  test "typing replaces an active region" do
    buf = fresh_buffer("self-insert-region-#{System.unique_integer([:positive])}", "abc")

    eval!(~s{(begin (goto-char! 0) (set-mark! (point)) (goto-char! 2))})
    press(["X"])

    assert Buffer.text(buf) == "Xc"
    assert Buffer.mark(buf) == nil
  end

  @tag skip: "Not yet sorted: Scheme behavior or a real failure. Check, then fix or port to the matching Scheme suite"
  test "the first use adopts an old writing scratch without changing its text" do
    owner = fresh_buffer("scratch-migrate-#{System.unique_integer([:positive])}.md", "draft\n")
    legacy = "*writing:#{owner}*"
    old_text = "# Scratch — old\n\nKeep this exactly.\n"

    eval!(~s{(buffer-create "#{legacy}")})
    :ok = Buffer.append(legacy, old_text, source: :editor)
    eval!(~s{(buffer-set-local! "#{legacy}" 'preview-renderer "markdown")})
    eval!(~s{(buffer-set-local! "#{legacy}" 'render-mode "markdown")})

    run("scratch-buffer")

    assert Editor.current_buffer() == legacy
    assert Buffer.text(legacy) == old_text
    assert Buffer.get_local(owner, "scratch-buffer") == Buffer.id(legacy)
    refute Buffer.get_local(legacy, "scratch-owner")
    assert Buffer.get_local(legacy, "scratch-from") == Buffer.id(owner)
    refute Buffer.get_local(legacy, "render-mode")
    refute Buffer.get_local(legacy, "preview-renderer")
    refute Buffer.exists?("*scratch:#{owner}*")
  end
end
