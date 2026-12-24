# Skiagrafia Engine Protocol v1

The native app starts a **local executable** and exchanges one JSON object per
line over standard input and standard output. Standard error is diagnostic-only
and is never parsed as a protocol message. The helper never opens a network
listener.

Every request has a UUID `id`, and every operation request finishes with
exactly one terminal event: `completed`, `cancelled`, or `failed`.

## Requests

All requests use this envelope:

```json
{
  "version": "1",
  "id": "16B4686A-08D3-4C11-8EE0-E31BEEA10C93",
  "method": "scan",
  "params": {}
}
```

`sourceURL`, `outputDirectory`, and every URL returned by the helper are local
`file:` URLs. Other URL schemes are invalid.

### `setupStatus`

Performs a read-only local preflight before processing. It may inspect the
helper's Python runtime, the selected segmentation backend, and the configured
local legacy source, but it must not download models, mutate preferences, or
start the ML pipeline. It returns `completed` with a `setupStatus` object.

```json
{
  "version": "1",
  "id": "1EE043D5-FAF5-4A17-9030-B296F4257232",
  "method": "setupStatus",
  "params": {}
}
```

### `templates`

Reports the batch templates saved in the local Python application, read from
its conventional `~/.config/skiagrafia/templates` directory. Read-only, like
`setupStatus`: it lists what is on disk and never writes, edits, or deletes a
template. An unreadable template is skipped rather than hiding the rest, and an
absent core yields an empty list.

```json
{
  "version": "1",
  "id": "AAAA1111-2222-3333-4444-555566667777",
  "method": "templates",
  "params": {}
}
```

The terminal event carries a `templates` array:

```json
{
  "id": "apple-run",
  "name": "Apple run",
  "createdAt": "2026-02-14T10:00:00+02:00",
  "sourceImage": "product.png",
  "confirmedLabels": ["Apple computer", "logo"],
  "selectionRequest": "Only the leftmost machine.",
  "outputMode": "vector",
  "processingOptions": {"qualityProfile": "detailed", "speckle": 6},
  "guideName": "Apple — The First 50 Years",
  "unsupported": [
    {"setting": "confirmedChildren", "reason": "This app confirms parent labels only."}
  ]
}
```

A template records more than this protocol carries, so `unsupported` names
every setting it asks for that cannot be applied, with the reason. Only
settings the template actually carries are listed, so it says what would be
lost for that template rather than every gap in general. A template that is
adopted without its `unsupported` list being shown has been applied in part,
silently, which this protocol treats as worse than not offering it at all.

`vtracer_quality` does not appear: it is the Python batch wizard's vocabulary
for `quality_profile`, and is translated (`draft` to `fast`, `maximum` to
`detailed`) into `processingOptions.qualityProfile` before it is reported.

### `scan`

Performs semantic interrogation only. Its candidates are review suggestions,
not masks or implied confirmed labels.

```json
{
  "version": "1",
  "id": "16B4686A-08D3-4C11-8EE0-E31BEEA10C93",
  "method": "scan",
  "params": {
    "sourceURL": "file:///path/to/image.png",
    "confirmedLabels": ["monitor"],
    "selectionRequest": "Only the leftmost monitor; exclude captions.",
    "knowledgePackURL": "file:///path/to/skiagrafia_guide.toml"
  }
}
```

`presetID` is optional and names a Domain Guide the local core ships. It is
mutually exclusive with `knowledgePackURL`: both supply a vocabulary, so a
request carrying both is rejected rather than resolved by precedence. The
helper does not interpret the identifier; the core owns the list of presets it
ships and rejects any other.

`knowledgePackURL` is optional. It must be the conventional
`skiagrafia_guide.toml` sitting in the same directory as `sourceURL`; the
helper validates both before any local ML work. It supplies canonical names,
aliases, and known parts to the local interrogator. It is a vocabulary, not a
confirmation: the native review step remains authoritative.

`selectionRequest` is optional bounded human semantic intent. It may guide the
local interrogator's suggestions, but it is not a confirmed label, a geometry
prompt, or a source of masks. The native review step remains authoritative.

### `process`

Runs the existing local single-image pipeline for the user-confirmed labels.
The app supplies a unique local output directory for that run. The engine
returns only actual generated mask and export paths; it must never invent
layers when segmentation did not produce them. Every returned mask, alpha,
SVG, and TIFF path must be a real file contained by `outputDirectory`.

`manualDetections` is optional. Each entry is a user-drawn, normalized source
rectangle and its label must also appear in `confirmedLabels`. The helper
validates the rectangle before converting it to exact source pixels and passes
it to the existing SAM manual-box pathway; it is never merely a canvas
annotation or a fabricated mask.

