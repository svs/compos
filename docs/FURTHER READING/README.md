# Documentation

The rules each subsystem keeps are beside it: ARCHITECTURE.md names them.

- [Start with AI](../../apps/compos_core/priv/tutorials/START-WITH-AI.md) —
  connect a model, then practise chats, file context, and agent tasks.
- [Architecture](ARCHITECTURE.md) — the one rule, the layers, and the per-subsystem documents.
- [Manual](manual/README.md) - the generated user manual: [How do I](manual/HOW-DO-I.md), [Commands](manual/COMMANDS.md), and [Global keys](manual/KEYS.md). The editor writes it from its own registries. Run `bin/docs` after a change to a command, a key, or a howto.
- [Simplification audit](internal/SIMPLIFY-AUDIT.md) — the current state, what to look for, the queue.
- [Kernel](internal/proposals/KERNEL.md) - a draft proposal: the small program inside compos, its line budget, and what moves out.
- [Known failures](internal/KNOWN-FAILURES.md) — the tests that were already red.
- [Cleanup queue](internal/CLEANUP-QUEUE.md) — the 2026-08-22 scan; open items are marked in the audit.
- [ONE CHAT](internal/SIMPLIFY-SPEC.md) — the agent and chat design, 2026-08-08.
- [UI components](COMPONENTS.md) — agent-facing component contract.
- [Org-mode plan](internal/ORG-MODE-PLAN.md) — Org implementation status and design.
- [Code browser](CODEBROWSER.md) and its [plan](internal/CODE-BROWSER-PLAN.md).
- [MCP server](internal/protos/mcp-proxy.html) - how external agents reach the editor tools over the daemon MCP socket.

Essays: [The New Browser Was Emacs All Along](EMACS-AS-AGENT-HARNESS.md),
[Cordis, Lisp, and JavaScript](CORDIS-VS-EMACS.md), [Beyond tools](BEYOND-TOOLS.md),
[Introduction](INTRODUCTION.md), [Homepage brief](internal/COMPOS-HOMEPAGE-BRIEF.md).
