defmodule Compos.Core.Decide do
  @moduledoc """
  Level 1's one decision (docs/PERMISSIONS.md §2, Level 1):

      decide(principal, action, taint) -> %{verdict, raw, reason, source}

  VERDICT is `:allow`, `:ask` or `:deny`. RAW is the word the lane speaks
  (`allow-always`, `reject`, ...), so a lane keeps its exact answer. REASON
  says why in a sentence; SOURCE names the check that decided.

  Two kinds of action reach it:

  - a lane call (`kind: :lane`), before it runs: an eval-scheme, ACP,
    direct-LLM or MCP call. Its policy is today's Scheme gate, put in the
    action as `policy` (`permit--why`, or `mcp-proxy--why` for MCP), and
    this step keeps its verdicts exactly: parity first, with the reason,
    the source and the record added.
  - a primitive call (`kind: :primitive`) at a door (`Compos.Core.Door`).
    The user, pure calls and plain reads take the fast path. Anything else
    is observed: allowed, because the lane verdict that let the call run
    stands, until grants (step 5) give a rule to refuse by.

  TAINT is the chat's marks, carried into the record so an explain shows
  them. Nothing here reads them yet (step 8).
  """

  @type verdict :: :allow | :ask | :deny
  @type decision :: %{verdict: verdict, raw: String.t(), reason: String.t(), source: String.t()}

  @doc "The verdict, its reason and its source for ACTION by PRINCIPAL under TAINT."
  @spec decide(Compos.Core.Principal.t(), map(), list()) :: decision
  def decide(principal, action, taint)

  def decide(_principal, %{kind: :lane, policy: policy}, _taint) when is_function(policy, 0) do
    case policy.() do
      [{:sym, v}, reason, source | _] -> make(v, text(reason), text(source))
      {:sym, v} -> make(v, "the lane's policy answered " <> v, "policy")
      other -> raise ArgumentError, "the permission policy gave no verdict: " <> inspect(other)
    end
  end

  def decide(:user, %{kind: :primitive}, _taint),
    do: %{verdict: :allow, raw: "allow", reason: "the user acts", source: "user"}

  def decide(_principal, %{kind: :primitive, effect: {level, mods}}, _taint)
      when level in [:pure, :read] and mods in [[], [:display]],
      do: %{verdict: :allow, raw: "allow", reason: "a pure call or a plain read", source: "fast-path"}

  def decide(principal, %{kind: :primitive, primitive: name, effect: effect}, _taint) do
    words = effect |> Compos.Core.Door.effect_text() |> Enum.join(" ")

    %{
      verdict: :allow,
      raw: "allow",
      reason:
        "observed: " <> name <> " (" <> words <> ") by " <> Compos.Core.Principal.to_text(principal) <>
          "; the lane verdict that let this call run stands until grants (step 5)",
      source: "door-observe"
    }
  end

  @doc "The verdict a lane's word means."
  def verdict_of(v) when v in ["allow", "allow-always"], do: :allow
  def verdict_of("ask"), do: :ask
  def verdict_of(_), do: :deny

  defp make(v, reason, source), do: %{verdict: verdict_of(v), raw: v, reason: reason, source: source}

  defp text(s) when is_binary(s), do: s
  defp text({:sym, s}), do: s
  defp text(false), do: ""
  defp text(nil), do: ""
  defp text(other), do: inspect(other)
end
