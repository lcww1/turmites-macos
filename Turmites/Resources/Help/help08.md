---
chapter: 8
title: Files, exports, and autosave
---

## Experiment documents

An experiment lives in a `.turmite` file. **File > Save…** (⌘S) writes the experiment's name, rule, initial condition, topology, palette, and notes — the Log tab's notes with their steps included — together with the document's creation date, the step the experiment stands at, and its saved state; **File > Open…** (⌘O) brings it back where it was saved, and the notes and creation date survive the round trip. Finish any pencil stroke before saving. A running experiment is paused before it is saved, so the file holds exactly what the canvas shows; Save is unavailable while a jump or a search is in progress — cancel it (⌘.) or let it finish. The suggested file name carries the experiment, its rule, and the step. If a document cannot be written, Save says so. The Open dialog also accepts plain `.json`, so a renamed or re-exported document stays openable — the content is validated either way.

A document records where a run *is*, not only where it starts. For most worlds the file carries the saved state itself and reopens at once; for a very large world (or a file saved by an earlier version) the app instead re-runs the experiment from its start to the saved step, for up to a minute — if it stops short it says so and fills the Jump field with the saved step, so one press continues. The initial condition stays in the file either way: Reset (⏮) still restarts the experiment from its start. After reopening a saved state, step-back history and the trail-age overlay start afresh, and the detectors may announce a highway they had already found. A spawning rule's document keeps the head cap it was saved under.

Experiments using automatic colours save in format v3. Setting one or more custom symbol colours saves a v4 file. Older versions of Turmites can open a v3 copy. Choose **File > Save v3 Copy with Automatic Colours…** to share the same experiment, position and notes using just the base palette. The custom colours stay in your open experiment. To remove them instead, choose **Reset All** in the colour editor and click **Done**.

**File > New Experiment** (⌘N) returns to the first-launch world: rule RL on a blank infinite grid, paused at step 0.

## Survey documents

The Survey section has its own file type, `.turmitesurvey`, saved and opened from the buttons in its footer. A saved survey carries the scope, the budget, and every result row; reopening it rebuilds each row's exact initial condition from the saved seeds, so double-clicking a row still opens it in the Lab. Saving and CSV export include every result available at the time, whatever the table shows. The CSV marks a partial set when the expected count is known. A running survey must finish, or be cancelled, before a saved one can be opened.

## Opening from the Finder

Both file types are registered with macOS, so double-clicking a file opens it in the right place: a `.turmitesurvey` opens in Survey and a `.turmite` opens in the Lab. Open Recent checks the contents of a plain JSON file to distinguish the two. The app switches to the target section before loading, so if a file turns out to be unreadable, the explanation appears in front of you rather than behind another view.

## The Export submenu

**File > Export** offers six formats:

- *PNG of Visible Cells* — the part of the pattern currently in view, at 1 pixel per cell.
- *PNG of Full Pattern* — the whole pattern's bounding box, also at 1 pixel per cell.
- *Pattern Text* — the character-grid pattern text, the same format the World tab accepts.
- *Rule Text* — the current rule as plain text.
- *Growth Series CSV* — step, cells visited, bounding-box area, live heads, distance from origin, and heads by state.
- *Event Log Text* — the event log, worded exactly as the Log tab shows it, including your own notes.

Both PNG exports draw symbol colours whatever the current view mode, and both refuse regions over 64 megapixels. The event-log export is disabled while the log is empty, and it is honest about history: the in-app log keeps all notes and the most recent 4,096 automatic events, and the exported file states how many earlier entries were trimmed.

## Autosave and restoration

Every five seconds — and once more when you quit — the app writes a snapshot atomically to its Application Support folder: the experiment with its committed colours, the step count, the probe settings, the view options, the canvas camera (zoom and centre), the sidebar section, and the Learn chapter. Identical states are not rewritten, and no periodic snapshot is taken in the middle of a jump; quitting while a restored session is still re-running toward its saved step keeps that step, not the one the replay had reached. While the experiment is paused, the snapshot also carries its saved state, taken once and reused until the world moves again. The next launch restores the session: same experiment, same view, same chapter.

A session that was paused restores at once from its saved state. Either way the canvas comes back at the zoom and position you had (a file opened from disk is fitted to its pattern instead). A session that was running when it was last saved (or a world too large for the file) restores by re-running the experiment, because a deterministic world at step *N* is nothing more than the outcome of *N* steps from the start. Most sessions replay in moments, but a deep position in an expensive rule can take longer, so the replay runs under a fifteen-second budget. If time runs out, the replay stops where it is, the pattern is fitted, and an alert names the step the session resumed from. You can press play or jump to the saved step. A replay reconstructs visits on the forward path only. Extra cells visited before an algebraic rewind survive only in a saved checkpoint.

## The memory policy

A rule that grows without bound will eventually fill memory, and the app plans for that. In Settings, the Memory section sets two thresholds: at the soft one (2 GB by default) the run pauses once with a warning — you can resume it and run on; at the hard cap (4 GB by default) it pauses again, and re-pauses any further resume. It never crashes — the experiment stays intact, and you choose what happens next. Threshold changes apply when a run restarts.
