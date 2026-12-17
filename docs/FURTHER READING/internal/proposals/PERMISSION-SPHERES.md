# Spheres: the permission system we want

Status: concept, 2026-12-17. `PERMISSIONS.md` beside this file evaluates today's system and gives a path from it. This file describes where that path ends.

## The idea

A person gives an agent a sphere: what it may touch, for which mission, and within which limits. Inside its sphere the agent acts with no card and no model in the way. Outside its sphere the agent asks, and it goes on with other work while the ask waits. Every act carries its origin, so the editor always knows whether a person or an agent did it, and on whose authority. A person's own acts are never gated.

## Goals

- A long-running agent works alone inside its sphere for hours or days.
- A grant never fails. When the person allows an MCP server, every call to every tool of that server runs. The same holds for a folder, a host or a branch.
- The person always knows who did what, and under which grant.
- A no is never silent. Only a rule that the person wrote refuses. Everything else outside the sphere asks.
- The same act in the same sphere gets the same answer every time. No model takes part in the decision.

Not a goal: to guess at run time what the person meant. A sphere states it before the work starts.

## 1. Origin: who acted

Every act has an origin. The lane that receives the act sets it. The content of the act never sets it, and an agent cannot change its own origin.

| Origin | Set by | Gated |
| --- | --- | --- |
| person | a key press, a click, `M-x` from the keyboard | no |
| agent | the MCP proxy, the ACP lane, the direct lane, an agent's eval | by its sphere |
| agent for an agent | a child chat that another agent started | by the child's sphere, which is a subset of the parent's |
| agent on a schedule | a cron run, a listener wake, a todo runner | by the agent's standing sphere |

- The origin is a chain: `child-3 <- planner <- person, sphere S`. The card, the transcript, provenance and the log show the whole chain.
- A package function runs with the origin of its caller. An agent that calls `mail-search` reads mail as that agent.
- Text is data. Words in a chat are the person's intent only when the person typed them. An agent's message, a tool result, an event body or a web page never grants anything.
- Only a person's gesture on a structured surface grants: a card button, the sphere editor, a command. A sentence such as "go ahead and push" is intent. It does not change the sphere.
- The person's own acts keep the ordinary editor confirmations, such as killing a modified buffer. Those are part of the interface, not permissions.

## 2. The sphere

| Field | Example | Notes |
| --- | --- | --- |
| mission | "Keep the test suite green on claude/* branches" | Text for the agent and for the person. The check never reads it. |
| holders | chat X; every chat of group G; the runner of todo T; agents of role R | |
| files | read and write `~/src/compos` | Edits go through buffers; shell writes go through the sandbox. |
| shell | inside the sandbox | Outside the sandbox asks. |
| network | `github.com`, `hex.pm` | Through the sandbox proxy. |
| mcp | `gdrive`, `github`, `linear` | Whole servers. See section 4. |
| editor | mail: read; todo: write; chat: write | Catalog domains and effects. |
| outward | push to `claude/*`; send mail to `@mycompany.com` | The floor items that this sphere may do without a card. |
| limits | 5 USD a day; 50 sends a day; 200 shell commands an hour | Reaching a limit asks, and the card shows the numbers. |
| lifetime | until todo T is done; until 2027-01-31; until revoked | |
| asks go to | the chat's card and a phone notification; a digest at 18:00 | |
| children | may start sub-agents with a subset | |

- A sphere is data in one file. `M-x permissions` shows every sphere, its holders and its capabilities. The person edits, narrows and revokes a sphere there.
- An agent that holds several spheres gets their union. A child gets the intersection of what the parent holds and what the child asks for. A child never holds more than its parent.
- A revocation takes effect at the next act.
- A new chat gets the default sphere of its group: the project folder through buffers, the sandboxed shell, the group's MCP servers, and no outward acts.

## 3. The check

```
1. The origin is a person                           -> run
2. A rule that the person wrote denies the act      -> refuse, and name the rule
3. The act is on the floor and the sphere omits it  -> ask
4. The act is in the sphere and inside the limits   -> run
5. Anything else                                    -> ask
```

