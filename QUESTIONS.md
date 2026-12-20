# Implementation decisions

The Q numbers in source comments identify design choices and regression cases. This guide summarises their current effect.

| Reference | Decision |
| --- | --- |
| Q1 | Bound population growth in reference comparisons so both implementations can finish. |
| Q2 | Algebraic reversal preserves the extent of past visits. Undo records can restore visit bits and counts. A repeated machine digest alone cannot establish equal visited history. |
| Q3 | Compute the FNV-1a digest over the step, ordered heads and nonblank cells in canonical order. Test it against a sorted reference implementation. |
| Q4 | Check the RF binary counter at returns home. |
| Q5–Q6 | A halt has no write or spawn. Spawn at the parent's previous cell, taking the turn relative to its incoming heading. The new head first executes on the following step. |
| Q7–Q8 | A one-symbol alphabet is valid. The configured head limit bounds growth. Suppressed spawns are reported. |
| Q9–Q10 | Use `ant 12` for explicit decimal notation. A canonical bare binary string such as `1100` is read as binary first. Extended symbols use exactly two hex digits. |
| Q11–Q13 | The default heading fixes the orientation of figures. Memory limits can pause runs. The World tab controls starting conditions. |
| Q14–Q16 | Symmetry events keep the observed step. Drawing later in a run requires adopting the current pattern as the new start. Comparisons advance in lockstep and disable step-back and direct drawing. |
| Q17 | The measured drift period for RRLR here is 384. See the preset for the comparison with published figures. |
| Q18–Q20 | Colony presets are experiments with specified positions and headings. Small colonies can have separate highways per head. A candidate may be retracted. |
| Q21 | Only a proposed change participates in the agreement rule. The sieve tests depend on this distinction. |
| Q22–Q23 | The replicator's observed handoff interval is 7,537,601 steps. The twelve-step RL example distinguishes the initial direction and the timing of the first read. |
| Q24–Q26 | Help has a separate window. The plane halts at an unrepresentable coordinate. The torus wraps positions and applies explicit erasures after resolving imported cells. |
| Q27–Q28 | Document version 2 adds step-labelled notes. Drafts belong to the current experiment. The software renderer exposes its supported views. |
| Q29 | Version 3 adds position, digest and an optional compressed checkpoint. Version 4 adds sparse custom symbol colours. A v3 copy keeps the base palette. Neither format stores the full step-back stack. |

Some comments also retain historical regression identifiers. The test names and assertions give the expected behaviour for the corresponding cases.
