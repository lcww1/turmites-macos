---
chapter: 10
title: Credits, licences, and privacy
---

## Privacy

**Turmites privacy policy** · Liam Welsh · 20 December 2026

Turmites and its Quick Look extensions work on your Mac. They send no personal data, files or usage information to the developer or third parties. There is no account, advertising, tracking, analytics service or remote simulation. You can use every experiment offline.

**What stays on your Mac.** Settings and a local session snapshot let you pick up where you left off. The snapshot can include your experiment, notes, colours, view and lesson progress. A later successful autosave replaces the previous snapshot. Settings persist until changed or removed. Finder can display previews of your experiments. macOS may retain recent document names, thumbnails and diagnostic reports according to your system settings.

**Your choices.** Save anything you want to keep before starting a new experiment. Choose File → New Experiment and quit normally to replace the last experiment in the autosave. File → Open Recent → Clear Menu clears the app's recent document list. Delete saved files and exports in Finder when you no longer need them. Copies you put in a synced folder, backups or shared locations follow the policies of those services.

**Private support.** Email Liam Welsh at [PlateMath.support@gmail.com](mailto:PlateMath.support@gmail.com?subject=Turmites) with Turmites in the subject. The link opens your mail app. You choose what to send. Your address, message and any attachments are used to answer your enquiry and investigate problems. You can use the same address to ask about privacy or request deletion of your correspondence.

**Public support.** Opening the [online privacy policy](https://github.com/lcww1/turmites-macos/blob/main/Turmites/Resources/Help/help10.md#privacy) or [GitHub Issues](https://github.com/lcww1/turmites-macos/issues) uses your browser. GitHub handles those visits under its [privacy statement](https://docs.github.com/en/site-policy/privacy-policies/github-general-privacy-statement). Issues are public. Only share information you want others to see. Reports are used to investigate problems and may stay visible after a ticket is closed. Use GitHub's editing and removal controls for material you have posted. Never post private contact details, student work or unedited crash reports.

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

For a public report, include the app version (Turmites → About Turmites), macOS version, rule, starting conditions, step and what you expected to happen. Reproduce with a new experiment if possible. Leave out personal file paths, notes, account names and other identifying information. Only share diagnostic material after reviewing it. Optional renderer diagnostics, when explicitly enabled, write performance counters locally in Application Support.

## The app

Liam Welsh developed Turmites with AI assistance on the code, tests and teaching text. The app runs locally in Swift, with a Metal canvas and a software fallback. Its engine, rule codecs, detectors, and survey are its own; the ant numbering follows Propp's catalogue as given in Gale's book, and the step semantics follow Turk's 2025 formal model, with the deviations recorded in the Library presets' convention notes wherever a source disagrees.
