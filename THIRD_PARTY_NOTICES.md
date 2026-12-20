# Third-party notices and data sources

The [MIT licence](LICENSE) covers the original Turmites software and accompanying documentation. The following materials have their own provenance and terms. The [in-app credits](Turmites/Resources/Help/help10.md) and [bibliography](Turmites/Resources/Help/help11.md) travel with the application.

## Greg Turk's software and examples

Seven entries in the [Library](Turmites/Resources/Presets.json) use data from [Greg Turk's turmites repository](https://github.com/gturk1/turmites). Turmites expresses the rules and starting patterns in its own formats, sets starting poses and seeds, and supplies descriptions and measurements. The linked [upstream snapshot](https://github.com/gturk1/turmites/tree/84fd649120589db5abaa8dfcc5cd3eea01cb55d3) identifies the source checked for the [MIT notice](https://github.com/gturk1/turmites/blob/84fd649120589db5abaa8dfcc5cd3eea01cb55d3/LICENSE) below.

| Preset IDs | Material |
| --- | --- |
| `turk-dragon`, `turk-sieve` | Transition tables |
| `turk-fibonacci`, `turk-rl-simulator` | Machine rules and programs from `fibonacci.txt` and `rl_simulator.txt` |
| `turk-replicator` | Constructor and starting pattern from `copy_block_no_comments.txt` |
| `turk-sir-sweep`, `turk-sir-dieout` | Shared epidemic rule with different seeded starts |

```text
MIT License

Copyright (c) 2025 gturk1

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to
deal in the Software without restriction, including without limitation the
rights to use, copy, modify, merge, publish, distribute, sublicense, and/or
sell copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in
all copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING
FROM, OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS
IN THE SOFTWARE.
```

## Rule examples from Wikipedia

English Wikipedia contributors, [Langton's ant](https://en.wikipedia.org/wiki/Langton%27s_ant), section *Extension to multiple colors*. See the [contribution history](https://en.wikipedia.org/w/index.php?title=Langton%27s_ant&action=history) and [Creative Commons Attribution-ShareAlike 4.0 International](https://creativecommons.org/licenses/by-sa/4.0/).

The four examples are `ant-5-rlr`, `square-lrrrrrllr`, `convoluted-highway` and `triangle-rrlllrlllrrr`. Turmites encodes the turn strings as runnable presets and supplies descriptions, landmark steps and simulated pictures. Some orientations differ. Any adaptation of article text remains under CC BY-SA 4.0. No Wikipedia illustrations are included.

## Sequence data used in tests

The On-Line Encyclopedia of Integer Sequences, OEIS Foundation Inc., [A255938](https://oeis.org/A255938), contributed by Arkadiusz Wesolowski (2015). [OEIS terms](https://oeis.org/wiki/The_OEIS_End-User_License_Agreement) and [CC BY-SA 4.0](https://creativecommons.org/licenses/by-sa/4.0/) apply to the numeric excerpt. [OEISGoldenTests.swift](Packages/TurmiteCore/Tests/TurmiteCoreTests/OEISGoldenTests.swift) reformats terms 0 through 29 as a Swift array. The values are unchanged. The dragon-curve test computes the fold sequence by formula and cites [A014577](https://oeis.org/A014577) for identification.

## Other sources

- The seeded generator implements SplitMix64. See [Sebastiano Vigna's public-domain reference implementation](https://prng.di.unimi.it/splitmix.c) and its accompanying permission notice.
- David Gale, [*Tracking the Automatic Ant and Other Mathematical Explorations*](https://link.springer.com/book/10.1007/978-1-4612-2192-0) (Springer, 1998), chapters 10, 13 and 18. The Cohen example encodes the starting positions of ten cells from Fig. 10.6 and the web example uses a row of five gray cells. The diagrams and trajectories are generated locally. Propp's numbering, observations and open questions are credited where discussed.
- The Langton colony experiments use explicit starting poses chosen to study symmetries in Langton (1986), Plates 10–11. Each card describes its conventions.
- The app icon comes from the engine's RRLL run at step 16,464. The course explains the cited research in original prose. Papers, scans, source illustrations and videos are excluded. Bibliographic titles identify the original works. Their copyright remains with the respective rights holders.
