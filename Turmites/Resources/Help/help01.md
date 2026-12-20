---
chapter: 1
title: Welcome to Turmites
---

Turmites is a macOS instrument for two-dimensional Turing machines: Langton's ant (Langton 1986), the multi-headed *vants* of the same paper, and the wider family Turk calls *turmites* (Turk 2025). Each machine is almost nothing — a head on a grid that reads the cell beneath it, writes a colour, turns, and steps forward. Run for thousands or millions of steps, these nothing-machines draw highways, spirals, perfect squares, and structures nobody predicted from the rule. The app exists so you can run them properly: quickly, exactly, and with the record-keeping that lets you trust what you saw.

## The four sections

The sidebar on the left holds four sections; selecting one fills the rest of the window.

- **Learn** (the book) is the guided course — chapters read in order, with *Try it* buttons that set up real experiments as you go.
- **Lab** (the flask) is where a single experiment lives: the canvas, the transport, and the view controls that keep a growing pattern in frame.
- **Library** (the row of books) is the collection of prepared presets. Each card shows a thumbnail, the rule, a short description, and landmark chips that jump straight to a documented step.
- **Survey** (the grid of cells) runs whole families of rules unattended, each under a step budget and a per-rule time limit, and records what each rule was observed to do from its starting condition.

## Learn, and this Help

Learn and Help do different jobs. The Learn course teaches the subject: what these machines are, why a highway is remarkable, how the classic results were found. Its chapters build on one another, and every *Try it* button drives the actual engine in the Lab — the canvas you land on is a live run, not a recording. This Help is a reference: it documents the controls one topic at a time, for the moment a specific question comes up. If the app is new to you, start with the course. Learn keeps your place — a chapter left half-read is still open at the next launch.

## Your first run

The shortest path is through the Library. Open **Library**, pick a card — Langton's ant is the classic start — and click **Open in Lab**. The preset loads at its start; choose **Play** from the Simulation menu (⌘P) and watch the track grow. The landmark chips on a card go one better: click one and the Lab opens the preset already jumped to that step, with the view fitted, so you arrive at the interesting moment rather than waiting for it. If you would rather begin from nothing, **File > New Experiment** (⌘N) gives you Langton's vant on a blank, unbounded grid, paused at step 0 and ready for your own changes.

```try
label: Load Langton's ant and set it running
preset: langton-rl
run: true
```

## Your session keeps itself

You do not need to save anything to stop for the day. The app snapshots your session every few seconds and once more when it quits, and the next launch restores it — the same experiment, the same step, the same view, the same sidebar section, even the same Learn chapter. A very deep run may be resumed part-way if re-running it to the saved step takes too long; when that happens the app says so and leaves you free to continue at your own pace. When you *do* want a keepable file, **File > Save…** writes a `.turmite` document that carries the rule, the initial condition, your notes, and the state the experiment stands in, and **File > Open…** (or a double-click in the Finder) brings it back where it was saved.
