---
chapter: 4
title: Editing rules and worlds
---

## Drafts and applies

Everything you edit in the Rule and World tabs is a *draft*. You can reshape a rule, retype a pattern, or rearrange heads without disturbing the run: drafts survive switching between inspector tabs, and nothing reaches the simulation until you press an explicit Apply button. Drafts are also safe by construction — removing states or symbols clamps any table entries that referred to them, so the draft is always a valid rule. An orange *edited* caption marks a rule draft that differs from the applied rule; *Revert* discards the difference.

## The Rule tab

The Form section describes the draft: its detected form (a rule string, a vant, or a turmite with some number of states), its ant number when it has one, and badges — constant turns, unbounded motion for one ant on the plane, even-length runs, reversibility, a reduction to a simpler primitive — each shown only when the property holds. The reduction badge is also a button: *reduces to RL — switch* replaces the draft with the primitive rule (its colours are read modulo the primitive's length, so the run is the same picture with fewer symbols) and opens the usual Apply… dialog.

When the rule has a string form, each letter is a chip: click it to cycle L → R → F → B, and steppers set the symbol count (up to 16) and the bracketed transient prefix. Every rule also has a table: click an entry to open a small editor and choose *Turn*, *Halt* (`H`), or *Undefined* (`--`); for turns you pick the turn letter, the symbol to write, the next state, and optionally a spawn. *Set* commits the entry and keeps the text field in sync. The table grows to 32 states and 64 symbols.

The text field accepts any notation the app reads — Turk notation, rule strings, ant numbers — and a parse failure appears in red beneath it, pointing at the offending character. *Copy* and *Paste* move canonical rule text through the pasteboard. The collapsed *Randomise* section writes a seeded random rule under your constraints ({L,R} strings only, reversible only, halt entries allowed or not — settings that do not apply are greyed out, and the section remembers its settings while you visit other tabs); *Re-roll seed* draws a fresh one, and an unreadable seed is refused with a message rather than quietly read as 1.

*Apply…* commits the draft. Unsent text in the field is parsed first (the apply aborts if it fails), a running simulation is paused, and a dialog asks how to proceed: *Restart with new rule* begins a fresh run at step 0, while *Apply to current pattern* keeps the written cells and heads as the new run's initial condition — a way of handing one rule's work to another.

```try
label: Run Langton's ant to 11,000, then edit its rule
preset: langton-rl
step: 11000
inspector: rule
```

## The World tab

Topology is *Infinite* or *Torus*; a torus takes whole-number width and height, and since a finite grid has finitely many configurations, every torus run is eventually periodic. The initial-condition builder offers *Blank* (all cells blank, one head at (0, 0) facing North, state 1), *Pattern* (character-grid text, with parse errors shown inline in red by position), and *Random region* (a square up to 2,048 cells on a side, with per-symbol weights and a seed). Head rows below give each head a position, direction, and state; with no rows, the default head applies, and heads supplied by pattern text or a random population still count, with your rows added on top. Positions are whole numbers within ±2,147,483,647 on each axis: the grid has an edge rather than wrapping around, and a head whose next move would cross it halts where it stands — the run pauses and an alert says so. An experiment that starts with more heads than the spawn cap in Settings keeps them, and the cap then bounds spawning above that count; a population of more than about a million heads is refused.

Two Apply buttons differ in reach. *Apply heads (restarts)* replaces only the head list, keeping patterns, random regions, and pencil strokes. *Apply world setup (restarts)* replaces the whole initial condition with the builder's single component plus the head rows — a caption warns when the loaded condition layers several components, because the builder shows only the first. *Clear drawn cells (restarts)* removes every pencil stroke and leaves any preset pattern or random region beneath.

## Undo: edits, not time

Every draft change registers an undo action, and the Undo menu item names what it will take back — *Rule Edit*, *Head Edit*, *World Edit*; redo returns what undo removed. Applies are undoable too: once an apply passes its checks, one ⌘Z restores the entire previous applied state — rule, initial condition, heads — and restarts the run from it. Pencil strokes and *Clear drawn cells* register the same way. Loading a document or a preset clears the undo stack.

What ⌘Z never touches is simulated time. To walk a run backwards step by step, use the transport's step-back. Edits and steps are different kinds of history, and the app keeps them separate on purpose.