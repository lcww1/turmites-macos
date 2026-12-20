---
chapter: 7
title: The Survey
---

## Surveying a rule space

The Lab studies one rule at a time. The Survey section studies a space of them: it runs every rule in a chosen scope for a fixed budget, classifies what each run did, and streams the results into a table — in the spirit of the catalogue Propp compiled for Langton's ants (Gale/Propp 1998). Each row is one rule started from one initial condition, and its classification is exactly that: an observation from that start, not a theorem about the rule.

## Scopes and caps

The **Scope** picker offers three choices. *{L,R} exhaustive* covers the plain turn strings, one member of each mirror pair — the twin traces the same run reflected, and each row records it — with a **Lengths** stepper up to length 8 and a *from* stepper for the minimum. *{L,R,F,B} exhaustive* covers the four-letter alphabet the same way, up to length 4. *Random sample* draws rules instead: a **Count** (up to 100,000), a **Seed** that makes the sample reproducible — sampling is without replacement, so no rule appears twice — caps on **States** and **Symbols**, and four constraints: *{L,R} only*, *Reversible only*, *Halt*, and *Spawn*. While a survey runs, the whole configuration bar is disabled; **Cancel** is the only action the bar offers mid-run.

## Budgets and the wall-clock valve

**Budget** gives every rule the same step allowance, from 10⁴ to 10⁸ steps. **Seconds per run** is a per-rule valve: a rule too slow to reach its budget — spawn-heavy rules especially — stops early with whatever it has measured. The Steps column then reads short of the budget, and the classification is whatever the evidence supported at that point. The Settings window seeds both values for new sessions; the bar here overrides them for each run.

## Multi-IC mode

A classification belongs to a (rule, start) pair — another start can behave differently, and one rule can admit many distinct highways. With **Multi-IC** on, each rule also runs from *m* seeded random starts beyond the blank grid (*m* from 1 to 16), and **IC seed** makes those starts reproducible. The IC column reads *blank* for the blank-grid start and an index for the others. The **Outcomes (all ICs)** column then condenses each rule's distribution across every surveyed start — for example *3 highway · 2 unresolved · 1 cycle* — and the summary line notes that each result is observed from its own initial condition.

## Reading the table

**Run Survey** (or press Return) starts the run; rows appear as rules finish, and the run keeps going while you work elsewhere in the app. Cancelling keeps the partial results, re-sorted into stable scope order — immediately usable, savable, and exportable. The table sorts by ant number by default (the number plain {L,R} strings carry; rules without one show a dash and sort last). The **Classification** column reports *halted* with its step, *bounded cycle* with its period, *highway* with period and drift, *recurrent symmetry* with kind and event count, or *unresolved*; sorting groups by kind, then by size within it. Alongside sit Steps, Track (visited cells), the growth exponent, entropy, box dimension, and **Reduces to** — the primitive rule a repetitive string replays. In the footer, the **Show** picker filters by outcome and **Filter rules…** matches the rule string, its mirror twin, or an exact ant number. Filters change only what you see, never what is saved or exported.

## Into the Lab

Double-click any row (or right-click and choose *Open in Lab at step n*) to open it in the Lab: a transient preset carries that row's exact initial condition, the run jumps to its interesting step, and the app switches sections so you can watch, measure, and rewind it like any other experiment.

## Documents and CSV

**Save Survey…** writes a `.turmitesurvey` document — scope, budget, every row, and the date — which reopens by double-click from the Finder or with **Open Survey…** (plain `.json` is accepted too; opening is refused while a run is in progress). A reopened document rebuilds each start from its saved seeds, so opening rows in the Lab still works. **Export CSV…** writes every row regardless of the current filter: rule, ant number, mirror twin, classification, period, drift, event steps, and the measured quantities.

If the survey ends early, the CSV starts with the number of completed rows and the total expected. This also applies after reopening a partial survey with a known total. Keep the survey document to reproduce the starts. A warning on opening means that some saved settings fall outside the controls’ range. The original rows still use the saved scope. A new run uses the displayed settings.