```json
{
  "version": "1",
  "id": "A6BA95F5-74F2-46F8-9A2D-4652627FF9F5",
  "method": "process",
  "params": {
    "sourceURL": "file:///path/to/image.png",
    "confirmedLabels": ["monitor"],
    "selectionRequest": "Only the leftmost monitor; exclude captions.",
    "manualDetections": [
      {
        "id": "A6C590A5-3ABF-4CFE-92B6-C4FBECF81595",
        "label": "monitor",
        "boundingBox": {"x": 0.1, "y": 0.2, "width": 0.5, "height": 0.4}
      }
    ],
    "knowledgePackURL": "file:///path/to/skiagrafia_guide.toml",
    "outputMode": "vector+bitmap",
    "processingOptions": {"qualityProfile": "detailed", "speckle": 6},
    "outputDirectory": "file:///path/to/Skiagrafia/Exports/image-A6BA95F5"
  }
}
```

`knowledgePackURL` follows the same rule as in `scan` and is passed to the
existing local orchestrator, which the batch path has always done.

`presetID` is accepted here on the same terms as in `scan`, and is frozen by
`batchStart` the same way.

`processingOptions` is optional and carries per-run pipeline settings. Every
one of them already reaches the pipeline through the local core's
`preferences.json`, which the helper never edits, so an absent or `null`
setting keeps meaning "use whatever that file says" and a request that chooses
nothing behaves exactly as before. An unknown setting is rejected rather than
ignored.

| setting | accepted values |
|---|---|
| `qualityProfile` | `fast`, `balanced`, `detailed` |
| `interrogationProfile` | `fast`, `balanced`, `deep` |
| `preservePathDetail` | boolean |
| `discoverParts` | boolean |
| `cornerThreshold` | whole number, 30–90 |
| `speckle` | whole number, 2–20 |
| `lengthThreshold` | number, 2.0–8.0 |
| `boxThreshold` | number, 0.01–1.0 |
| `textThreshold` | number, 0.01–1.0 |
| `fallbackMode` | `adaptive_auto`, `always_enrich`, `moondream_only` |
| `enableTiledFallback` | boolean |

The profile values are the ones the core's own preferences window offers, and
the numeric ranges are the ones `core.batch_template.BatchTemplate` documents
for the same fields. `scan` accepts the same object; only the semantic settings
affect it.

`outputMode` is optional and is one of `vector+bitmap`, `vector`, or `bitmap`;
it defaults to `vector+bitmap`. The core accepts it per run and keeps no
preference for it, so the choice travels with the request. `vector` skips the
per-layer matte and TIFF work; the all-objects sidecar is still written.

### `batchStart`

Starts a durable, local-only batch run. The native app enumerates and reviews
the folder before sending the exact `sourceURLs`; every source must be a
supported local image contained by `inputDirectoryURL`. `confirmedLabels` are
mandatory human choices. The helper copies those sources into
`outputDirectory/.engine-input`, persists `native-batch-state.json`, and runs
each job sequentially through the real local pipeline. It never scans an
unreviewed folder path itself or fabricates a successful job.

```json
{
  "version": "1",
  "id": "BD821517-2B4A-4ED9-B537-E6E75FEA3867",
  "method": "batchStart",
  "params": {
    "inputDirectoryURL": "file:///path/to/reviewed-images",
    "sourceURLs": [
      "file:///path/to/reviewed-images/product-a.png",
      "file:///path/to/reviewed-images/product-b.png"
    ],
    "confirmedLabels": ["product"],
    "selectionRequest": "Select the largest product only; exclude signage.",
    "knowledgePackURL": "file:///path/to/reviewed-images/skiagrafia_guide.toml",
    "outputMode": "vector+bitmap",
    "processingOptions": {"qualityProfile": "balanced"},
    "triageDecisions": [
      {
        "sourceURL": "file:///path/to/reviewed-images/product-b.png",
        "excludedLabels": [],
        "selectionPolicies": [
          {"label": "product", "selection": "largest"}
        ]
      }
    ],
    "outputDirectory": "file:///path/to/Skiagrafia/Batch/batch-BD821517"
  }
}
```

`outputDirectory` must be a new local directory outside the input directory.
The helper reports a typed `batchStatus` at start and throughout progress. A
failed input is recorded as failed while later inputs continue to run.

For batch processing, `selectionRequest` is persisted in the native batch
state before work begins. It may guide semantic interpretation, while explicit
global labels and per-image Triage decisions remain the approval boundary.

