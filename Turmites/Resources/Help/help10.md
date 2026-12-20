---
chapter: 10
title: Credits, licences, and privacy
---

## Privacy

Turmites is fully offline by design. It has no network entitlement, so it cannot make a network connection; it collects no telemetry and no analytics; nothing you do in it ever leaves your Mac. Everything the app shows - every chapter, preset, thumbnail, and figure - ships inside the bundle, and every image in it is rendered by the app's own engine, never copied from a publication.

The only files the app reads or writes are the ones you choose through the open and save panels: experiments (.turmite), survey results (.turmitesurvey), pattern text, PNG and CSV exports, plus its own autosave in Application Support.

## Software licences

Liam Welsh licenses the original Turmites software, including TurmiteCore and both Quick Look extensions, under the MIT licence. The app bundle includes LICENSE and THIRD_PARTY_NOTICES.md under Contents/Resources. Third-party material retains its own terms.

## Turk's tables and patterns

Seven Library presets - the dragon curve, the prime sieve, the Fibonacci universal turmite, the RL-simulating universal constructor, the self-replicator, and the two SIR epidemics (one table, two seedings) - were transcribed from Greg Turk's published repository, https://github.com/gturk1/turmites, which is released under the MIT licence. Each of those presets names its source in its own citation.

## MIT License

Copyright (c) 2026 Liam Welsh

Copyright (c) 2025 gturk1

Permission is hereby granted, free of charge, to any person obtaining a copy of this software and associated documentation files (the "Software"), to deal in the Software without restriction, including without limitation the rights to use, copy, modify, merge, publish, distribute, sublicense, and/or sell copies of the Software, and to permit persons to whom the Software is furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY, FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM, OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE SOFTWARE.

## Sources and images

The next topic lists the research behind Learn. The chapters explain the results in original prose. The app draws the patterns itself. Bibliographic titles identify the published works. The authors and publishers retain their rights in the original works.

The rules for Ant 5, the square filler, the convoluted highway and the growing triangle follow examples from English Wikipedia contributors, Langton's ant, section Extension to multiple colors (https://en.wikipedia.org/wiki/Langton%27s_ant). Turmites supplies the runnable settings, descriptions and measured landmarks. The article and any adaptation of its text are under CC BY-SA 4.0 (https://creativecommons.org/licenses/by-sa/4.0/).

The engine tests credit The On-Line Encyclopedia of Integer Sequences, A255938, Arkadiusz Wesolowski (2015). The first 30 terms are reformatted for testing under CC BY-SA 4.0. See https://oeis.org/A255938.

## If something goes wrong

Turmites keeps no diary of its own and sends nothing anywhere, so a report is yours to assemble. Note the version (Turmites > About Turmites), the rule, the step, and what you did last; if a saved experiment reproduces the problem, keep the .turmite file. After a crash, macOS writes a report named Turmites-<date>.ips to ~/Library/Logs/DiagnosticReports (also listed under Crash Reports in the Console app); attach the newest one. Check reports and saved experiments for personal details before sharing them.

## The app

Liam Welsh developed Turmites with AI assistance on the code, tests and teaching text. The app runs locally in Swift, with a Metal canvas and a software fallback. Its engine, rule codecs, detectors, and survey are its own; the ant numbering follows Propp's catalogue as given in Gale's book, and the step semantics follow Turk's 2025 formal model, with the deviations recorded in the Library presets' convention notes wherever a source disagrees.