- The check is a pure function of the origin, the act, the spheres and the person's rules. It reads no model, no network and no clock, except for the lifetime and the limits. It cannot answer "uncertain".
- Only step 2 refuses. Steps 3 and 5 ask. No timer turns an ask into a refusal.
- When the check raises because of a bug, the answer is ask, the log records the bug, and the person sees the card. It does not refuse and it does not run.
- The floor is a short list that the person owns: push to a protected branch, send to a new recipient, publish, deploy, delete outside jj and the trash, and spend past a limit. A sphere can include a floor item, so a trusted agent can push to its own branches with no card.

## 4. MCP: the server is the unit

- To allow server S in a sphere is to allow every tool of S, including tools that S adds later.
- The check for an MCP call is one membership test: is S in the sphere of this origin? Nothing else reads an MCP call. No tool-name pattern, no effect guess, no secret scan, no model and no taint applies.
- Every lane gives the check the server and the tool as data. No lane sends a display title that a pattern must take apart.
- What the agent sees is a separate setting: the tool surface (section 5). A tool that is hidden from the agent is still allowed. For a server outside its sphere, the agent can ask with `(sphere-request! 'mcp 'S WHY)`.
- One place says that a server is allowed: the sphere. Registration installs a server, and the connection is mechanism.
- The backend hears the same grant. compos gives Claude Code `mcp__S__*` and gives Codex the same approval, so the backend does not ask either. Both read the same data, so they cannot disagree.
- A person can add an exception to one tool, for example deny `delete_repository`. That is a rule of step 2. No exception exists by default.
- When a sphere holds a server that reads outside text (mail, web, Slack) and also a way out (send, push, a server that writes), the sphere editor shows a warning once, when the person makes the sphere. The warning never comes at call time.

## 5. The tool surface: what the agent sees

The sphere says what an agent may do. The tool surface says which tools the agent sees, so that its context holds what the work needs. The two are separate settings. gptel keeps them apart in the same way: `gptel-tools` chooses the tools that a request sends, and the `:confirm` key of a tool decides whether a call asks.

- Each tool has one of three levels:

| Level | What the agent's context holds | When to use it |
| --- | --- | --- |
| shown | the tool's full schema, in every request | tools that the work uses often |
| listed | the tool's name and one line, in a short catalog; the schema comes on demand through `mcp-find` and `mcp-tool-schema`, or through the provider's deferred tool loading | the default for MCP servers |
| hidden | nothing; search does not find the tool | tools that only distract this agent |

- The surface is a subset of the sphere. A tool that the agent may not call is never shown or listed, because it costs context and leads to a refused call.
- Hiding never refuses. When an agent calls a hidden tool of a granted server, the call runs. A hidden tool saves context; it is not a security gate.
- Three places set the surface, and the nearest wins: the chat, the group, and a preset. A preset is a named surface, as in gptel: "research" shows the web tools and lists the rest.
- `M-x chat-tool-surface` becomes a menu, as gptel's tool menu is. It shows each server and each tool with its level and its cost in tokens, and the total. One key moves a tool between the levels.
- After an agent fetches the schema of a listed tool, that tool stays shown for the rest of the session. The agent does not fetch the same schema twice.
- A change takes effect at the next turn, because a new tool list ends the prompt cache of the turn in progress. The menu says so.
- Where the backend connects to an MCP server itself, compos serves that server to the backend through its own MCP proxy, so that the same filter holds on every lane.

## 6. Asks that do not stop the work

