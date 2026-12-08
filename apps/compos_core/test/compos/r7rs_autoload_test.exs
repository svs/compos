defmodule Compos.R7rsAutoloadTest do
  use ExUnit.Case

  alias Compos.Core.Session

  test "an R7RS name works with no require, and a read-only eval takes it" do
    assert Session.eval(~s|(char-upcase "a")|) == {:ok, ~s|"A"|}
    assert Session.eval(~s|(vector-append '(1) '(2))|) == {:ok, "(1 2)"}
    assert Session.eval(~s|(eval-read-refusal "(string-copy \\"ab\\" 1)")|) == {:ok, "#f"}
  end
end
