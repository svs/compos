# Goals and steps

Status: design, 24 December 2026. The first part is built, the rest is not. This is the brief for the chat that builds it.

A chat has a **goal**. The work moves in **steps**. Finishing a step is done. Reaching the goal is success. Today a chat says success when it has only answered your last message.

## The model

1. **A chat has one current goal**, in one line. The first real request sets it. A greeting does not.
2. **A step serves the goal.** Opening a doc, answering a question, a side fix, "go ahead". A finished step is `done`, and the goal stays.
3. **You can move the goal.** A follow-up that leaves the goal for other work sets a new one. A follow-up that goes on with it does not. When in doubt, it is a step.
4. **Success is the goal reached**, with nothing you asked for on the way still open.
5. **A goal you left is kept**, with where it stood, so it can be picked up again.
6. **You can see it and change it.** The status card shows the goal and the step apart. You can edit the goal line.
7. **A chat with a todo takes the todo's goal.** A follow-up does not change that.

### The case that shaped this

One long chat. Its first request: chats should be able to approve permissions on their child chats.

| What you said | Goal | Status |
| --- | --- | --- |
| Can they do this? | Child chat permissions | done: explained, not built |
| Starred chat isn't at the top | The same. A side fix | done: fixed |
| Can you open a doc in the right pane | The same. A step | done: the doc is open, the model is undecided |
| Goal achieved? | The same | done, with what is still open. Not success |

## What is built

- A status of its own for a finished request: `done`, beside working, success, blocked, needs-you and idle. No Archive button, and it does not close a spawned chat.
- The judge's prompt tells done and success apart (`chat-summary--turn-prompt` in `chat.scm`). It takes the goal to be the first real request.
- Every chat is told to ask with a card, never in prose (`identity.md`). The reminder hook in `~/.compos-dev/init.scm` says the same.

Check the tests in `chat-status-test.scm` before you build on this: the first run had not reported when this was written.

## What to build

1. **Keep the goal.** A conversation local holds the current line, saved in the `.chat` header and dropped by a reset. `chat-goal-status` in `chat-mode.scm` shows both places.
2. **Let the judge move it.** One more line in its answer, as TOPIC has: `GOAL: SAME`, or the new goal. SAME is the default. The status is judged against the goal that line leaves in force. Take the line out before the title is read.
3. **Keep the ones you left**, oldest first, each with its last status.
4. **Show it.** The status card: the goal on one line, the step's status under it. The chat list keeps one word.
5. **Let the user set it.** A command, and a click on the goal line. A goal the user wrote is never changed by the judge.

## Passes when

- The four rows above come out as written, run through the real judge and not a stub.
- "yes", "both", "continue" and a hook's message never set a goal.
- A clear change of work does: "forget that, let's do the invoices".
- A spawned chat that did what its brief asked is a success and closes, as now.
- A goal outlives a restart, and a goal the user wrote is not replaced.
