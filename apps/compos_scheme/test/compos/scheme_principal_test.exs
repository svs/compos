defmodule Compos.SchemePrincipalTest do
  # protect_names writes a persistent_term that every test reads
  use ExUnit.Case, async: false
  alias Compos.Scheme
  alias Compos.Scheme.{Env, Eval}

  defp evaluate(interp, source) do
    assert {:ok, value, interp} = Scheme.eval_string(interp, source)
    {value, interp}
  end

  setup do
    {_, interp} = evaluate(Scheme.new(), "(define zz-guarded 1) (define zz-free 1)")
    Env.protect_names([{:sym, "zz-guarded"}])
    {:ok, interp: interp}
  end

  test "under an agent's mark, set! and define of a protected global raise", %{interp: interp} do
    Eval.with_principal("agent:zz", fn ->
      assert {:error, msg} = Scheme.eval_string(interp, "(set! zz-guarded 2)")
      assert msg =~ "zz-guarded says what agents may do: agent:zz cannot change it"
      assert {:error, _} = Scheme.eval_string(interp, "(define zz-guarded 2)")
    end)

    assert {1, _} = evaluate(interp, "zz-guarded")
  end

  test "under an agent's mark, a free global, a local of the same name and the same value pass",
       %{interp: interp} do
    Eval.with_principal("agent:zz", fn ->
      assert {2, interp} = evaluate(interp, "(set! zz-free 2) zz-free")
      assert {5, interp} = evaluate(interp, "(let ((zz-guarded 4)) (set! zz-guarded 5) zz-guarded)")
      assert {1, _} = evaluate(interp, "(set! zz-guarded 1) zz-guarded")
    end)
  end

  test "the person changes a protected global", %{interp: interp} do
    assert Eval.principal() == nil
    assert {2, _} = evaluate(interp, "(set! zz-guarded 2) zz-guarded")
  end

  test "a lambda made under an agent's mark runs under it later; the person's lambda does not",
       %{interp: interp} do
    {agent_fn, interp} = Eval.with_principal("agent:zz", fn -> evaluate(interp, "(lambda () (set! zz-guarded 3))") end)
    {person_fn, interp} = evaluate(interp, "(lambda () (set! zz-guarded 4))")

    assert_raise Eval.Error, ~r/agent:zz cannot change it/, fn -> Eval.apply_fn(agent_fn, [], interp.store) end
    assert Eval.principal() == nil
    {_, store} = Eval.apply_fn(person_fn, [], interp.store)
    assert {4, _} = evaluate(%{interp | store: store}, "zz-guarded")
  end

  test "a mark that is set stays: with_principal does not replace it" do
    Eval.with_principal("agent:a", fn ->
      Eval.with_principal("agent:b", fn -> assert Eval.principal() == "agent:a" end)
    end)

    assert Eval.principal() == nil
  end

  test "under an agent's mark, a procedure the agent did not make does not change; its own does",
       %{interp: interp} do
    {_, interp} = evaluate(interp, "(define (zz-proc) 1)")

    Eval.with_principal("agent:zz", fn ->
      assert {:error, msg} = Scheme.eval_string(interp, "(define (zz-proc) 2)")
      assert msg =~ "zz-proc is a procedure of the editor: agent:zz cannot replace it"
      assert {:error, _} = Scheme.eval_string(interp, "(set! zz-proc (lambda () 2))")
      assert {:error, _} = Scheme.eval_string(interp, "(define (car x) x)")
      assert {4, _} = evaluate(interp, "(define (zz-own x) x) (define (zz-own x) (* 2 x)) (zz-own 2)")
    end)

    assert {1, _} = evaluate(interp, "(zz-proc)")
  end

  test "a rule decides what an agent writes over a protected global", %{interp: interp} do
    {rule, interp} = evaluate(interp, "(define zz-ruled 3) (lambda (old new) (> new old))")
    Env.protect_name({:sym, "zz-ruled"}, rule)

    Eval.with_principal("agent:zz", fn ->
      assert {:error, msg} = Scheme.eval_string(interp, "(set! zz-ruled 1)")
      assert msg =~ "zz-ruled says what agents may do"
      assert {5, _} = evaluate(interp, "(set! zz-ruled 5) zz-ruled")
    end)
  end

  test "keep_principal gives a callback the mark of the call that passes it", %{interp: interp} do
    {person_fn, interp} = evaluate(interp, "(lambda () (set! zz-guarded 3))")
    assert Eval.keep_principal(person_fn) == person_fn

    kept = Eval.with_principal("agent:zz", fn -> Eval.keep_principal(person_fn) end)
    assert_raise Eval.Error, ~r/agent:zz cannot change it/, fn -> Eval.apply_fn(kept, [], interp.store) end
    assert Eval.principal() == nil
  end
end
