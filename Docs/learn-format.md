# Learn chapter format

The app loads numbered Markdown files with a short header.

```text
---
chapter: 3
title: The highway
---
```

Use second-level headings, paragraphs separated by blank lines, simple lists and blockquotes. Inline formatting supports **bold**, *italic* and `code`. Use your own wording and cite the author, year and location for source-specific claims. Generate figures with the engine. Keep licence and attribution information with any third-party material. Check measurements against the relevant preset or test and distinguish detector results from proofs.

The following fenced block adds a button that opens a live experiment.

```try
label: Watch Turk's spiral at ten steps a second
preset: turk-spiral
speed: 10
run: true
```

## Try-it directive keys (YAML-like `key: value`, one per line; all optional except label)
- `label:` button text (imperative, ≤ 60 chars)
- `preset:` loads a machine from [Presets.json](../Turmites/Resources/Presets.json) by its exact `id`, including its topology and initial conditions.
- `rule:` an inline rule text instead of a preset (rule string like `RL`, or table `Lb1 Fa2 / Rb1 Rb1`); blank grid.
- `head:` override the starting head: `x y D s` e.g. `0 0 E 1` (D ∈ N/E/S/W) — needed where a source figure starts heading east.
- `step:` jump to this step, then fit the view.
- `speed:` steps per second (1, 10, 100, …, 1e8) or `max`.
- `run: true` start running after setup.
- `view:` symbols | track | truchet | difference
- `originProbeRadius: 10` sets the window probe at the origin with the specified radius.
- `diagonals: true`, `contour: true`, `probe: true`, `follow: true`, `heads: false` (hide head sprites)
- `inspector:` rule | world | measure | log | view — opens that inspector tab
- `stepBack:` N — perform N single step-backs after setup (use with `step:`)
- `scatter:` N — before restart, sprinkle N random symbol-1 cells in a 41×41 region around the origin (seeded)
- `compare:` `x,y` — start a §6.4 perturbation comparison with that one cell flipped (Hamming chart in Measure)
- `section:` lab | survey — accepted for compatibility and ignored: every try block lands in the Lab
Unknown keys are rejected by the loader, so use only these.

## Head-less patterns and pattern blanks
A §4.6 pattern with no `head` line starts with the default head (at (0, 0),
facing North, state 1): the format cannot express a world with no heads, so
a halted world's export re-imports with that one head and all its cells. A
pattern's `.`/`a` cells are transparent — they never erase an earlier
layer's cells; a drawn-cells or random-region layer can (symbol 0 erases).

## `head:` semantics
`head:` is authoritative: the world starts with exactly that one head.
When a preset's pattern text carries its own head markers (fibonacci /
rl-simulator / replicator), the runner re-formats each pattern component
without its head lines before applying the override, so the pattern's
cells survive and its head does not. A seeded random head population
(the SIR presets' `randomHeads` component) is removed outright, for the
same reason.
