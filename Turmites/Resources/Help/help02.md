---
chapter: 2
title: The canvas
---

## Moving around

The canvas is the largest part of the Lab, and it is meant to be handled directly. A two-finger scroll pans, and so does a click-drag. Pinching zooms at the cursor, as does scrolling with ⌥ or ⌘ held down. Zoom runs a long way in both directions — from 1/1024 of a pixel per cell, where an entire long run shrinks to a smudge, up to 128 pixels per cell, where a single cell fills much of the window.

Two toolbar controls take the camera somewhere for you. **Fit** frames the pattern as it stands — every region holding ink. When nothing is inked yet it frames the track's bounding box instead, never closer than the default zoom: a fresh world's track is its single start cell, so a new or reset experiment shows that cell at the default zoom rather than filling the window with it. The View tab's *Fit track* button frames the whole track — every visited cell, inked or not — and fills the window with it; only while there is nothing to fit yet (no ink, or no step taken) does it, too, stop at the default zoom. The default zoom is 16 pixels per cell and can be changed in Settings. The **follow** toggle (the scope icon) keeps the head in view as it runs; in a world with many heads it follows the centre of all the live ones. Follow is a gentle spring rather than a rigid lock: the head can drift within the central zone of the view before the camera glides after it. Any pan releases follow, and so does a zoom that carries the view away from the followed head — so you can zoom in on the head without losing it, and zoom out toward a distant region without the camera snapping back.

## View modes

The **View** picker in the toolbar chooses how cells are drawn. *Symbols* paints each cell in the colour of the symbol it currently holds. *Track* shows where the machine has been, whatever is written there now.

*Truchet* appears in the picker only for rules written purely with L and R turns. It replaces each cell with a quarter-arc tile, so the ant's trail reads as continuous curves rather than coloured squares. The arcs are drawn only at 4 pixels per cell or closer; zoomed further out, the canvas quietly shows Symbols instead, and a small capsule at the top of the canvas explains why. The capsule is a hint, not an error — zoom in and the arcs appear.  If a rule change removes Truchet support while it is selected, the view returns to Symbols on its own. Truchet distinguishes *visited* cells (drawn in ink) from *unvisited* ones (drawn in the faint grid grey) — so cells placed with the pencil, or present in the initial condition, stroke faintly until a head actually visits them. Symbols view colours them at full strength either way; the difference is deliberate, not a lost edit.

```try
label: See Langton's ant as Truchet arcs
preset: langton-rl
step: 11200
view: truchet
```

*Difference* appears only while a comparison is running, and shows where the two lockstep runs disagree. Ending the comparison returns the view to Symbols.

## Symbol colours

In the Lab inspector, choose **View > Palette**. Paper, Terminal, Langton, Turk and Spectral supply colours automatically. To pick out one symbol, choose **Symbol colours…**, click its colour well or enter six sRGB hex digits, such as `#0072B2`. The `a` row sets the blank cell and canvas background. For a long list, type the symbol exactly as the rule table shows it and click **Go**.

Try the rule RRLL at step 16,464. Set `d` to `#00865A` and switch from Paper to Terminal. The twelve green cells keep their colour while the other symbols take the new palette. **Reset** returns one row to automatic and **Reset All** returns every row. You can deliberately group several symbols by giving them the same colour, even if the editor flags a clash.

The canvas previews your changes. The sheet shows a snapshot of a small pattern or a sample of the palette. **Done** saves the changes as one undoable edit. **Cancel** discards them. Neither changes the simulation. Your choices stay with the experiment through Reset, drawing and saving. Applying a shorter rule retains only colours for symbols still in the alphabet. Undoing that rule change restores the others.

At overview scale, zoom in to see individual colours. Track-only cells, Truchet arcs, heads and overlays use their own colours. PNG exports always use symbol colours.

## Overlays

- While paused in Truchet view with the contour option on, the *principal contour* is traced as a red-orange line over the arcs. A jump recomputes it at the destination step.
- The *trail age* overlay (View tab) tints visited cells by how recently a head was there — fresh visits glow magenta and fade as they age. It shows in every view mode at fine zoom (the zoomed-out overview level does not carry it). Ages record from the moment you switch it on, stepping back restarts them, and the per-cell age plane it allocates is freed the moment you switch it off.
- The *window probe* outline — turned on from the Measure tab's probe section or the View tab — draws a blue rectangle with a small centre cross around the exact window the last census counted. It never shrinks below a small visible box, however far out you zoom.
- On first launch, a banner at the top of the canvas offers the guided tour. Either of its buttons dismisses it for good.

## The pencil

The **pencil** toggle in the toolbar arms drawing. Drawing happens only while the simulation is paused — while it runs, clicks fall through to panning as usual.

At step 0, a click cycles the clicked cell to its next symbol, and a drag paints a straight line of that symbol. When you release, the stroke is folded into the experiment's initial condition: reset reproduces it, a saved file carries it, and each stroke is a single undoable edit.

At any later step, a pencil press raises the *Draw on this pattern?* dialog instead. The pencil edits initial conditions, so drawing here means adopting the current pattern as a new starting point: adopting re-applies the rule to the pattern and returns to step 0, and reset then restarts from the adopted pattern rather than the original one. A world holding more than 4,000,000 written cells is too large to adopt — an alert says so and suggests restarting with the new rule instead.
