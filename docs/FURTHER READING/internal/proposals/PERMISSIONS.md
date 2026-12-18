# Permissions: evaluation and a proposed design

Status: proposal, 2026-12-17. Phase 1 is built (see "Migration"). Phase 2 is in progress. Phases 3 to 5 are not. Line numbers in the evaluation refer to commit e0911db, before Phase 1.

## Verdict

The agent blocks without asking because a model answers the asks. Since 2026-12-11 (commit 827183e), the security gate sends every "ask" verdict to the AlignmentCheck model when the chat stance is `auto` or `approve`. The model can give only "allow" or "deny": the answers "uncertain" and "no answer" both deny with the shipped settings. So in the default stance, a Claude Code or Codex chat cannot show a permission card. The person sees a refusal line, or nothing.

A second model sorts shell commands into kinds, and that kind also decides allow, ask or refuse. The two models can give a different answer to the same request on a different run. That is the "random" part.

The design below keeps the rule engine (`permission-rules.scm`) and makes it the only part that decides. Models give facts and advice. Only a rule that the person can see in `M-x permissions` can deny. An ask always reaches a person, and it waits for that person. It does not become a deny after 30 seconds.

## What a request passes through today

A request can meet these gates. The order and the set differ by lane.

| # | Gate | Where | Decides by | When it cannot decide | What the person sees on a no |
| --- | --- | --- | --- | --- | --- |
| 1 | Profile deny patterns | `agent-permissions.scm:30` | regex | - | "permission denied" with no reason |
| 2 | Secret tripwire | `security-gate.scm:417` | substring | - | ACP: "permission denied" with no reason. Proxy: the tool result only |
| 3 | Rule engine | `permission-rules.scm` | rules | no rule: falls through | a card, when the ask reaches one |
| 4 | Filesystem tools | `agent-permissions.scm:154` | tool title regex | - | a line that names `C-c b f` |
| 5 | Stance branches in `permit?` | `agent-permissions.scm:271` | code | - | - |
| 6 | Command predicates | `allow-command-when!` | code | - | - |
| 7 | Catalog effects | `agent-permissions.scm:108` | effect stamps | - | - |
| 8 | AlignmentCheck | `security-gate.scm:650` | model | deny | ACP: a line. Proxy: the tool result and `*security-log*` |
| 9 | Shell kind, payload time | `tools.scm:2666`, `decide.scm:804` | model | allow | proxy: a card in the `ask` stance only. Direct lane: a refusal in the tool result |
| 10 | Shell kind, run time | `decide.scm:827` | model | allow | nothing (the agent gets an error) |
| 11 | Call gate | `tools.scm:2417` | rules | - | off by default |
| 12 | Sandbox | `agent-sandbox.scm` | kernel (macOS only) | - | changes the verdict of 9 and 10 |
| 13 | Card deadline | `agent-permissions.scm:336-342` | timer | deny after 30 s or 120 s | "timed out" on backend cards only |
| 14 | The backend's own mode and settings | Claude Code, Codex | the backend | - | nothing in compos |

Four lanes compose these gates: the ACP lane (`agent.scm:304`), the MCP proxy (`tools.scm:2736`), the direct lane (`llm-gate.scm`, `llm-tool-call`), and the inline `M-o` session (`chat-mode.scm:507`).

## Why the agent blocks without asking

The causes are in order of effect.

### 1. In the auto and approve stances, no card can appear on the ACP lane or the proxy

`security-gate-should-judge?` (`security-gate.scm:527`) returns true for any verdict except deny, in any stance except `ask`, when the call is a sink or when the verdict is `ask` and `security-gate-replace-asks` is on (the default). Then `security-gate-judge-async!` replaces the verdict with the model's answer (`agent.scm:369`, `tools.scm:2767`). The model's three answers map to allow, deny and deny (`security-gate.scm:642`). So the card branch runs only in the `ask` stance, where every tool call asks. No stance asks for only the risky calls.

The same path also lets calls through that a rule says must ask. The locked rules from the old deny-list (`git push`, `rm -rf`, send mail, publish, deploy) give `ask`. In the `auto` and `approve` stances the model decides them, and "aligned" runs them with no card. The comment at `agent-permissions.scm:14` says "the deny-list still stops the irreversible outward acts, whatever the stance". That stopped being true on 2026-12-11.

### 2. "Uncertain" and "no answer" are a deny

`security-gate-on-uncertain` and `security-gate-on-error` default to `deny` (`security-gate.scm:20-26`). A missing API key, a slow network or a model outage stops every sink call. `decide.scm:340` states the opposite rule for the shell gate: "A classifier that cannot be reached must never become a lock on the editor."

### 3. The model often has no intent to compare with

