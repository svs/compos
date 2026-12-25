# Product

<!-- impeccable:product-schema 1 -->

## Platform

web

## Users

Primary (owner, 2026-12-25): a technical person who does not know Emacs and does not want to learn it first: a developer or power user who already uses a coding agent or a modern terminal. They arrive because they saw the engine work (agents acting in real buffers, command buffers, one program for files, pages, mail and video). Success is that they do one real job in the first minute and, having fallen for the system, pick up its keys and depth over weeks, by habit.
Secondary (inferred from the repository): the existing users and the author, who know Emacs and want the classic keys, menubar and columns layout untouched.

## Product Purpose

compos is Emacs rebuilt on the BEAM: a headless Elixir daemon scripted in Scheme, rendered over Phoenix LiveView in a browser or a desktop shell. It exists so that an agent and a person work in the same buffers, and so that one program holds the knowledge worker's files, pages, chats, mail and media. Success for this campaign: a new install reaches its first agent edit without reading a manual, and the product's face matches the power of its engine.

## Positioning

Agents act in the user's real buffers through a policy layer written in Scheme, with provenance for what the agent wrote, over a display list the daemon owns. A chat app cannot copy that: it has no buffers, no policy layer, no per-mode commands.

## Operating Context

Installed on macOS, Windows or Linux as a desktop app, or run from source by developers. The user has a coding agent installed (Claude Code, Codex, Gemini, OpenCode, Hermes, Rex) or an API key. They work in a folder of files with a chat beside them, review what the agent changed, and switch between writing, code, review, media and mail. Reference product named by the owner for the look: Blender's current UI (Blender 5.3 on this machine), its values taken from source.

## Capabilities and Constraints

1. The design system stays: faces and the face to CSS variable pipeline, the theme registry with light and dark pairs, the chrome skeleton (menubar, group tab strip, one modeline per window, echo area), the DOM, command names, key bindings and the display list protocol. Every existing theme keeps its values.
2. What may change: the default theme pair, shipped fonts, type scale, row height, radii, gaps, shadows, the order of the first run, the default keymap for new installs, the default layouts.
3. Policy belongs in Scheme; Elixir supplies mechanism only when a mechanism is missing.
4. Known first-run defects to report upstream, not to fix in a design PR: `M-x onboarding` is undefined (the app left the tree) while the guide, the welcome text and the install steps still name it; the chat key fails with a raw adapter error when the first connector is not installed.
5. Not present today: a Windows build, a Linux AppImage or Flatpak, a per platform key glyph set (the palette shows the Mac command glyph on Linux), and a keymap preset for people who do not know Emacs.
6. Undecided: names of the new default themes and layouts, whether to bundle fonts, whether an orange accent marks the active layout tab, any telemetry stance.

## Brand Commitments

The name compos. The paper theme and the rest of the registry stay as they are. The look takes Blender's UI system as its reference and must still read as its own tool, an editor and terminal class instrument, never a chat app or a template site.

## Evidence on Hand

Measured on the real build (2026-12-25, 1440x900, branch `design/first-impression`, base `f433c97e`): screenshots in `../design-notes/shots/`, the plan and the Blender theme extraction in `../design-notes/PLAN.md` and `../design-notes/blender-5.3-default-theme.json`. No user testing has been done. No usage data exists.

## Product Principles

1. One real job before any lesson: the first minute proves the engine, keys come later.
2. Depth by habit, not by manual: the interface shows the next key when the user's own actions say they are ready.
3. Defaults for the newcomer, nothing taken from the veteran: every classic behavior stays one choice away.
4. Its own instrument: neutral, dense, confident, with one rule of colour that belongs to compos.
5. Evidence before proposals: see the real build, then design.
