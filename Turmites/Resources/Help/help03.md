---
chapter: 3
title: Running a machine
---

## The transport bar

The transport bar floats in a capsule just above the bottom of the canvas. It adapts to the window: a wide window shows every control, a narrower one gives up the jump button, the slider's end labels, and the measured-rate readout, and at its narrowest only the core controls and the step counter remain. Whatever the width, a stop control is in place for a jump or a search — greyed out while there is nothing to stop — so nothing headless can ever be left running with no way to end it.

## The core controls

- **Reset** (⏮) returns the machine to step 0 and its initial condition. It is never disabled.
- **Step back** (⏪) rewinds by the step multiplier; hold it to repeat. It waits while the machine runs, and while a jump or a search is under way. What stepping back can and cannot do is explained below.
- **Run/Pause** (▶/⏸, or the Space bar) starts and stops the run. It is disabled once the machine has halted — when no live heads remain — and while a jump or a search is under way: stop that first. Only one thing ever drives the machine at a time.
- **Step forward** (⏩) advances by the step multiplier; hold it to repeat. It is disabled while running, while a jump or a search is under way, and once the machine has halted. At ×10,000 and above a press runs like a short jump — the Jump button becomes **Cancel** until it lands. Below that, holding the button never queues more than one press at a time.
- The **step multiplier** menu sets how far each press of ⏪ or ⏩ travels: ×1 up to ×100,000, in powers of ten.

## Speed

The slider chooses a target rate in whole decades, from 1 step per second to 10⁸ — it snaps to the detents, with no rates in between. Ticking **Max** removes the throttle entirely, so the machine runs as fast as the engine allows; the slider dims while Max is ticked but stays live — clicking a detent adopts that rate and unticks Max. In a wide window, a readout beside the slider shows the *measured* rate, which can fall short of the target when a rule is expensive. While paused, it shows the target after an @ sign, or reads *paused* at Max. During a jump or a search it shows that operation's own rate, prefixed *jump* or *search*. The step counter at the far end always shows the current step.

## Jumping to a step

Type a step number into the field marked *Step…* and press Return (or the **Jump** button in a wide window). Commas and spaces are ignored. The jump runs headless at full speed, and when it arrives the view fits the pattern as it stands at the destination. A long jump can be cancelled — the button becomes **Cancel** while it runs, and the Simulation menu's **Cancel Jump** (⌘.) does the same in any layout. Starting a jump while a search is under way stops the search first. Forward jumps can reach any step; backward jumps depend on history, as described below.

## Running to the next event

The flag button runs the machine headless at Max until a detector reports something — a highway, a symmetry, a halt — and pauses there. It needs detectors, which you can switch on in the Measure tab (or a running comparison, whose twin's events also count); while a search is under way the button becomes a stop control that cancels it, as does **Stop Run to Event** (⌘.) in the Simulation menu. Only an event raised during the search ends it — events already waiting in the log from before do not. Remember that detectors detect rather than prove: an event marks the step where a behaviour was noticed, in this run, from this initial condition. If nothing fires within the search budget of 2³⁰ steps, the run pauses where the search stopped and an alert says so; a search stopped by the memory policy or by a halt is explained by that event instead.

## Stepping backward

Whether you can step back depends on the rule. Some rules are *reversible*: every step can be undone exactly, so ⏪ walks the machine back algebraically, all the way to step 0, with no stored history at all. Other rules cannot be inverted, so the app records recent steps in a bounded history ring — you can step back through whatever the ring holds, and no further.

The app tells you which case applies. Hover over ⏪ and its help text names the regime: reversible all the way to zero, or the ring and how many steps it currently holds. A backward jump that reaches past the ring rewinds as far as the history allows, then explains itself in an alert; because these machines are deterministic, Reset (⏮) followed by a forward jump reaches any exact earlier step. During a comparison, stepping back is unavailable — the lockstep twins cannot rewind — and a backward jump raises an alert instead: end the comparison to travel back.

Langton's ant runs a reversible rule, so it rewinds freely from any depth — jump it deep with the button below, then hold ⏪ and watch it retrace.

```try
label: Jump Langton's ant to step 11,200
preset: langton-rl
step: 11200
```