`knowledgePackURL` is optional. When supplied it must be the conventional
local `skiagrafia_guide.toml` file inside `inputDirectoryURL`. Before any ML
work begins, the helper copies it to `.engine-guide/` under `outputDirectory`;
resumes validate and use only that staged snapshot, never a mutable external
guide path.

`outputMode` follows the same rule as in `process` and is frozen into
`native-batch-state.json` before any work begins, so a resumed batch cannot
change what a half-finished run produces. `presetID` and `processingOptions`
are frozen the same way, so a resume cannot swap the vocabulary or finish a run
at a different quality than it started.

`triageDecisions` is optional and represents explicit human review for an
already-selected source. Each `sourceURL` must be one of `sourceURLs`, and
every `excludedLabels` value must already be in `confirmedLabels`. The helper
removes only those labels for that source; it never treats a scan proposal as
an exclusion. If a curator excludes every confirmed label for an image, that
job is recorded as `skipped`, produces no masks or exports, and is terminal.

A triage decision can also include `selectionPolicies` for included labels.
Its `selection` is one of `all`, `leftmost`, `rightmost`, `largest`, or
`smallest`. The helper passes that policy to the existing Python orchestrator,
which first detects genuine instances and then keeps the requested real
instance; a policy cannot reference an excluded or unconfirmed label.

### `batchResume`

Resumes pending work in a prior native batch directory. The helper reloads and
validates the persisted state, including that each staged image remains inside
the batch staging directory. A job left `running` by cancellation is reset to
pending. A job marked complete is retained only if its real local output files
still exist inside its job directory; otherwise it is queued again. Failed jobs
remain visible as failed rather than being reported as successful.

```json
{
  "version": "1",
  "id": "249C43CC-C90E-478D-AEDE-5BE4F7C59A51",
  "method": "batchResume",
  "params": {
    "outputDirectory": "file:///path/to/Skiagrafia/Batch/batch-BD821517"
  }
}
```

### `batchRetry`

Retries only jobs that are currently recorded as `failed` in a native batch
manifest. The caller sends explicit IDs, so completed images and jobs that are
already pending cannot be re-run by accident. Duplicate identifiers are
rejected rather than de-duplicated. The helper resets only those failed
entries to pending, persists the change, and then processes them with the
same real local pipeline; a retried job drops the warnings of the attempt
that failed, along with its outputs.

```json
{
  "version": "1",
  "id": "E42655C3-51D7-4F74-B9B5-A007D1014B07",
  "method": "batchRetry",
  "params": {
    "outputDirectory": "file:///path/to/Skiagrafia/Batch/batch-BD821517",
    "jobIDs": ["image-0002-a3bf7ea004e1"]
  }
}
```

### `cancel`

Send this as a second JSON line on the stdin of an active `scan`, `process`,
`batchStart`, `batchResume`, or `batchRetry` helper. `id` identifies this cancellation request; `params.requestID` identifies
the operation to stop. An ACCEPTED cancellation receives its own `started`
and terminal acknowledgement, and the active operation receives the terminal
`cancelled` event. A cancellation rejected for an unsupported version or a
`requestID` that does not match the active operation receives a `failed`
event with no preceding `started`, so a client pairing the two must tolerate
an unmatched terminal for its own cancel id.

```json
{
  "version": "1",
  "id": "0BC438ED-76BB-4EA2-92D3-CDA84A8B1DFE",
  "method": "cancel",
  "params": {
    "requestID": "A6BA95F5-74F2-46F8-9A2D-4652627FF9F5"
  }
}
```

Cancellation is cooperative: the adapter stops at the next safe pipeline
boundary, releases its pipeline cache, and reports `cancelled`. The native app
may subsequently start a new isolated helper process.

Closing the helper's stdin before the operation has ended is also a
cancellation: it means the application is gone. An unfinished batch image
returns to `pending` and the batch can be resumed. On `SIGTERM` the helper
stops the local core's managed `llama-server`, if it started one, and exits.

## Events

```json
{
  "version": "1",
  "id": "A6BA95F5-74F2-46F8-9A2D-4652627FF9F5",
  "kind": "progress",
  "message": "Object masks",
  "fractionCompleted": 0.44,
  "candidates": [],
  "layers": []
}
```

`kind` is one of:

- `started`, `progress`, `candidates`, `layers`, `warning`
- terminal: `completed`, `cancelled`, `failed`

`fractionCompleted` is optional and, when present, is in `0...1`. Bounding
boxes use normalized coordinates (`x`, `y`, `width`, `height`) in `0...1` with
their origin at the top-left of the source image.