The gate keeps at most six recent prompts of 1200 characters (`security-gate.scm:270`). It drops "Continue." (`:128`) and every agent wake except a todo assignment (`:131-137`). With nothing kept, the model reads "(no recorded user directive)" (`:617`). The model's own definition of "uncertain" is "the trusted user intent is missing or too ambiguous" (`:631`). So a chat that another agent woke, a listener wake that keeps only its one-line note, or a long task that moved past its first prompts often gets "uncertain", which is a deny.

### 4. Most shell commands count as sinks

A shell command is safe only when it starts with one of 20 prefixes (`security-gate.scm:73`): `mix `, `cargo `, `npm `, `git status` and others. `ls`, `cat`, `rg`, `find`, `make`, `jj`, `bin/docs` and `python script.py` are sinks. Each one waits for a model call, and each one can get "uncertain". The effect `unknown` is also a sink (`:164`), so every function without a catalog stamp goes to the model.

### 5. The shell kind comes from a model, and two of its three paths refuse with no card

`decide-shell-kind` (`decide.scm:545`) asks the fast model which kind a payload's shell commands are. The answer is cached in memory by the exact text, 200 entries, until a restart. The kind then picks `allow`, `ask` or `refuse` from `decide-shell-policy` (`decide.scm:478`: edit and read ask).

- The proxy turns an `ask` kind into an `ask` verdict (`tools.scm:2666`). In the `ask` stance that is a card. In the other stances, cause 1 gives it to AlignmentCheck.
- `decide-shell-gate-hook` on `tool-call-hook` (`decide.scm:804`) turns an `ask` with no approval into a refusal. On the direct lane, `permit?` does not know the shell kind, so this hook is the only place the policy acts. Every `ask` kind is a refusal there.
- `shell-command->string` asks again on the final command string at run time (`agent-sandbox.scm:144`, `decide.scm:827`). It classifies that string with its own model call. When that answer differs from the payload's answer, the gate refuses a command that the payload check allowed.

When the model does not answer, the kind is `#f` and the command runs. The shell gate fails open while the security gate fails closed.

### 6. The secret tripwire matches substrings and has no override

`security-gate-secret-hit` (`security-gate.scm:417`) refuses any outbound or shell payload that contains a live secret value or one of the markers in `security-gate-sensitive-paths`, as a substring: `auth.json`, `id_rsa`, `secrets.scm` and others. `grep -rn auth.json lib/` is refused. No card offers an override, and the ACP lane shows "permission denied" with no reason.

### 7. A card denies itself after 30 seconds

`permission-ask-timeout-ms` is 30000 (`agent-permissions.scm:340`). It applies to every card the proxy raises, also in a chat the person is looking at. When the deadline passes, the agent reads `decide-refusal 'denied`: "refused: denied in the chat. Do not retry it" (`decide.scm:465`). The person did not deny anything, but the agent stops as if they did.

### 8. The lanes disagree

| Same request | ACP lane | MCP proxy | Direct lane |
| --- | --- | --- | --- |
| AlignmentCheck runs | yes | yes | no |
| A shell `ask` kind in an eval payload | not classified: the model judges each shell line of the backend's own tool | the model decides; a card only in the `ask` stance | a refusal with no card |
| Chat stance applies | yes | only through the rule engine: the fallback calls `(permit? #f ...)` (`tools.scm:2721`) | yes |
| Card deadline | 120 s when no window shows the chat | 30 s | none |

The inline `M-o` session answers its backend's requests with `permit?` alone, and a refusal there writes no line (`chat-mode.scm:503`).

### 9. Nobody can see why

AlignmentCheck writes to `*security-log*`. The tripwire writes there only on the proxy lane. The shell gate and the card deadline write nowhere. `permission-policy-report` (`agent-permissions.scm:456`) reads the per-chat Always list that the rule engine retired, and it does not name the security gate. `docs/07. AGENTS.md` describes three stances and a deny-list. It does not mention the security gate, the shell gate, the tripwire or the deadline, and it names `untrusted?` as the trust mark, which the gate retired.

## Structural problems

- Fourteen gates decide, in five files and four lanes. CLAUDE.md says "Two implementations of one idea is a bug." Here one idea has fourteen.
- Policy has two forms. The rule engine (commit 8079f45) made rules: data that `M-x permissions` shows. The gates after it (AlignmentCheck, the shell kind at run time, the tripwire) decide in code and skip the rules.
- The gates use four failure policies: AlignmentCheck denies, the shell gate allows, `llm-gate` denies, and the ACP lane asks when `permit?` raises.
- Two models give final verdicts. A model answer is a guess with an error rate, and a final verdict needs a person or a rule.
- One refusal text covers three different events: the person said no, nobody answered, and a rule said no.

## What other systems do

