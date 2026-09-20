# Skiagrafia for macOS — Native Development Plan

## Direction

Build a native macOS application in SwiftUI while retaining the proven local
Python/ML pipeline as a bundled helper in the first release. This gives users
a genuinely native macOS experience without risking segmentation quality.

Moving ML components to Swift, Core ML, or MLX is a later, independently
validated initiative—not a prerequisite for the native application.

```text
SwiftUI + AppKit/Metal UI
        | versioned local API / progress events
        v
Bundled Python engine helper
        v
GroundingDINO · SAM · VitMatte · VTracer · Ollama/llama.cpp
```

## Target Architecture

| Existing component | Native macOS counterpart |
|---|---|
| Tkinter application shell | SwiftUI app, menu commands, Settings scene |
| Canvas and overlays | AppKit-backed `NSView` or Metal canvas for large images |
| Threads and polling | Swift Concurrency, actors, async progress streams |
| JSON preferences | `UserDefaults` and Codable settings |
| Batch SQLite state | A Swift session store or engine-owned state during migration |
| Python capability contracts | Versioned Engine API with typed DTOs |

The proposed initial deployment target is Apple Silicon Macs running macOS 14
or later. Distribution initially uses local signed/notarized builds rather
than a Mac App Store release.

## Stage 0 — Architecture and Quality Baseline

Duration: 1–2 weeks.

- Record the exact workflows that must retain functional parity:
  - Single image: import, scan, label review, manual boxes, processing,
    layers, and export.
  - Batch: import, configuration, interrogation, mandatory triage,
    processing, retry, and resume.
  - Model setup, domain guides, and preferences.
- Build a golden corpus of representative images with expected labels,
  segmentation measurements, output validity, timing, and memory baselines.
- Define a versioned local engine contract before creating feature screens.
- Confirm the shipping choice, system requirements, privacy copy, and model
  download locations.

## Stage 1 — Engine Boundary

Duration: 2–3 weeks.

- Remove all GUI assumptions from the Python pipeline entry points.
- Expose local operations: `setupStatus`, `scan`, `process`, `cancel`,
  `batchStart`, `batchResume`, and `export`.
- Use typed, versioned request, response, progress, warning, and error
  messages. Logs are never the application protocol.
- Support cooperative cancellation and safe helper restart.
- Keep models warm where possible without freezing the UI.
- Add contract tests shared by the Swift client and the Python engine.

Image access must use a controlled app workspace or security-scoped bookmarks
when the app is sandboxed, so that the helper can process user-selected files
and resumed batches safely.

## Stage 2 — Native App Foundation

Duration: 2 weeks.

- Create the SwiftUI application, source layout, unit/UI tests, structured
  logging, and local build scripts.
- Implement `AppSettings`, model-library management, onboarding, and health
  checks.
- Add native file import/export, drag and drop, recent sessions, menus,
  keyboard shortcuts, and dark appearance support.
- Produce a signed local build able to launch and observe the engine helper.

Model weights are not bundled in the application. They are downloaded on
first use to a user-controlled Application Support/model-library location,
with checksums, resumable downloads, disk-space checks, and repair tools.

## Stage 3 — Single Image Experience

Duration: 4–5 weeks.

- Build a three-column native workspace: controls, canvas, and layers.
- Support zoom, pan, fit, original/mask/alpha/vector/composite modes, manual
  bounding boxes, scan previews, overlays, layer visibility, and comparison.
- Implement label editing, thresholds, progress, clear errors, and SVG, PNG,
  TIFF, and PDF export.
- Validate each milestone against the golden corpus.

The goal is behavior parity with a better macOS experience, not a pixel copy
of the existing Tkinter interface.

## Stage 4 — Batch Workflow

Duration: 3–4 weeks.

- Build the native six-step batch workflow and a persistent progress center.
- Persist folder authorization, triage decisions, retry information, and
  resumable state.
- Display thumbnails, throughput, ETA, and actionable failure details.
- Apply back-pressure: on Apple Silicon, default to one warm ML worker per
  GPU to prevent memory contention.

## Stage 5 — Packaging and Release Hardening

Duration: 3 weeks.

- Sign the app, Python runtime, native ML libraries, and helper.
- Migrate existing preferences and model-library paths.
- Verify offline-first use, model updates, disk recovery, accessibility,
  performance across M-series Macs, and crash recovery.
- Run a local pilot with real production batches before release.

## Full Swift ML Engine — Follow-on Programme

Only begin this after the native app is stable.

- VLM HTTP transport can move to Swift with relatively low risk.
- Image transforms, output writing, and SVG/PDF generation are suitable for
  Swift/Core Graphics.
- VTracer needs a native C++ bridge or a validated replacement.
- GroundingDINO, SAM, and VitMatte require Core ML conversion or MLX Swift
  implementations plus rigorous quality, memory, and performance validation.

Do not commit to a full Swift ML rewrite until a SAM + VitMatte proof of
concept meets the golden-corpus quality and memory thresholds.

## Milestones and Estimate

With one macOS developer and one engine/ML developer, the native app using
the existing engine is expected to take approximately 14–18 calendar weeks.
A complete Swift ML engine adds an estimated 3–6+ months, depending on the
model-conversion proof of concept.

The first development milestone is a local prototype that imports an image,
starts the engine, reports scan progress, and renders labels and masks in the
native canvas. It validates the two largest early risks: signing the ML helper
and rendering performance for high-resolution images.
