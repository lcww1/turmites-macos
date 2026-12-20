---
chapter: 5
title: Measuring and detecting
---

## The instrument panel

The Measure tab watches a run without touching it. Live statistics update as the simulation moves: step, heads (live, halted, and spawned so far), cells ever visited, the track's bounding box, and non-blank cells. A symbol histogram counts the non-blank cells holding each symbol, drawn in the palette's own colours.

## Detected, never proved

The *Record detectors & growth* toggle governs highway and cycle detection, symmetry events, and the growth series. It can be flipped mid-run, and turning it off buys a faster Max speed.

A word on honesty: the detectors report what they observe in this run, from this initial condition — they detect, they never prove. When a head's pose repeats with a steady drift, the readout announces a highway with its period and drift; a repeat with no drift reads as a bounded cycle. Detection runs per head for up to 16 live heads, each on its own labelled line, so a colony can be watched building several highways at once; above 16 the detector suspends and says so. *Symmetry last confirmed* lists the most recent moments the whole track held a symmetry — mirror, diagonal, or central — each with the step at which it was last confirmed: exact at every step while the track has at most 4,096 cells and while a symmetry carries on from one step to the next; on larger tracks confirmations are spaced out, so a symmetry may have begun earlier than the step shown. On a torus the symmetry axes follow the track's own extent around the seam, not the grid's edges.

```try
label: Watch Langton's ant earn a highway line
preset: langton-rl
step: 12000
inspector: measure
```

## Growth over time

The growth charts plot cells visited (blue) and bounding-box area (orange) against step, with head distance from origin (purple) below; runs with several heads also gain live-head and heads-by-state charts. One *Log–log axes* toggle transforms every chart — the view in which power-law growth straightens into a line — and long series are downsampled to stay light.

## Estimates and the digest

Block entropy (S₁ and S₂ₓ₂, in bits per cell) and a box-dimension estimate D summarise the finite pattern: D near 1 reads as a line — a highway — and D near 2 as plane-filling growth (Wolfram 1983). These measures walk the whole world, so they refresh only while paused; a *Compute measures* button appears when paused values are missing. The state digest folds step, heads, and cells into one string; step back and forward again: an identical digest confirms the round trip.

## The window probe

The probe is a small census. Pick a centre — the origin, the head, or a custom cell — and a radius, and it counts every symbol, blank included, in the (2r+1) × (2r+1) window. A stacked bar shows each symbol's share in its canvas colour, with a dashed mark at an even split, and rows beneath give exact counts. The census is cheap, so unlike the entropy estimates it refreshes while running; a toggle outlines the measured window on the canvas. Radius 10 gives the 21 × 21 window of Propp's statistical anomaly deep in an ant's chaos (Gale 1998) — the footer lists the counts and points to Ant 5's 150-million-step landmark.

## A perturbed twin

*Compare with perturbed copy…* opens a sheet that restarts the experiment twice in lockstep: once as it is, and once with cells of your choosing flipped in the copy's initial condition. Two one-click starts — flip one cell next to the start, or load the eight-vant colony and flip one — make Langton's sensitivity observation quantitative (Langton 1986); a list composes any set of flips. While it runs, the Hamming distance H updates live with its own chart, and the canvas gains a Difference view highlighting every disagreeing cell: the perturbation's light cone (Wolfram 1983). Step-back is unavailable during a comparison; if the twin halts, the comparison freezes. *End comparison* returns you to a single world.

## The Log tab

Events collect in the Log tab, newest first: detected highways and cycles, symmetry holds, halts, and your own notes, with twin events marked '(perturbed twin)'. Every entry's step number is a button that jumps there and fits the track: the world at the moment the event fired. A bar at the top adds a note at the current step, worth doing when you notice something the detectors cannot name; notes are saved into the experiment (File → Save…) and in the autosave, so they come back with the run, while detector events are re-detected as the run replays. *Export…* saves the log as plain text (File → Export has it too). The tab shows the newest 500 entries; the session keeps the most recent 4,096 automatic events plus your notes (new notes can be added until there are 4,096), Export writes both, and a footer says when older rows are hidden. When the list is empty because detectors are off, it says so and points you back to the Measure tab.
