defmodule Compos.GroupSwitchCommandTest do
  @moduledoc """
  Groups at the Elixir boundary: what the render state draws for a group,
  and the desktop event a new record raises.

  The group commands are Scheme and their tests are Scheme:
  scheme/packages/group-switch-test.scm.
  """

  use ExUnit.Case

  alias Compos.Core.{Editor, KeyDispatch, Session}
  alias Compos.Core.Events

  defp eval!(code) do
    case Session.eval(code) do
      {:ok, result} -> result
      other -> flunk("Scheme evaluation failed: #{inspect(other)}")
    end
  end

  defp group_id(name) do
    name
    |> then(&eval!(~s{(group-record-create! "#{&1}")}))
    |> Jason.decode!()
  end

  # What the client draws for the window that shows BUFFER.
  defp rendered(buffer) do
    Compos.TestHelpers.rendered_window(Compos.TestHelpers.window_showing(buffer))
  end

  setup do
    # the reset every editor test starts from: no prompt, no completion
    # popup, no pending keys, one window. A popup another test left open
    # takes the C-x ? below.
    Compos.TestHelpers.reset_editor!()

    n = System.unique_integer([:positive])
    first = "groups-first-#{n}"
    second = "groups-second-#{n}"
    third = "groups-third-#{n}"

    for buffer <- [first, second, third], do: Compos.Core.create_buffer(buffer)

    eval!("""
    (begin
      (set! *group-records* '())
      (set! *group-next-id* 0)
      (set-frame-local! 'current-group #f)
      (set-frame-local! 'previous-group #f)
      (set-frame-local! 'pinned-group #f)
      (frame-group-label-refresh!)
      (delete-other-windows!)
      (switch-to-buffer! "#{first}"))
    """)

    on_exit(fn ->
      for buffer <- [first, second, third], do: Compos.Core.kill_buffer(buffer)

      Session.eval("""
      (begin
        (set! *group-records* '())
        (set! *group-next-id* 0)
        (set-frame-local! 'current-group #f)
        (set-frame-local! 'previous-group #f)
        (set-frame-local! 'pinned-group #f)
        (frame-group-label-refresh!)
        (delete-other-windows!))
      """)
    end)

    %{first: first, second: second, third: third}
  end

  test "a new group record schedules desktop persistence" do
    :ok = Events.subscribe_editor()
    name = "persisted-group-#{System.unique_integer([:positive])}"

    group_id(name)

    assert_receive {:editor_change, :scheme_state}
  end

  test "a homogeneous buffer supplies both its buffer and frame color", %{
    first: first,
    second: second
  } do
    mail = group_id("color-mail")
    docs = group_id("color-docs")

    eval!("""
    (begin
      (buffer-add-group! "#{first}" "#{mail}")
      (buffer-add-group! "#{second}" "#{docs}")
      (set-frame-local! 'current-group "#{mail}")
      (frame-group-label-refresh!)
      ;; the pane takes the other group's buffer as a layout would: a
      ;; switch would float it in the popup (sealed groups)
      (switch-to-buffer-here! "#{second}"))
    """)

    rendered = Editor.render_state()
    leaf = rendered(second)

    docs_color =
      eval!(~s[(group-color-hex (group-record-color (group-record-by-id "#{docs}")))])
      |> Jason.decode!()

    mail_color =
      eval!(~s[(group-color-hex (group-record-color (group-record-by-id "#{mail}")))])
      |> Jason.decode!()

    docs_face = eval!(~s[(group-color-face "#{docs}")]) |> Jason.decode!()

    assert rendered.frame_group == "color-docs"
    assert leaf.group_color == docs_color
    refute leaf.group_color == mail_color
    assert eval!(~s[(buffer-filename-face "#{second}")]) == Jason.encode!(docs_face)
  end

  test "modelines pin this buffer's group when it is not the frame's", %{
    first: first,
    second: second,
    third: third
  } do
    here = group_id("modeline-here")
    other = group_id("modeline-other")

    eval!("""
    (begin
      (buffer-add-group! "#{first}" "#{other}")
      (buffer-add-group! "#{second}" "#{other}")
      (buffer-add-group! "#{third}" "#{here}")
      (delete-other-windows!)
      ;; the panes take buffers of other groups as a layout would
      (switch-to-buffer-here! "#{first}")
      (split-window! 'h)
      (other-window!)
      (switch-to-buffer-here! "#{second}")
      (split-window! 'v)
      (other-window!)
      (switch-to-buffer-here! "#{third}")
      (set-frame-local! 'current-group "#{here}")
      (frame-group-label-refresh!))
    """)

    rendered = Editor.render_state()

    # a pane in another group wears that group's color; one in the frame's wears none
    other_color =
      eval!(~s[(group-color-hex (group-record-color (group-record-by-id "#{other}")))])
      |> Jason.decode!()

    assert rendered(first).group_color == other_color
    assert rendered(second).group_color == other_color
    assert rendered.frame_group == "modeline-here"
    assert rendered.frame_group_color =~ ~r/^#[0-9a-f]{6}$/i

    # C-x ? is the expanded view: it names the buffer's one group.
    eval!(~s{(select-window! (window-showing "#{first}"))})
    KeyDispatch.handle_key("C-x")
    KeyDispatch.handle_key("?")

    blocks = eval!(~s{(modeline-cache-get "#{first}" 'dash-blocks)})

    assert blocks =~ "modeline-other"
    refute blocks =~ "modeline-here"

    # No group is genuinely ungrouped even while the frame stays here.
    eval!(~s{(buffer-move-to-group! "#{third}" #f)})
    refute rendered(third).group_color
  end
end