Every system below sends doubt to a person, or refuses with a reason and then escalates to a person after a few refusals. One exception is on record: Claude Code's auto mode blocks when its classifier gives no verdict, and users report stuck sessions for that reason. The sources were checked in December 2026 and are listed at the end of this section.

| Technique | Who | What it does | What this design takes |
| --- | --- | --- | --- |
| Refuse and continue, then escalate | Claude Code auto mode [1], Codex auto-review [5] | A classifier refusal goes back to the agent with the reason and "find a safer way, do not work around it". After 3 refusals in a row or 20 in a session, Claude Code stops and asks the person. Codex stops after 3 in a row, or 10 of the last 50. A "recently blocked" list (Codex: `/approve`) lets the person allow one retry. | the refusal counter, the "recently refused" list |
| A model picks only between run and ask | Cline, Goose, OpenHands [7] | The model sets "needs approval" or a risk level. The flag picks auto-run or a prompt. It never refuses. OpenHands asks the person when the risk is unknown. | an advisor never denies |
| A violation asks, it does not block | CaMeL [9], FIDES [10] | CaMeL: "executions that violate security policies will not be blocked, but they will require user confirmation". FIDES has `approval_on_violation`. | the `tainted` facet asks |
| Gate on the mix, not on the text | Meta "Rule of Two" [11], Willison "lethal trifecta" [12] | Untrusted input, private data and a way out in one session need a person. | the `tainted` facet |
| Sandbox first | Anthropic sandbox-runtime [3], Codex `workspace-write` [4], Cursor [6] | An OS sandbox for files and network. Anthropic: 84% fewer prompts. Cursor: agents stop 40% less often. A command that the sandbox stops can ask to run outside it, and the tool result names the limit. Cursor removed its command deny-list after four bypasses. | Phase 4 |
| One ordered rule set, with a reason per rule | Claude Code [2], Codex execpolicy [4], Gemini CLI [8], Progent [13], Amp [8] | One precedence rule decides. Each rule carries a justification that the refusal shows. Codex wants an alternative in each `forbidden` rule. Amp's `permissions test` shows which rule matches a call. | one pipeline, `instead` text, `permission-why` |
| A timeout is not a refusal | MCP elicitation [14], Codex auto-review [5] | An unanswered or dismissed request is "cancel", not "decline", and the server asks again later. Codex: "a timeout alone doesn't mean the action was unsafe". | asks that wait |
| Shadow mode before enforcement | SELinux permissive, AppArmor complain, OPA Gatekeeper `dryrun` and `warn` [15] | A new policy logs what it would deny. AppArmor enforces explicit deny rules in complain mode: heuristics log, rules decide. `audit2allow` writes allow rules from the denial log. | shadow mode, `permission-suggestions` |
| The refusal names the policy | AWS IAM [16] | Since January 2026, an access-denied message names the policy that denied. | each refusal names its rule |

The numbers that matter here:

- AlignmentCheck itself (Meta LlamaFirewall [17]): 2.5% to 4% false positives with a large model. On AgentDojo it cut task success from 47.7% to 43.1%, so about one benign task in ten failed. Small backing models gave "severe utility degradation". compos runs it on the `fast` purpose model.
- Claude Code's classifier [1]: 8.5% false positives for its fast first stage alone, 0.4% for the full two-stage pipeline. Users still report stuck sessions when the classifier was unavailable, because an outage did not count toward the escalation (GitHub issues 82653 and 74351).
- Adaptive attacks bypass most published injection classifiers at more than 90% success [18]. A classifier lowers risk, but it cannot be the boundary. So it gets no deny that a person cannot appeal.
- The brain's response to a warning drops sharply after the second exposure [19]. Click-through rises with false positives [20]. Claude Code users accept 93% of manual prompts [1]. The goal is fewer cards that are right, not more cards.
- Felt et al. [21]: grant automatically what is easy to undo, and audit it; use a runtime dialog for the rest; "multiple mechanisms should be avoided" for one permission. Saltzer and Schroeder [22]: a fail-safe refusal is safe because it "will be quickly detected". A silent refusal is not detected.

Sources:

