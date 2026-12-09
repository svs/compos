defmodule Compos.BufferModulesTest do
  use ExUnit.Case, async: true

  alias Compos.Core.Buffer.{Authorship, Checkpoint, Document, Geometry, Markers}
  alias Compos.Core.Itree

  describe "Geometry" do
    test "text_delta is the one replacement between two texts" do
      assert Geometry.text_delta("same", "same") == nil
      assert Geometry.text_delta("abc", "aXc") == {1, 1, "X"}
      assert Geometry.text_delta("abc", "abcd") == {3, 0, "d"}
      assert Geometry.text_delta("abc", "") == {0, 3, ""}
    end

    test "text_delta never cuts a character" do
      # é and è share their first byte, é and © their last
      for {old, new} <- [{"aéb", "aèb"}, {"x😀y", "x😁y"}, {"é", "©"}, {"aaa", "aa"}] do
        {pos, removed, inserted} = Geometry.text_delta(old, new)
        assert String.valid?(inserted)
        assert String.valid?(binary_part(old, pos, removed))
        rest = binary_part(old, pos + removed, byte_size(old) - pos - removed)
        assert binary_part(old, 0, pos) <> inserted <> rest == new
      end
    end

    test "a motion steps over whole graphemes" do
      text = "a👨‍👩‍👧b"
      family = byte_size("👨‍👩‍👧")
      assert Geometry.apply_motion(:forward, text, 1, nil) == 1 + family
      assert Geometry.apply_motion(:backward, text, 1 + family, nil) == 1
      assert Geometry.chars_len(text, 0, 99) == byte_size(text)
    end

    test "a line motion counts its column in graphemes, and stops at a short line" do
      text = "ééé\nx\nabc"
      assert Geometry.apply_motion(:next_line, text, 4, nil) == 8
      assert Geometry.apply_motion(:next_line, text, 8, 2) == 11
      assert Geometry.apply_motion(:prev_line, text, 4, nil) == 4
    end

    test "a word motion skips the separators first" do
      assert Geometry.apply_motion(:forward_word, "  foo_1 bar", 0, nil) == 7
      assert Geometry.apply_motion(:backward_word, "foo  bar  ", 10, nil) == 5
    end

    test "a motion does not stop inside an image" do
      state = %{overlays: %{"img" => Itree.from_list([{2, 8, "img-embed"}])}}
      assert Geometry.snap_atomic_overlay(5, :forward, state) == 8
      assert Geometry.snap_atomic_overlay(5, :backward, state) == 2
      assert Geometry.snap_atomic_overlay(9, :forward, state) == 9
    end
  end

  describe "Markers" do
    test "an advance marker moves with text inserted at it, and a stay marker does not" do
      state = %{
        locals: %{
          "marker-locals" => [{:sym, "a"}, {:sym, "advance"}, {:sym, "s"}, {:sym, "stay"}],
          "a" => 5,
          "s" => 5,
          "other" => 5
        }
      }

      assert Markers.marker_type(state, "s") == :stay
      assert Markers.marker_type(state, "other") == nil

      moved = Markers.adjust_marker_locals(state, Markers.marker_insert(5, 3)).locals
      assert {moved["a"], moved["s"], moved["other"]} == {8, 5, 5}

      cut = Markers.adjust_marker_locals(state, Markers.marker_delete(2, 10)).locals
      assert {cut["a"], cut["s"], cut["other"]} == {2, 2, 5}
    end

    test "a position inside deleted text goes to its start" do
      assert Enum.map([1, 4, 9], &Markers.adjust_delete(&1, 2, 5)) == [1, 2, 4]
    end
  end

  describe "Authorship" do
    test "an insert splits the span around it, and a delete joins it again" do
      spans = Authorship.stamp_insert([{0, 10, "a"}], 4, 2, "b")
      assert spans == [{0, 4, "a"}, {4, 6, "b"}, {6, 12, "a"}]
      assert Authorship.stamp_delete(spans, 4, 2) == [{0, 10, "a"}]
    end

    test "an insert with no author leaves its bytes without one" do
      assert Authorship.stamp_insert([{0, 4, "a"}], 2, 1, nil) == [{0, 2, "a"}, {3, 5, "a"}]
    end

    test "an actor comes from the source of the edit" do
      assert %{id: "user:local", kind: "user"} = Authorship.resolve_actor(nil, :user)
      assert %{id: "agent:x", run_id: "x"} = Authorship.resolve_actor(nil, {:agent, "x"})
      assert %{id: "legacy:bob", kind: "legacy"} = Authorship.resolve_actor("bob", :editor)
      assert Authorship.actor_label(Authorship.resolve_actor(:none, :editor)) == nil
    end

    test "line_rows gives the bytes of each author on each line" do
      origins = for id <- ["a", "b"], into: %{}, do: {id, %{actor: %{display_name: id}}}

      assert Authorship.line_rows("abcd\nef", [{0, 1, "a"}, {1, 7, "b"}], origins) ==
               [{1, "b", 3}, {1, "a", 1}, {2, "b", 2}]
    end

    test "map_through needs every edit since the version" do
      log = [{3, "u", 0, 0, 2}, {2, "u", 0, 5, 0}]
      assert Authorship.map_through(log, 3, 1, 4) == {:ok, 7}
      assert Authorship.map_through(log, 3, 0, 4) == :error
      assert Authorship.map_through(log, 3, 4, 4) == :error
      assert Compos.Core.Buffer.map_through(log, 3, 1, 4) == {:ok, 7}
    end
  end

  describe "Document" do
    test "process output has its own undo scope" do
      assert Document.undo_scope(%{kind: "process"}) == "process"
      assert Document.undo_scope(%{kind: "agent"}) == "user"
    end

    test "a buffer with no document mirrors nothing and has no anchor" do
      state = %{history: nil, provenance: %{enabled: true}}
      refute Document.mirroring?(state)
      assert Document.take_anchor(state, 0) == nil
      assert Document.mirror_insert(state, 0, "x", %{id: "user:local"}) == state
    end
  end

  describe "Checkpoint" do
    test "bytes that are not UTF-8 come back unchanged" do
      bytes = <<0, 255, 128, 65>>
      assert {text, :latin1} = Checkpoint.decode_file_bytes(bytes)
      assert String.valid?(text)
      assert Checkpoint.encode_file_text(text, :latin1) == bytes
      assert Checkpoint.decode_file_bytes("é") == {"é", :utf8}
    end

    test "a restored span ends where the text ends" do
      cp = %{authors: [{0, 5, "a"}, {5, 20, "b"}, {20, 30, "c"}]}
      assert Checkpoint.restored_authors(cp, 10) == [{0, 5, "a"}, {5, 10, "b"}]
    end

    test "a missing or damaged file is no checkpoint" do
      assert Checkpoint.read_checkpoint(nil) == nil
      assert Checkpoint.read_checkpoint("/no/such/checkpoint") == nil
    end

    test "folds go to pairs and back" do
      %{"t" => tree} = Checkpoint.hidden_trees(%{"t" => [{1, 4}, {6, 9}]})
      assert Checkpoint.hidden_pairs(tree) == [{1, 4}, {6, 9}]
    end
  end
end
