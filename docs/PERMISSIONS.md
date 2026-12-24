# Permissions

Status: design, agreed in outline on 24 December 2026. Not built. This is the brief for the chat that builds it.

The aim: you can say in one sentence why a chat was allowed, asked or refused, and a child chat never has to ask for what its parent already may do.

## The model

1. **Every action has an owner.** You, one named chat, or a named machine source such as a hook or a timer. Tasks, timers, callbacks and listeners take the owner of whoever started them. No owner means no permission. It never means you.
2. **Only you grant.** A grant says what, where and until when: push to `svs/compos`, in this task, until it closes.
3. **Permission flows down.** A child chat has its parent's grants or fewer, never more. When the parent loses a grant, so does the child.
4. **One place decides.** It answers allow, ask or refuse, always with the reason and the rule that gave it.
5. **The AI check can only tighten.** It may turn an allow into an ask. It never refuses by itself, and it never allows.
6. **Only your hand answers.** A tap or a key press. Code cannot answer a permission request, whoever runs it.

### What a chat may do without asking

| Kind of action | Default |
| --- | --- |
| Read in the editor and the project | Allow |
| Edit files in its own project | Allow. It can be undone |
| Run the project's build and tests | Allow |
| Read mail, messages and web pages | Allow. The chat is marked as having read outside text |
| Send, publish, push, deploy | Ask, unless granted |
| Delete what cannot be brought back | Ask, unless granted |
| Spend money | Ask, unless granted |
| Read keys and credentials | Refuse |
| Change permissions, grants or these rules | Refuse. Only you |

A chat that has read outside text cannot use its grants to send, publish or spend until you say something in it. A hook or a timer is not you.

### Asking

- A request is always a card: what will run, on what, why it asks, and the answers Once, This task, Always here, No.
- A card that nobody answers is a no. The chat hears that it timed out, not that you refused.
- When a chat offers several things and you agree to them together, each risky one still shows on the card.

## How it works today

A call passes these, roughly in this order. Read the code before you rely on the order.

| # | Check | Where |
| --- | --- | --- |
| 1 | Shell policy: some kinds of command are refused | `decide.scm`, `decide-shell-policy` |
| 2 | Secrets check | `security-gate.scm`, `security-gate-secret-hit` |
| 3 | Rules: allow, notify, ask, deny, by chat, task, group or everywhere | `permission-rules.scm`, `permission-decide-all` |
| 4 | Defaults for files, shell and effects | `agent-permissions.scm`, `permit?` |
| 5 | Chat mode: approve, auto, ask | `chat-permission-mode` |
| 6 | Security gate: an AI compares the call with what you wrote | `security-gate.scm`, `security-gate-judge-async!` |
| 7 | Parent approval | `child-permission-answer!`, `permission-ask-parent!` |

Calls from the tool server enter at `mcp-proxy-call` in `tools.scm`. Claude Code has a check of its own outside compos, which this design does not replace.

### Known holes

1. **Owner lost.** The owner is the process value `:compos_edit_author` (`with-edit-author`, `current-edit-author`). A task started by a chat reads `#f`. Seen live on 24 December.
2. **Code can answer.** `agent-permission-respond!` does not check its caller. `agent-answer-permission!`, the allow commands and the questions list all end there.
3. **The owner can be changed.** Any code can call `with-edit-author`. While a chat runs its code inside the editor this stays a guard rail, not a wall. See Scope.
4. **The AI check has the last word.** `security-gate-on-uncertain` is `deny`, so it refuses without asking you. On 24 December it refused a plain "both", then let the same command through when it was spelled out.
5. **To verify, from reading only:** a chat in ask mode skips the AI check (`security-gate-should-judge?`), and `mcp-proxy--verdict` calls `permit?` with no buffer, so the mode may not count there.

## Scope

This stops **mistakes**: a chat that misreads you and sends, deletes or spends.

It does not stop a chat that outside text has **taken over**. A chat runs its code inside the editor with your powers. That needs a second project: such code runs somewhere with less power, first for the chats that read mail, WhatsApp and web pages. Build this so that can follow: one owner, one decision point.

## Build it in this order

Each step ships alone, keeps the tests green and can be taken back. Do not start a step before the one above it is in use.

1. **Owners.** Carry the owner into tasks, timers, listeners, shell callbacks and deferred replies. Add an owner for hooks and cron. Nothing is refused yet: log each call that arrives with no owner.
   - Passes when: `(task-await (task-spawn (lambda () (current-edit-author))))` run by a chat answers that chat, nested tasks too, and your own keys never read as a chat.
2. **One decision.** One function takes the owner and the action and answers `(VERDICT REASON RULE)`. Today's checks become rows inside it, with the same answers. Every lane calls it.
   - Passes when: a table of recorded calls gives the same verdicts before and after, and `M-x` can explain any past verdict. Settle hole 5 here.
3. **Only your hand answers.** Answers come from the key and tap path. `agent-permission-respond!` refuses an owner that is not you.
   - Passes when: a chat, its task and its timer are each refused for its own request and for another chat's, and your card, key and phone tap still work, timeouts too.
4. **Grants flow down.** Grants with a scope and an end. A child reads its parent's grants at the moment it acts. Remove parent approval: `child-permission-answer!`, `permission-ask-parent!` and the wake that goes with it.
   - Passes when: a real parent and child run shows the child using a grant without asking, losing it when the parent does, and asking you for anything else.
5. **The AI check asks.** Uncertain and suspicious both become a card with the check's reason. It judges only what would otherwise be allowed.
   - Passes when: no refusal in the log comes from the AI check alone.
6. **Fold in the rest.** Modes become named sets of grants. Shell policy and file rules become rows. Delete the old paths.

## Decisions still open

The builder uses the default until you say otherwise.

| Question | Default |
| --- | --- |
| How long does a grant last? | Until the task closes, or the chat when there is no task |
| Does a restart clear grants? | No. A grant ends when it says it ends |
| How long does a card wait? | 30 minutes, and it shows on the phone |
| Which groups may push or deploy? | None by default. You grant it |
| May a chat message a person without asking each time? | No |

## For the builder

- Change one step per commit, and read `docs/07. AGENTS.md`, Permission answers, first.
- These files are live in every chat while you edit them. A mistake here can lock every chat out, or let every chat through. Test in a separate editor before you save, and keep a way for the user to answer a card at every step.
- Do not loosen a check to get past it, your own work included. When one stops you, ask with a card.
- Tests: `agent-permissions-test.scm`, `permission_test.exs`, `tool_gate_contract_test.exs`, then `bin/test-fast`.
