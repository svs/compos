defmodule Compos.Core.HumanHand do
  @moduledoc """
  The host-only human hand (docs/PERMISSIONS.md, Level 0 item 4).

  A permission card and a branching question are answered by the human,
  or by the editor's own policy for the chat that asked, never by an
  agent. The door is here, in Elixir, and it reads the caller's principal
  (`Compos.Core.Principal`), which no Scheme code can set:

  - `:user` (a keystroke, a click, a phone tap) answers any card.
  - `{:system, {:policy, slug}}`, the event handler that renders the chat
    SLUG's backend events, answers that chat's cards by its policy, and
    no other chat's.
  - an agent, and every task, timer, listener and callback it starts, a
    child or a sibling chat, any other system source and `:nobody` are
    refused, on their own cards and on another chat's.

  A card is locked to the exact act it shows: `card_hash/1` hashes the
  request as the backend sent it (rpc id, title, kind, raw arguments,
  options). The hash rides on the card's event; an answer that names a
  hash answers only the card that still holds that hash, so a card that
  changed between display and answer is refused, never silently approved.
  """

  alias Compos.Core.Principal
  alias Compos.Core.Agent.Backend

  @doc "`:ok` when the caller may answer a card of the chat SLUG, else `{:error, {:not_user, WHO}}`."
  def check(slug) do
    case Principal.current() do
      :user -> :ok
      {:system, {:policy, ^slug}} -> :ok
      p -> {:error, {:not_user, Principal.to_text(p)}}
    end
  end

  @doc "Whether the caller is the human."
  def user?, do: Principal.current() == :user

  @doc "The lock of one permission request EVENT (a backend plist): its exact act, hashed."
  def card_hash(event) do
    fields = for k <- ~w(rpc-id title kind raw options editor), do: Backend.plist_get(event, k)

    :crypto.hash(:sha256, :erlang.term_to_binary(fields))
    |> Base.encode16(case: :lower)
    |> binary_part(0, 32)
  end
end
