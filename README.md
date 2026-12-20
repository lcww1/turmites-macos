# Turmites for macOS

Explore Langton's ant and other two-dimensional Turing machines. Start with one head and two symbols, then experiment with multiple heads, branching rules and entire families of machines. Turmites runs locally and needs no account or network connection.

Turmites is a project by Liam Welsh. AI tools assisted with implementation, code review, tests and the drafting and revision of the teaching text. TurmiteCore computes the experiments locally.

## First experiment

1. Start in **Lab** with `RL` on a blank plane. Jump to step 11,200 to see the diagonal highway. Switch between **Symbols** and **Track** to see where the ant erased its own marks.
2. In **Library**, open the four-symbol ant `RRLL` at step 16,464. Choose **View → Palette → Symbol colours…**, set `d` to `#00865A` and switch from Paper to Terminal. The 12 marked cells of type `d` keep their green colour.
3. Try **Measure** to compare a run with a one-cell perturbation. The Hamming chart counts cells on which the two runs disagree.
4. **Learn** has 11 chapters with runnable examples. **Survey** compares rule families under a step and time budget. Save the survey to retain its seeds and starting conditions.

Experiments use `.turmite`. Automatic colours save in format v3. Custom colours use v4. To share with a v3 reader, choose **File → Save v3 Copy with Automatic Colours…**. Survey files use `.turmitesurvey`. See [Help](Turmites/Resources/Help/help08.md) for replay limits, PNGs and CSVs.

## Build from source

Use macOS 26 or later, Xcode 26 or later and the Swift 6.2 toolchain or newer. The project has no external Swift package dependencies. Open `Turmites.xcodeproj`, select the **Turmites** scheme and run on **My Mac**. The checked-in project is ready to use. [XcodeGen](https://github.com/yonaskolb/XcodeGen) is needed only when regenerating it from `project.yml`.

From the repository root, build a locally signed app and verify the main bundle and its two Quick Look providers.

```sh
xcodebuild -project Turmites.xcodeproj -scheme Turmites -configuration Release \
  -destination 'platform=macOS' -derivedDataPath build/dd build \
  CODE_SIGN_IDENTITY=- CODE_SIGNING_REQUIRED=NO SWIFT_TREAT_WARNINGS_AS_ERRORS=YES
Scripts/verify-bundle.sh build/dd/Build/Products/Release/Turmites.app
```

This source build uses the standard Turmites app identifier. To try it without loading or writing your existing autosave, launch with the testing flag. Quit other Turmites instances first.

```sh
open -n build/dd/Build/Products/Release/Turmites.app --args -TurmitesTestingSession YES
```

Metal draws the live canvas. Use the launch argument `-TurmitesForceSoftwareRenderer YES` to exercise the software fallback. Use Release for performance comparisons.

## Tests

Run all commands from the repository root. Use the full checkout so preset tests can read the Library and its landmarks.

```sh
(cd Packages/TurmiteCore && swift test -c release -Xswiftc -warnings-as-errors)
xcodebuild test -project Turmites.xcodeproj -scheme Turmites \
  -destination 'platform=macOS' -only-testing:TurmitesTests CODE_SIGNING_ALLOWED=NO
```

The UI tests drive windows and controls. Use an unlocked Mac with Turmites closed.

```sh
xcodebuild test -project Turmites.xcodeproj -scheme Turmites \
  -destination 'platform=macOS' -only-testing:TurmitesUITests -parallel-testing-enabled NO
```

## Explore the source

- [TurmiteCore](Packages/TurmiteCore) contains the simulator, rule codecs, measurements, detectors and survey runner.
- [Behaviour guide](SPEC.md) and [implementation decisions](QUESTIONS.md) cover the scientific conventions, saved state and test design.
- [Chapter format](Docs/learn-format.md) explains the interactive examples. [Presets.json](Turmites/Resources/Presets.json) contains the 32 Library experiments.
- [The papers](Turmites/Resources/Help/help11.md) lists the research behind the app.

For a reproducible issue, include the app build, macOS version, rule, starting conditions and step. Check experiment notes and diagnostic reports for personal information before sharing.

## Licence

Copyright © 2026 Liam Welsh. The original Turmites software and accompanying documentation use the [MIT licence](LICENSE). Keep the [third-party notices](THIRD_PARTY_NOTICES.md) with the relevant material. They cover Greg Turk's MIT-licensed work, Wikipedia examples, the OEIS test data and other sources. The app also displays these credits under **Help → Credits, licences, and privacy**.