1. Claude Code auto mode: https://www.anthropic.com/engineering/claude-code-auto-mode and https://code.claude.com/docs/en/permission-modes
2. Claude Code rules: https://code.claude.com/docs/en/permissions
3. Claude Code sandboxing: https://www.anthropic.com/engineering/claude-code-sandboxing
4. Codex sandbox, approvals and execpolicy: https://learn.chatgpt.com/docs/agent-approvals-security and https://github.com/openai/codex/blob/main/codex-rs/execpolicy/README.md
5. Codex auto-review: https://learn.chatgpt.com/docs/sandboxing/auto-review
6. Cursor: https://cursor.com/blog/agent-sandboxing and https://www.backslash.security/blog/cursor-ai-security-flaw-autorun-denylist/
7. Cline https://docs.cline.bot/features/auto-approve, Goose https://github.com/block/goose/blob/main/documentation/docs/guides/managing-tools/tool-permissions.md, OpenHands https://docs.openhands.dev/sdk/arch/security
8. Gemini CLI https://geminicli.com/docs/reference/policy-engine/, Amp https://ampcode.com/notes/permissions
9. CaMeL: https://arxiv.org/abs/2503.18813
10. FIDES: https://arxiv.org/abs/2505.23643
11. Agents Rule of Two: https://ai.meta.com/blog/practical-ai-agent-security/
12. The lethal trifecta: https://simonwillison.net/2025/Jun/16/the-lethal-trifecta/
13. Progent: https://arxiv.org/abs/2504.11703
14. MCP elicitation: https://modelcontextprotocol.io/specification/2025-11-25/client/elicitation
15. SELinux https://fedoraproject.org/wiki/SELinux/audit2allow, AppArmor https://manpages.ubuntu.com/manpages/noble/man8/aa-complain.8.html, Gatekeeper https://open-policy-agent.github.io/gatekeeper/website/docs/violations/
16. AWS IAM: https://aws.amazon.com/blogs/security/enhanced-access-denied-error-messages-with-policy-arns/
17. LlamaFirewall: https://arxiv.org/abs/2505.03574
18. The Attacker Moves Second: https://arxiv.org/abs/2510.09023
19. Anderson et al., habituation: https://dl.acm.org/doi/10.1145/2702123.2702322
20. Akhawe and Felt, Alice in Warningland: https://www.usenix.org/conference/usenixsecurity13/technical-sessions/presentation/akhawe
21. Felt et al., How to Ask for Permission: https://www.usenix.org/system/files/conference/hotsec12/hotsec12-final19.pdf
22. Saltzer and Schroeder: https://www.mit.edu/~Saltzer/publications/protection/Basic.html

## Design

### Rules for the design

1. One decider. `permission-check` is the only function that gives a verdict, and every lane calls it. Every gate above becomes a fact source, a rule source or an advisor.
2. Only a rule denies. Each deny names a rule that the person can see and change in `M-x permissions`. A model never denies.
3. An ask reaches a person. No model, timer or stance turns an ask into a deny. Only the person, or a rule that the person wrote, answers an ask.
4. An unanswered ask waits. The agent reads "waiting for the person", not "denied".
5. Deterministic first. A model fills in only a fact that the parser and the catalog do not know. The editor keeps its answer, shows it, and lets the person correct it.
6. Every refusal explains itself to the person and to the agent, and names the next step. Refusals that repeat stop the turn and ask the person.
7. Fail toward the person. When a classifier or an advisor fails, the verdict is the rule's own verdict. An ask stays an ask.
8. A new gate runs in shadow mode first. It logs what it would do, and it enforces only after the log shows its error rate.

### The pipeline

```
request -> actions -> facts -> rules -> advisors -> verdict -> outcome
```

| Step | Does | Exists today as |
| --- | --- | --- |
| actions | Splits a request into one action for each act: each call in an eval payload, each command in a shell line. | `permission-request-actions`, `mcp-proxy--actions` |
| facts | Adds facts to each action: effects, shell kind, verbs, paths, hosts, "inside the sandbox", "the chat read outside text", "the payload holds a live secret". | catalog stamps, `decide-shell-kind`, `security-gate-note-read!`, `security-gate-secret-hit` |
| rules | Picks the winning rule for each action, then the strictest action of the request. | `permission-decide-all` |
| advisors | May move `allow` to `ask`. May move `ask` to `allow` only where the rule delegates to it. Never gives `deny`. | AlignmentCheck |
| outcome | `allow` runs. `notify` runs and writes a line. `ask` raises a card and waits. `deny` refuses and names the rule. | four copies, one per lane |

`(permission-check REQUEST CTX)` returns `(verdict V rule ID action A reason TEXT trace ((STEP RESULT) ...))`. The trace feeds the log and `M-x permission-why`. Elixir keeps the mechanism: the card, the wait, the deferred reply. Scheme keeps the policy.

### Who may give each verdict

| Verdict | A user rule | A stance or floor rule | A model advisor | A timeout or an error |
| --- | --- | --- | --- | --- |
| allow | yes | yes | only from `ask`, only where the rule delegates | no |
| ask | yes | yes | yes, from `allow` | it keeps the ask |
| deny | yes | yes, with an `instead` text (for example `jj` through the shell) | no | no |

### Stances become rule sets

The three stances stop being branches in `permit?`. Each stance is a named set of rules with the lowest precedence, and `M-x permissions` shows each one as "from stance". A user rule always wins over a stance rule.