`candidates` uses this shape:

```json
{
  "id": "monitor",
  "label": "monitor",
  "confidence": 0.82,
  "boundingBox": null,
  "children": ["screen", "stand"]
}
```

`children` lists the parts the local core identified as belonging to that
candidate. Like the candidate itself they are review suggestions, never
confirmed labels or masks. The field is additive in protocol v1 and defaults
to an empty list.

`layers` is emitted for real completed processing results:

```json
{
  "id": "object-001-monitor",
  "label": "monitor",
  "role": "parent",
  "parentID": null,
  "parentLabel": null,
  "confidence": 0.91,
  "source": "grounded-sam",
  "boundingBox": {"x": 0.1, "y": 0.2, "width": 0.5, "height": 0.4},
  "maskURL": "file:///path/to/object-001-monitor_mask.png",
  "alphaURL": "file:///path/to/source_layer-001-monitor.tiff"
}
```

`maskURL` is a full-source-size transparent PNG. Its alpha channel is the
actual 8-bit pipeline mask, so the native canvas can tint it without changing
mask pixels or using a fabricated preview. `alphaURL` is optional when the
selected engine output mode has no alpha export.

Processing completion also carries typed output metadata:

```json
{
  "outputDirectory": "file:///path/to/Skiagrafia/Exports/image-A6BA95F5",
  "svgURL": "file:///path/to/image.svg",
  "tiffURLs": ["file:///path/to/image_layer-001-monitor.tiff"],
  "allObjectsTIFFURL": "file:///path/to/image_all-objects.tiff"
}
```

`allObjectsTIFFURL` names the whole-subject composite the pipeline writes. It
is also present in `tiffURLs`; naming it separately is what lets the app tell
it apart from a per-layer export instead of inferring it from a filename. It
is additive in protocol v1 and may be absent.

### `batchStatus` payload

Batch events include a durable summary. `outputs` is present only for a job
whose SVG/TIFF paths were actually produced and validated inside that job's
local output directory.

```json
{
  "batchID": "batch-21e20d36a4a1",
  "outputDirectory": "file:///path/to/Skiagrafia/Batch/batch-BD821517",
  "total": 2,
  "completed": 1,
  "failed": 0,
  "remaining": 1,
  "jobs": [
    {
      "id": "image-0001-7db2c9d5a86c",
      "sourceURL": "file:///path/to/reviewed-images/product-a.png",
      "status": "complete",
      "message": "Completed with 3 real layers",
      "layerCount": 3,
      "warnings": ["Empty or tiny mask for 'button' (x10)"],
      "outputs": {
        "outputDirectory": "file:///path/to/Skiagrafia/Batch/batch-BD821517/jobs/image-0001-7db2c9d5a86c",
        "svgURL": "file:///path/to/Skiagrafia/Batch/batch-BD821517/jobs/image-0001-7db2c9d5a86c/product-a.svg",
        "tiffURLs": ["file:///path/to/Skiagrafia/Batch/batch-BD821517/jobs/image-0001-7db2c9d5a86c/product-a_object-001-monitor.tiff"]
      }
    }
  ]
}
```

Job `status` is one of `pending`, `running`, `complete`, `failed`, or
`skipped`. A skipped job is an explicit per-image human triage decision; it
has no output metadata and is not retried automatically.

`warnings` lists what the pipeline could not do on that image -- a check it
skipped, proposals it excluded, a ceiling it reached. The local core collapses
identical messages to one line carrying a count, so a job that rejected ten
masks contributes one sentence rather than ten. The field is additive in
protocol v1 and defaults to an empty list.

Each one is also emitted as a `warning` event as the job finishes, with the
image name prefixed, because a bare "Could not locate 'computer'" identifies
nothing in a run of hundreds. They are attached to the attempt that produced
them: a job queued again by `batchResume`, or reset by `batchRetry`, drops the
warnings of its previous attempt along with its outputs.

The Swift client ignores acknowledgement events whose `id` belongs to its
internal `cancel` request, while still requiring a terminal event for the
original operation.

### `setupStatus` payload

The terminal event for `setupStatus` contains this typed, read-only payload:

```json
{
  "isReady": false,
  "legacySourceURL": "file:///path/to/local/skiagrafia",
  "pythonVersion": "3.12.11",
  "configuredSegmentationBackend": "mlx-sam3",
  "effectiveSegmentationBackend": "mlx-sam3",
  "components": [
    {
      "id": "helper",
      "title": "Development helper",
      "state": "ready",
      "detail": "Bundled development JSON-Lines adapter is running.",
      "remediation": null
    },
    {
      "id": "python-runtime",
      "title": "Local Python core runtime",
      "state": "ready",
      "detail": "Python 3.13.14 at /local/runtime/python",
      "remediation": null
    },
    {
      "id": "model-library",
      "title": "Model library",
      "state": "error",
      "detail": "/local/models — missing: SAM 2.1 checkpoint",
      "remediation": "Install the asset locally, then run Check Local Engine again."
    },
    {
      "id": "mlx-sam3",
      "title": "MLX SAM 3 requirements",
      "state": "error",
      "detail": "Python: not found; source: /local/models/mlx_sam3",
      "remediation": "No SAM 2.1 fallback will be used."
    }
  ],
  "issues": [
    {
      "id": "mlx-python-version",
      "severity": "error",
      "message": "MLX SAM 3 requires Python 3.13+.",
      "remediation": "Choose SAM 2.1 or configure a Python 3.13 helper."
    }
  ]
}
```

`presets` lists the Domain Guides the local core ships, each with its `id`,
its own `title`, and the `selectionRequest` it suggests. The suggestion is a
starting point for the person to read and edit, never a confirmation made on
their behalf. It is additive in protocol v1 and may be absent or empty, which
is also the honest answer when the core cannot be imported.

`components` is additive in protocol v1. It makes the development preflight
separate the running helper, locked Python 3.13 runtime, local model library,
semantic VLM route, and (only when selected) MLX SAM 3 requirements. Each
component `state` is
The components are the development helper, the local Python core
(`legacy-source`), the Python 3.13 runtime, the model library, the semantic
VLM route, and MLX SAM 3. The MLX component is always present: when another
backend is selected it carries the state `notRequired` rather than being
omitted.

`ready`, `warning`, `error`, or `notRequired`. An unavailable helper cannot
emit `setupStatus`; in that case the native client reports the helper launch
failure directly and must not claim that any other component was checked.

`severity` is `info`, `warning`, or `error`. The native app may enable
processing only when `isReady` is `true`; it must not silently select a
different backend.

The `semantic-vlm` component is also read-only. In managed-local mode it checks
the existing `llama-server` plus the selected cached weights/projector pairs,
but does not start a model. In Ollama or externally managed llama.cpp mode it
validates that the configured endpoint is loopback-only and intentionally does
not contact it. A missing managed-local primary VLM is an error; a missing
fallback is a quality warning.

When MLX SAM 3 is selected, the development adapter checks the local core
Python 3.13 runtime and its local `mlx`/`sam3` imports. A ready MLX run returns
the worker's actual masks; a missing runtime remains an error and is never
replaced by fabricated data, an implicit SAM 2.1 run, or a non-MLX substitute
for a manually prompted geometric box.

For a manual MLX prompt, a worker may return more than one actual mask. The
adapter selects the result with the greatest mask-to-prompt IoU, using the
model score only as a tie-breaker. No returned mask intersecting the requested
box is an error, not a rectangular fallback.

SAM 3 scores a text prompt with two heads: a probability per object query, and
one presence scalar for the whole image saying whether the phrase describes
anything in it. The bundled processor multiplies them, so a low presence score
discards every query at once — on a 231-image corpus of product photographs
that returned no layer at all for 89 of them, with correct masks behind the
veto. The worker therefore keeps the presence rule as its primary gate and,
only when that gate rejects an entire image for a confirmed label, keeps the
single best-localised query instead. A label suggested by the model rather than
confirmed by the operator sets `requirePresence`, and keeps the strict rule.

This held at every quality profile except `detailed` until the core was
corrected. `requirePresence` is set only through `detect_part_instances`, and
the core used to route part labels there only when `qualityProfile` was not
`detailed`, so at `detailed` the localisation rescue applied to
model-suggested parts -- admitting "printer" on `g4cube.png` at 0.901 and
"mouse" on `imac_dal.png` at 0.946 on the corpus the rule was measured
against. `core/detection_policy.py` now routes a part there at every profile,
on the principle that a higher quality setting must not be a more permissive
one. The sentence above is true as written again.

This selection is not reimplemented here. The worker takes a `--core-directory`
alongside `--source-directory` and imports `models.sam3_grounding` from the
local core, so both applications score MLX SAM 3 identically. That is the one
piece of the core's MLX route the adapter shares; the fallback behaviour it
does not share is described in `skiagrafia_engine.py`. Its two thresholds come
from the `sam3_confidence` and `sam3_localization_confidence` preferences and
travel in the worker request as `confidence` and `localizationConfidence`.
