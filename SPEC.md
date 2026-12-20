# Turmites behaviour and test guide

This is a compact guide to the numbered areas used in the source comments. See [Implementation decisions](QUESTIONS.md) for edge cases. The [Help chapters](Turmites/Resources/Help) describe the controls and file formats.

## 0–1. Platform and purpose

Turmites is an offline macOS 26+ application for experimenting with two-dimensional Turing machines. Swift 6.2 or later builds the engine. The app uses SwiftUI, AppKit, Metal and a Core Graphics fallback. The app and its extensions run in the App Sandbox.

## 2. Machine conventions

- **2.0–2.1 · Rules.** A head has a position, heading and one-based state. It reads the current cell, then acts on the table entry for that state and symbol. All heads read the same pre-step world. A proposed change takes effect only if every proposed change at that cell agrees. Rewriting the current symbol casts no vote. A halt or undefined instruction removes the head. An undefined entry also produces a diagnostic event.
- **2.2–2.3 · Ants.** The default is a north-facing head at the origin, in state 1, on blank ground. In `RL`, the first symbol turns the head right and the second turns it left. Each write advances one position in the symbol cycle. In `(B)RL` the parenthesised prefix runs once per cell before the repeated part. Plain L/R ant numbers name mirror pairs.
- **2.4 · Tables.** The equivalent of `RL` is `Rb1 La1`. A slash separates rows. A bracket suffix spawns a head. `H` halts and `--` leaves an entry undefined. Symbols 0 through 51 use lowercase then uppercase letters. Later symbols use `#` and two hexadecimal digits, up to `#ff`.
- **2.5 · Geometry.** East increases x, north increases y. North, east, south and west have values 0 through 3. Add 0, 1, 2 or 3 modulo four for forward, right, back or left. Move one cell in the new direction.
- **2.6 · Properties.** The Rule tab derives properties from the table or string. Detectors report events from one trajectory. A theorem about the plane need not apply to a torus.

## 3–4. App and engine

Learn, Lab, Library and Survey share an experiment model. [TurmiteCore](Packages/TurmiteCore) is independent of the UI.

- **4.1–4.2.** World storage uses sparse tiles on the plane and a finite grid on the torus. A symbol and a visit flag answer different questions. Erasing a mark need not erase a visit.
- **4.3.** A simulation controller owns the stepping loop. The UI consumes ticks and asks for changed tiles. The same starting recipe, seed, rule, topology, head cap and step budget determine an ordinary run. Wall-clock limits can truncate it.
- **4.4.** Reversible single-head runs can reconstruct earlier machine states. Other runs have a bounded undo history. See Q2 for the effect on visited cells.
- **4.5.** Highway, cycle and symmetry detections are observations. The Lab can also measure growth, entropy, box dimension, local counts and the Hamming distance between two runs.
- **4.6.** Initial conditions combine patterns, seeded regions, heads and explicit edits. A document retains the starting recipe after saving at a later step. A digest covers step, heads and nonblank cells. Historical visits require the checkpoint.

## 5. Drawing

**5.1** Heads show orientation and can be tinted by state. **5.2** Symbols shows current cell values. Track also distinguishes visited blanks. Truchet draws eligible turn rules as arcs. Difference highlights disagreement between twins. The software renderer supports Symbols and Track. A coarse overview summarises density or occupancy.

**5.3** Paper, Terminal, Langton, Turk and Spectral provide automatic colours. A custom colour replaces one entry with an opaque sRGB value. Index 0 sets the background. Palette edits leave the trajectory and comparison untouched. PNG exports use symbol colours. Quick Look renders a saved state or a bounded simulation.

## 6–7. Lab and files

**6.1–6.5** Apply a rule, configure the world, control time, compare measurements and adjust the view. The Log combines observations with authored notes. A pencil stroke at step zero edits the starting recipe.

**7.6–7.10** The app reads user-selected documents and stores settings and a local session snapshot. It applies memory limits to long runs. Editing undo is independent of the simulation's Step Back operation. See [Files and restoration](Turmites/Resources/Help/help08.md) for checkpoint and export limits.

## 8–9. Learn, Library and Survey

The [chapter format](Docs/learn-format.md) embeds interactive examples. The [preset catalogue](Turmites/Resources/Presets.json) contains 32 cited machines with starting positions and landmarks. **9.5** Survey enumerates word families or samples seeded rules. Results are specific to a rule and a start. Saving a partial survey keeps its known total.

## 10–12. Verification

Use Release mode for performance measurements. Run the commands in the [README](README.md) from the full checkout. The package checks for this file to distinguish the app repository from an engine-only copy.

- **11.1–11.3** compare two simulation implementations, pin coordinate conventions and verify landmark states.
- **11.4–11.7** exercise detectors, reversal, codecs and rule properties.
- **11.8–11.10** check the prime sieve, self-replication and the dragon curve.
- **11.11–11.13** cover simultaneous writes, spawning, perturbations, measurement and examples from Gale.
- **12** The CI workflow builds the app and runs engine and app logic tests. UI tests run locally on an unlocked Mac.

## 13. Sources

See [The papers](Turmites/Resources/Help/help11.md) and [third-party notices](THIRD_PARTY_NOTICES.md).