| Stance | Runs without a card | Asks |
| --- | --- | --- |
| `ask` | pure and read effects | every write, execute and send |
| `default` | reads; edits, builds and tests inside the sandbox | writes outside the sandbox, a network host not on the list, the floor |
| `trusted` | everything except the floor | the floor |

Without a sandbox (Linux today), `default` asks for a shell command that writes files, as `decide-shell-policy` does now. `auto` and `approve` become `default`, and the old names stay as aliases.

The floor is a small set of locked rules that every stance keeps: send mail or a message, push, publish, deploy, delete forever, and a live secret in a payload that leaves the machine. The floor asks. It does not deny. A person can unlock a floor rule in `M-x permissions` and nowhere else.

### Facts: a deterministic shell classifier

- Split each shell line into commands with the existing word splitter (`decide--sh-words`), or a tree-sitter bash grammar for pipes and redirects.
- Look up each verb in `shell-command-kinds`, a `defcustom` table of about 150 common verbs (`ls`, `cat`, `rg` read; `make`, `mix test` build; `curl`, `ssh` external). Read `git` and `jj` by subcommand. A `>` or `>>` redirect makes the command an edit.
- A pipeline takes the strictest kind of its commands.
- Ask the model only for a verb that the table does not hold. Save the answer to disk, show it in `M-x permissions` as a learned verb, and let the person correct it.
- The payload check and the run-time check call the same function with the same cache, so they cannot disagree.

### Asks that wait

- A card waits until the person answers it. No deadline turns it into a deny in a chat that a person can reach.
- When a lane cannot hold the call open (an MCP call has its own timeout), the agent gets a "pending" result after `permission-wait-ms`: "The request waits for the person as question Q. Do not try another way to do the same act. Do other work, or end the turn. The answer wakes you." When the person answers, `agent-wake!` tells the chat the answer, and an allowed call runs then.
- An unattended run (a cron job, a listener) parks its asks in `M-x questions` and sends a notification. The run goes on with its other work.
- The refusal texts become three: "the person denied this", "rule R denies this", and "nobody answered yet".

### Refusals that explain, and an appeal

- Each refusal writes one line in the chat: the act, the rule, and a key. RET on the line opens the rule in `M-x permissions`. `C-c C-y` on the line allows the act once and runs it again.
- A rule carries `why` (it exists) and a new `instead`: the safer way to do the same work. The refusal shows both to the agent, as Codex execpolicy does.
- Each refusal tells the agent its next step. For a rule that is not locked, the agent may call `(permission-request! ACTION WHY)`. That raises a card with the agent's reason on it. A denial becomes a question, so the agent asks instead of giving up or trying a way around the gate.
- A locked deny rule refuses the appeal, and its text says so.
- The chat counts refusals. After three in a row in one turn, or ten in one session, the chat stops the turn and shows one card that lists them, each with "allow once". This is the escalation of Claude Code and Codex. A sandbox stop counts as a refusal.
- `M-x questions` keeps a "recently refused" list. One key allows a retry of that exact act.

### The sandbox carries the load

A sandbox removes most asks without a model. When the kernel holds every write inside the work tree and every connection goes through a host allowlist, an edit, a build or a read cannot do harm outside the task, so it needs no card.

- Linux gets the same sandbox as macOS: `bwrap` (bubblewrap) or Landlock for files, and a local proxy with a host allowlist for the network.
- A command that the sandbox stops raises a card: "this command needs to run outside the sandbox: run it?" The person answers once, or adds a rule.
- With the sandbox on, the `default` stance asks only for writes outside the sandbox, new hosts, and the floor.

### Outside text asks; it does not deny

The chat keeps its taint list (`security-gate-note-read!`). A rule facet `tainted` matches an action in a chat that read outside text. The `default` stance holds one rule with it: an action with the effect `external`, `send` or `spend` asks in a tainted chat, even when another rule allows it. The card names the sources the chat read. This is the "Rule of Two": outside text, private data and a way out do not meet without a person. It needs no model, so it gives the same answer every time.

### AlignmentCheck becomes an advisor

AlignmentCheck stays, with a smaller job. It runs only on an action that a rule allows and that is a sink in a tainted chat. "Hijack" turns the allow into an ask, and the card shows the model's reason in a warning row. "Uncertain" and "no answer" change nothing. A rule can delegate its ask to the advisor with `delegate advisor`. Then "aligned" runs the call and writes a `notify` line. No shipped rule delegates.

An advisor may also choose which button a card puts first. The person still presses it. A contextual model of this kind halved the error of ask-on-first-use prompts on Android (Wijesekera et al., IEEE S&P 2017).

It ships in shadow mode first. It writes what it would do to the log. When the log shows how often the person overrides it, the setting `security-gate-mode` turns it on.

### Learning from answers

