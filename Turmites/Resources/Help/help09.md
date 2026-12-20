---
chapter: 9
title: Settings, shortcuts, and troubleshooting
---

## Settings

Turmites keeps its preferences in the Settings window. Every value is clamped to a sane range when it is read, so a stray entry cannot wedge the app, and the form's footer states the one rule they all share: changes apply when a run restarts.

- **Spawn cap (heads)** — Simulation section. Spawning rules stop creating new heads at this cap. The run pauses when a cap episode begins — the first suppressed spawn logs the event — and a resume continues with spawns suppressed, pausing again only at the next new episode (after a head halts or a spawn succeeds). The default is 1,048,576; the effective range is 1 to 16,777,216.

- **Speed at launch** — Transport section. The step rate the Lab starts with: Max (unthrottled, the default) or one of the decade detents from 1 to 100M steps/s. The transport slider and the Max checkbox still change the speed at any time; this only sets where it begins.

- **Default zoom (px/cell)** — Canvas section. The zoom a freshly loaded or reset experiment starts at, and the closest Fit comes when nothing is inked yet (a fresh world's track is its single start cell). The default is 16; accepted values run from 1/1024 to 128 pixels per cell, the Zoom field's own range.

- **Default budget** — Survey section. The step budget a new survey starts with, from 10⁴ to 10⁸ steps per rule (default 10⁶). The Survey section can change it for any particular run.

- **Wall-clock valve** — Survey section. A per-rule time limit in seconds (default 10), so a single slow rule cannot stall a whole survey. Also changeable per run in the Survey section.

- **Soft threshold** and **Hard cap** — Memory section. When a run's memory use crosses the soft threshold (default 2 GB), it pauses once with a warning and can be resumed; the hard cap (default 4 GB) re-pauses every resume. It never crashes.

## Keyboard shortcuts

The transport lives in the Simulation menu, so its shortcuts work from anywhere in the app:

- ⌘P — play or pause (the menu title shows which one it will do)

- ⌘] and ⌘[ — step forward and step back

- ⌘E — run to the next detector event (enabled when detectors are on, or while a comparison is active)

- ⌘R — reset to step 0

- ⇧⌘M — toggle Max speed

- ⌘0 — fit the pattern; ⇧⌘F — toggle follow mode (both in the View menu)

- ⌘N, ⌘O, ⌘S — new experiment, open, and save (File menu)

Inspector edits undo through the standard Edit menu (⌘Z). While you are shaping a draft, each change undoes on its own — the menu names it *Rule Edit*, *Head Edit*, or *World Edit*. Once you apply, the apply undoes as a whole: a single undo restores the entire applied state and restarts the run from it. Loading a document or a preset clears the undo stack.

## Troubleshooting

- **The Truchet view looks unchanged.** Arcs render only at a zoom of 4 px/cell or more; below that the canvas shows Symbols, and the View tab's caption reports your current zoom. Zoom in and the arcs appear. Two related gates: the Truchet mode is offered only for rules with an {L,R}-only rule string on an infinite world or an even-sided torus (an odd side breaks the arcs' chessboard), and the principal contour is computed only while paused — on a torus it is drawn strand by strand, breaking at each seam crossing.

- **A restored session resumed at an earlier step than it was saved at.** Restoring a session re-runs the experiment to its saved step — the rules are deterministic, so the step count is the whole state — under a 15-second budget. A deep run may not finish replaying in time; the app then resumes from wherever the replay reached and tells you which step that was. Press play to carry on from there, or jump to the saved step when you have time to let it run. Quitting before the budget runs out keeps the saved step for the next launch.

- **Step Back is greyed out.** A non-reversible rule can only step backward through recorded history, and once the run is past what that history holds, backward steps are refused rather than faked. Step-back is also unavailable during a perturbation comparison — end the comparison first.

- **A detector announced a highway, then took it back.** That is honest behaviour, not a bug. Detectors detect; they never prove. A rule can run straight for long enough to look like a highway and then turn: the announcement records what the evidence supported at the time, and the retraction records that it stopped holding. Both entries stay in the event log.

- **The Log tab is empty and the growth charts are blank.** Detectors are probably off. Turn on *Record detectors & growth* in the Measure tab; running with them off is the trade the Lab offers for a faster Max speed.