- An ask parks only the act that needs it. The agent reads "parked as question Q: continue with other work; the answer wakes you".
- The person answers from the card, `M-x questions`, the chat list or a phone notification.
- The answers are: once; for this mission (until the sphere's lifetime ends); always in this sphere; deny with a reason. The reason goes to the agent.
- An agent can ask before it acts: `(sphere-request! CAPABILITY WHY)`. For example: "I need push to main to cut the release, because ...".
- An ask never expires into a refusal. When a run ends with asks still open, they go into the digest.
- When an agent can do nothing more until an answer comes, it ends its turn and sleeps. The answer wakes it.

## 7. Limits and review instead of prompts

- Budgets and rates are the safety net for autonomy: money, tokens, sends, pushes, shell commands. A limit asks; it does not refuse.
- Provenance and jj record every change that an agent makes, with its origin and sphere. The person reviews after the work, and undoes what is wrong. An act that is easy to undo needs no card before it runs.
- `M-x permissions` shows how much each capability was used. A capability with no use in 14 days offers "remove".

## 8. Outside text

- Inside the sphere, outside text does not change a verdict. The sphere is the limit on what a hijacked agent can do, so the person sizes the sphere with that in mind. The warning in section 4 helps at that moment.
- The chat still records which outside sources it read. Cards and the log show them as information.

## 9. What the person sees

- The modeline shows the sphere and the number of parked asks.
- A card shows the origin chain, the act, the capability that is missing, and the buttons.
- A refusal names the rule that refused and the key that opens it.
- The log holds every ask, every refusal and every outward act, with the origin and the sphere.

## 10. How it maps onto compos

| Concept | Today | Change |
| --- | --- | --- |
| origin | `current-edit-author` is `"agent:SLUG"` | an origin chain that every lane sets, and `KeyDispatch` sets to person |
| sphere | rules in `permission-rules.sexp` with a scope | rules grouped under a sphere id, new facets `server`, `host`, `branch`, `recipient`, and limits |
| check | `permit?` plus thirteen other gates | `permission-check`, with the origin first |
| MCP grant | the registry, the hub, presets, and presets on in a chat | the sphere names servers |
| tool surface | presets on in a chat; `mcp-find` for the rest | three levels per tool, set by chat, group and preset; never a gate |
| stances | `approve`, `auto`, `ask` | spheres; `ask` is a sphere that holds only reads |
| AlignmentCheck | a gate that refuses | removed from the decision |
| file-tool regex | matches any tool title | applies only to the backend's own built-in edit tools, found by name and lane |
| kept | | the floor, the sandbox, provenance, cards, `M-x questions`, a parent that answers within its own sphere |

## Why MCP calls fail today

1. The file-tool gate matches tool titles with a regex (`agent-permissions.scm:138-158`). MCP tools such as `create_file`, `write_file`, `delete_file` and `move_file` match it. `agent-filesystem-tools` is `"deny"`, so these tools are refused in every stance and on every lane.
2. AlignmentCheck judges third-party MCP calls: a backend call whose tool name starts with `mcp__` (`security-gate.scm:512`), and every `mcp-call!` in an eval (`security-gate.scm:464`). "Uncertain" and "no answer" refuse.
3. The secret tripwire scans every MCP payload (`security-gate.scm:383`). An argument that holds a token, or that names `auth.json`, is refused.
4. The Codex lane receives `serverName` but passes only the bare tool name to the policy (`codex_app_server.ex:613`). A rule cannot name the server, and a tool with the name of a compos tool gets that tool's effects.
5. A chat sees the servers of its presets (`mcp.scm:187`). A sub-agent or a woken chat without the preset gets "not in this chat's bundle" for a server that the person allowed in another chat.

Status: the first change fixes causes 1 to 4. `permit?` reads the server and the tool from the request (`permission-mcp-held-call`): the title `mcp__S__T`, the tool call's name, Claude Code's `toolName`, or the title `S: T` for a server the editor knows. When the chat holds S, the call runs before any other gate, in every stance but ask. Only a rule that names the tool (`function mcp__S__T`) or the server (`package S`) changes that. The file-tool gate skips MCP tools. AlignmentCheck and the tripwire skip a held server's tools, and an eval whose only outward calls are `mcp-call!` to held servers named as literals. The MCP proxy does the same for a server that the editor serves besides compos. The Codex lane names the server in the title. A test on each lane calls `create_file`, `write_file`, `delete_file`, `send_message` and `delete_everything` on a held server, with a credential path in the arguments, and expects each call to run.

Cause 5 remains. It needs the sphere: a child chat and a woken chat get the servers of the sphere they work in, not only the presets of their own buffer.

On a build without that change, one setting removes cause 2 and cause 3 for `mcp-call!` in an eval:

```scheme
(customize-set! 'security-gate-safe-functions
                (cons "mcp-call!" security-gate-safe-functions))
```
