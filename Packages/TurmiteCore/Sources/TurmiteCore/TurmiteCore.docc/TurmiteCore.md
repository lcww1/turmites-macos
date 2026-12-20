# ``TurmiteCore``

The Turmites simulation engine: two-dimensional Turing machines (Langton's vants, rule-string ants, multi-state turmites with halt, spawn and the agreement rule) on an unbounded plane or a torus, with exact detectors, measures, time reversal, checkpoints and the survey runner — and no UI.

## Overview

Build a ``Simulator`` from a ``MachineRule`` (parsed through ``RuleText``, ``RuleStringCodec`` or ``RuleTableCodec``) and an ``InitialCondition``, then step it. The app drives the engine through ``SimulationController``, an actor whose pull-snapshot contract (``SimTick``, `pullSnapshot(since:)`, ``WorldMirror``) lets a consumer accumulate world deltas at its own pace without ever losing a tile or an event. Detectors (``DetectorOptions``, ``DetectorReadout``) report highways, bounded cycles and exact-step symmetries as ``SimulationEvent`` values; ``TwinRun`` runs a perturbed copy in lockstep; ``SurveyRunner`` classifies whole rule families under a budget; ``Simulator/writeCheckpoint(to:)`` persists a world for resumable headless hunts.

Conventions the engine pins — the coordinate system (+y is North), the turn encoding, the rule-text formats and the update semantics — are the specification's, not any one paper's; see the project's SPEC.md and QUESTIONS.md for the pinned readings.

Build this documentation with Xcode's Product › Build Documentation, or `xcodebuild docbuild -scheme Turmites -destination 'platform=macOS'`.

## Topics

### Rules

- ``MachineRule``
- ``RuleEntry``
- ``RuleText``
- ``RuleStringCodec``
- ``RuleTableCodec``
- ``AntNumber``

### Worlds

- ``Simulator``
- ``InitialCondition``
- ``InitialComponent``
- ``Topology``
- ``Head``
- ``CellCoord``
- ``CellRect``

### Driving a simulation

- ``SimulationController``
- ``TransportMode``
- ``SimTick``
- ``SimSnapshot``
- ``WorldMirror``
- ``SimulationEvent``

### Detectors and measures

- ``DetectorOptions``
- ``DetectorReadout``
- ``SymmetryKind``
- ``GrowthSample``
- ``BlockEntropyReadout``
- ``BoxDimensionReadout``
- ``WindowCensus``
- ``TwinRun``

### Documents and surveys

- ``ExperimentDocument``
- ``LogNote``
- ``PatternCodec``
- ``SurveyScope``
- ``SurveyBudget``
- ``SurveyRunner``
- ``SurveyRow``