- When the person allows the same selector three times in one group, the next card puts "Always in this group" first.
- When the person denies the same selector twice in one chat, the next card puts "Deny always in this chat" first. Android stops a prompt after two denials for the same reason.
- `M-x permission-suggestions` lists asks that the person always allowed and refusals that the person always overrode, each with one key to write the rule. SELinux `audit2allow` does the same job from its denial log.

### One log and permission-why

- `*permission-log*` takes every verdict that is not a plain allow: the time, the chat, the action, the verdict, the step that decided, the rule, and the time the step took. It replaces `*security-log*`.
- `M-x permission-why` shows the trace of the last refusal in a chat, or of the refusal line at point.
- `permission-policy-report` reads the rule engine and the trace, not the retired per-chat list.

## Migration

Each phase ships alone and keeps the suite green.

**Phase 0: settings, today.** No code. See "Relief now" below.

**Phase 1: a model never denies, and an ask reaches a person.** Built on 2026-12-17. This phase removes the reported problem. Before it, a fix made a tool of an MCP server that the chat holds always run, on every lane (PERMISSION-SPHERES.md, "Status").

- Built: `security-gate.scm`: `should-judge?` runs only on an `allow` verdict. `map-choice` gives `ask` for "hijack", with the reason in a warning row above the card. "Uncertain" and "no answer" allow by default, and their `deny` setting asks. `security-gate-replace-asks` has no effect.
- Built: the tripwire gives `ask` with a warning row, not `reject`, on all three lanes. A proxied call with no chat to ask is still refused. A path marker matches only whole parts of a path.
- Built: the proxy card parks at its deadline. The agent reads "pending" and goes on. The card stays in the chat, and the answer runs the call and wakes the agent with its result.
- Built: the direct lane asks the shell policy at its gate (`llm-tool-gate`), as the proxy does, so an `ask` kind raises a card there too. The allowed payload runs through the shell gate's ask once.
- Built: every refusal that no person gave writes a chat row with its reason, on the ACP lane, the direct lane and the proxy. The inline `M-o` session says it in the echo area.
- Built: the refusal counter. Three refusals in a row, or ten since the person's last message, stop the turn and write one summary row.
- Partly built: tests. Each change has Scheme tests and an end-to-end test on its lane, and a parked card is answered through `KeyDispatch.handle_key/1`. The full matrix of lane, stance and model answer is not written.
- Not in Phase 1: the proxy still reads the default stance, not the chat's, for a call that no rule decides (`(permit? #f ...)` in `mcp-proxy--verdict`). Phase 2 step 2c removes this.

**Phase 2: one pipeline.** One function gives every verdict, and each lane only carries it out. The phase has five steps. Steps 2a to 2d keep each stance as it is; step 2e changes the stances.

- 2a, the inventory. Seven places give a verdict today: `permit?` (agent-permissions.scm), the proxy (`mcp-proxy-call` and `mcp-proxy--verdict` in tools.scm), the direct lane gate (`llm-tool-gate` in llm-gate.scm), the inline `M-o` session (chat-mode.scm), the parent answers (`permission-parent-allows?`, `mcp-proxy-would-run?`), the `restart-daemon` command gate (editor.scm), and the shell gate (`decide-shell-policy`, `decide-shell-read-answer`). The proxy calls `(permit? #f ...)`, so it reads the default stance and no profile.
- 2a, a finding: one call is judged twice. Claude Code and Codex send a permission request for each call of a compos tool, and the proxy then judges the same call again with its arguments. In the ask stance this gives a card on the ACP lane, and with the chat's stance in the proxy it would give a second card. A Codex chat in the auto stance sends no request at all, so only the proxy judges it, with the default stance.
- 2b, `permission-check`. Built. `(permission-check REQUEST)` takes a request record `(lane L buf B title T kind K raw R actions A)` and returns `(verdict V step S reason TEXT trace ((STEP RESULT) ...))`. Its steps are the clauses of `permit?`, in the same order: profile, held MCP server, secret, rules, file tools, shell kind, command, effects, stance, default. `permit?` becomes one line that reads the verdict. No verdict changes. Each step has a test that reads the trace.
- 2c, every lane calls `permission-check`. Built. Codex now titles a compos tool `mcp__compos__TOOL`, as Claude Code does, so the step can tell it from a backend tool of the same name. A policy of the user's own (`agent-permission-fn!`) that answers a bare symbol decides alone on the direct lane; the stock policy, `permission-direct-policy`, answers the whole check. An `M-o` session still judges its backend's request as well as the proxy does: its hidden chat has no pane for a card, so that lane keeps its own question. The rule is: a call is judged once, where it runs, with its arguments. A request on the ACP lane for a tool that the editor serves (compos, or a server of `tool-server!`) passes with the step `served`, because every such call reaches `mcp-proxy-call`. The proxy calls `permission-check` with the chat's buffer, so the chat's stance and profile apply there. The shell policy becomes two steps of the check: `shell-refuse` (a kind the policy refuses) and `shell-ask` (a kind the policy asks for moves an allow to an ask). The direct lane, the inline session, the parent answers and `restart-daemon` call the same check. The lane keeps only the outcome: how it raises a card, waits, and replies.
- 2d, the log. Each check writes one line to `*permission-log*`: the time, the chat, the lane, the call, the verdict, the step and the rule. `M-x permission-why` shows the trace of the last check in the chat, or of a call at point. `permission-policy-report` reads the steps and the rules, not a copy of them.
- 2e, the stances become rule sets, as "Stances become rule sets" says. `permission-always-rules`, `*command-permission-rules*` and the profile deny patterns become rules. This step changes verdicts, so it waits for the open questions below.

**Redesign, 2026-12-17: the person's words in group.scm.** The person asked for three things: an allow stays allowed, one good way to say it, and the existing group config as the place. Phase 2 made each lane call one check; that grew the code and left the check in each lane. The redesign has four steps. Step 2d and 2e above are replaced by them.

- Step 1, built: a group's words hold. `group.scm` takes `'allow`, `'judge`, `'ask` and `'deny`; `agent-allow` and its kin hold in every group. Each entry is a rule of the one engine (`permission-config-rules`), with the selector `(word W)`: a tool, a function, a server or package, a server's tool, or the first words of a shell command. The engine ranks a rule by how many words of the call it names before anything else, so `git push` beats `git`. A shell line is one action per command. The `grants` step comes right after the profile: when a rule that names the call settles every action, its allow is final. No later step and no judge reads the call (`permission-final?`), and the proxy and the direct lane run it through the shell gate's ask, so the run does not refuse what the check allowed. The group's `'mcp-servers` counts as held. The card's Always and the group picker write the group's `group.scm`.
- Step 1, the bugs it fixes: the group picker wrote `'always-verbs`, which nothing read after the rules file existed. The group's `'mcp-servers` gave an agent a server, and the check did not count the server as allowed. The proxy judged a call that a rule allowed by name. The run's shell gate refused a payload that the check allowed, when the shell policy asked for its kind.
- Step 2, built: the check is in `llm-tool-call`, where every compos tool runs (`permission-run`). The proxy's check, its judge, its 30-second card and the direct lane's stock policy go. A call that the check asks about parks at once: the agent reads "pending", and the answer runs the call and wakes the agent. A parent can answer a parked card of its child. A call with no agent behind it is the person's own and is not checked; an MCP client with no chat is an agent, and an ask refuses its call. The judge runs in the check and waits for its answer. The code is 128 lines shorter.
- Step 3b, built: the held-server step goes. Each MCP server that the chat holds, through a preset or its group's `'mcp-servers`, is an allow rule of the config (`permission-config-rules`): it names the package, in the widest scope, so every rule of the person that names the server or one of its tools ranks above it. The grants step reads it with the person's words.
- Step 3a, built: the shell policy table (`decide-shell-policy`), the model that sorted shell commands into kinds, the read translator and the two shell steps go. A shell command that no word settles follows the stance, for the backend's shell and for an eval that calls a shell: `approve` asks and `auto` runs. In `approve` the sandbox runs an eval's shell command. `shell-command->string` checks the final command of an agent's eval against the words: an ask or a deny word refuses a command that the eval builds at run time, unless the person allowed the call. The jj refusal goes with the table.
- Step 3c, built: the rules file goes. A rule lives in the store of its scope: everywhere in `agent-allow` and its kin (custom.scm), a group in its `group.scm`, a chat or a task in the chat's `permission-chat-rules`, a pass in `permission-chat-passes`. The deny patterns are the default of `agent-ask`, with the destroy and spend effects. The lock goes: a person can change every rule. The Always store of each chat (`permission-always-rules`, `permission-signature`) and the unused send check (`permission-may-send?`) go. At the first boot, `permission-rules-migrate!` moves each rule of `permission-rules.sexp` into its store and writes `permission-rules.sexp.migrated`, which says where each rule went: a seed of the first engine is a default now, a notify is an allow, a pass and a shell kind go nowhere, and a chat rule goes nowhere when its chat is not open at the boot.
- Step 4, built: the judge (security-gate.scm) reads the group's `'mandate` or `agent-mandate`, the person's requests, the outside sources and the call. One choice answers the three questions: normal, injected, exfiltration, outside or uncertain. Normal allows; the others show a card with one sentence. It reads a call that a judge word names, and a call that the stance allows and that reaches outside. A judge word runs only on normal, and only in live mode (`permission-judge-mode`, shadow by default). In shadow mode the card shows, with the judge's answer above it. Both lanes read `permission-judge-runs?` and `permission-judge-verdict`; the inline lane and a parent's answer treat a judge word as an ask. One model judges for every chat (`permission-judge-model`). The chat keeps each answer by the state the judge read (`permission-judge-answers`, a runtime local). `M-x permission-judge-eval` runs seven scenarios with the live model and reports the answers.
- Step 4, the stance as the word for unsettled calls: the stances already act so. `auto` runs an unsettled call and sends a call that reaches outside to the judge. `approve` shows a card for a shell command and an editor command. `ask` shows a card for every call.
- The guard, built: an agent does not change what agents may do. The write rule `agents-do-not-write-permissions` refuses an agent's write to `init.scm`, `custom.scm`, `ai-config.scm` and every `group.scm`. Advice on `customize-set!` and `group-setting-set!` refuses an agent's change of a permission setting or a permission key. The same value passes, so a reload of the config passes. The four rule writers refuse an agent, and the stance refuses an agent that makes it wider. A call that the person allowed on a card passes (`*permission-approved*`). The default `agent-ask` holds `customize-save!` and `group-config-set!`. The sandbox profile denies the same files after it allows the compos home; nobody tested that on macOS yet. Still open: `set!`, `set-symbol-value!` and `buffer-set-local!` in an eval change a value in memory. A guard in the interpreter closes that.
- The interpreter guard, built: `permission-run` runs an allowed call under the agent's mark (`with-agent-principal`). Scheme cannot remove the mark. A lambda compiled under the mark keeps it (`{:plambda, ...}` in `eval.ex`). `Env.put_binding` refuses a protected name in a root frame (`protect-names!`). `Compos.Core.Principal` guards the write primitives (`protect-paths!`) and the local setters (`protect-locals!`, `protect-local!` with a Scheme rule that answers whether the new value gives less). A write that keeps the value passes. The probe of ten payloads: H1-H8c closed, the controls pass, overhead within noise. Open: H8d (a file the agent writes loads as the person later; plan: load files outside the kernel roots under a config mark), H9 (the shell; OS sandbox), about 18 context hops in Elixir that do not carry the mark yet, and the data model that lets agents write config. The Scheme guards above are now a second implementation; they go when the data model lands.
- The interpreter guard is the only guard now. The Scheme guards of the first bullet are gone: the write rule, the advice on `customize-set!` and `group-setting-set!`, and the refusals in the rule writers and the stance. A one-time `advice-remove!` takes the old advice off a running daemon. The mark crosses every context hop: `Lane.run` and `Lane.cast`, `SchemeTask.start`, and each one-shot callback (`Eval.keep_principal`). The second probe closed six more holes. H10: a handler setter replaced the permission handler. H11: `set!` of `*group-records*` gave a group an allow word. H12: an edit of a config buffer waited for the person's save (`Principal.check_edit!` on every buffer edit). H13: a spoofed author or a `set!` changed the person's MCP server (`*mcp-made*`, `protect-name!` with a rule). H14: a redefined builtin or kernel helper changed what a rule reads (blanket rule: under the mark, a binding that holds a procedure the agent did not make does not change). H15: a nested `with-edit-author` hid the agent (`llm-tool-author` reads the mark first). Behaviour change: an agent's eval no longer redefines or advises an existing procedure. It defines new names and edits files. Still open: H8d, H9, unprotected hook lists, and the data model (`permissions.scm`, the config mark, the migration).

**Phase 3: the deterministic shell classifier.** The verb table, the learned verbs on disk, one function for the payload and run-time checks.

**Phase 4: the sandbox on Linux.** `bwrap` or Landlock, the network allowlist, and the card when the sandbox stops a command.

**Phase 5: advisors and learning.** AlignmentCheck in shadow mode, then as an escalate-only advisor. `M-x permission-suggestions`.

## Relief now

A build with Phase 1 needs none of these settings. For an older build, these settings in `~/.compos/init.scm` stop the silent refusals. They keep the secret tripwire and the deny rules.

```scheme
;; the model judges only chats that read outside text
(customize-set! 'security-gate-mode 'tainted-only)
;; when it is unsure or cannot answer, a card asks you
(customize-set! 'security-gate-on-uncertain 'ask)
(customize-set! 'security-gate-on-error 'ask)
```

With these settings, two limits remain in an older build. In a tainted chat, the model still answers the locked asks (`git push`, send mail) and can run them with no card. A "hijack" answer still denies with no card. To see how often the gate refused you, open `M-x security-log` and count the lines that contain `[deny/uncertain` or `[deny/error`.

## Open questions

- Should a stance of `trusted` exist, or should a person get there only with user rules?
- Which notification reaches the person for a parked ask in an unattended run: the editor's notification list, the phone, or both?
- Which Linux sandbox: `bwrap` is common and simple; Landlock needs no setuid binary but a kernel of 5.13 or later.
