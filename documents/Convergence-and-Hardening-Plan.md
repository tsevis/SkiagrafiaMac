# Skiagrafia for macOS — Convergence and Hardening Plan

This plan follows the audit of 2026-09-20. It covers the native app, its
JSON-Lines engine adapter, and the seam between them. It does not restate the
`Native-macOS-Development-Plan.md` direction; it corrects the drift away from
it.

## Why this plan exists

`Native-macOS-Development-Plan.md` commits to one thing: keep the proven local
Python pipeline and wrap it. The adapter has begun to fork it instead.

Three measurements frame the work. Line counts are from `wc -l`; the
preference and configuration counts are from an AST walk of the core, not an
estimate.

| Measurement | Value |
|---|---|
| Swift sources / Swift tests | 4.376 / 628 lines |
| Python adapter (`skiagrafia_engine.py` + `mlx_sam3_worker.py`) / its tests | 2.296 / 674 lines |
| `utils/preferences.DEFAULT_PREFERENCES` keys in the core | 40 |
| `core/batch_runner.BatchConfig` fields in the core | 42 |
| Fields exposed by `SettingsView` | 4 |
| Batch parameters exposed by Engine Protocol v1 | 6 |

Everything that is wrong is concentrated on the seam. Everything that is
missing is a core capability the adapter never asks for. The plan is ordered so
that the seam is safe to touch before anything is moved across it.

## Principles

1. **Delete before adding.** A phase that removes adapter code in favour of a
   core call is preferred over one that adds a native equivalent.
2. **The core is the authority.** Where the core already implements something
   (`utils/security.py`, `models/mlx_sam3.py`, `core/batch_runner.py`), the
   adapter calls it. A local re-implementation needs a written reason.
3. **Red first.** No test is written that has not been observed failing. Each
   phase below names the failure it must reproduce before the fix lands.
4. **No new mutation.** Batch state moves to frozen records returning new
   values. Existing in-place mutation is fixed where it is touched, not in a
   separate sweep.
5. **The protocol is a contract, not a description.** Where the adapter and
   `PROTOCOL.md` disagree, one of them is changed in the same commit.

## Phase 1 — Foundation

**Problem.** The project is not a git repository. There is no history for
~5.000 lines of Swift and ~3.000 lines of Python, no `.gitignore`, and a
292 MB `.build/` plus `__pycache__/` and `.DS_Store` inside the tree.

**Work.**
- `git init`; default branch `main`.
- `.gitignore`: `.build/`, `__pycache__/`, `*.pyc`, `.DS_Store`, `*.tmp`.
- One initial commit of the current working state, unmodified, so that every
  later phase is a reviewable diff against a known baseline.

**Done when.** `git status` is clean, `du -sh` of the tracked tree excludes
`.build/`, and `git log` has exactly one commit.

**Risk.** None. This phase changes no source file.

## Phase 2 — Make the engine seam survivable

This is the only phase that fixes defects capable of hanging the application.
All of it is in `Sources/SkiagrafiaMac/Engine/JSONLinesEngineClient.swift`
(225 lines), which currently has no test of any kind.

### 2.1 Drain stderr concurrently

**Defect.** The read loop consumes only `output`; `diagnostics` is read after
`waitUntilExit()`. A pipe buffer is ~64 KB. The helper runs torch,
transformers and GroundingDINO, and `Orchestrator` logs on each of its ten
steps — stderr traffic is normal operation, not an error path. When the buffer
fills, the child blocks writing, the parent blocks in `availableData`, and
neither cancellation nor process death can resolve it.

**Fix.** Drain both handles concurrently. Attach a `readabilityHandler` to
`diagnostics.fileHandleForReading` that appends into a lock-guarded buffer, or
run a dedicated thread per handle. The accumulated diagnostics are still only
consulted on a non-zero exit, as today.

**Red first.** A test helper script that writes >256 KB to stderr and then a
single terminal event to stdout. Before the fix the test must hang (assert via
a bounded expectation that fails), after it must complete.

### 2.2 Guarantee child termination

**Defect.** There is no `defer` that terminates the process, and
`EngineProcessSession.finish()` only nils its reference — it never terminates
anything and there is no `deinit`. Any throw inside the read loop (malformed
JSON, failed write) leaves an orphaned Python process holding GPU memory.

**Fix.** Immediately after `try process.run()`:

```swift
defer {
    if process.isRunning { process.terminate() }
    process.waitUntilExit()
}
```

and give `EngineProcessSession` a `terminate()` that escalates
`terminate()` → bounded wait → `kill()`, mirroring what
`MLXSAM3SubprocessBridge.clear_cache()` already does on the Python side.

**Red first.** A helper script that emits one malformed JSON line and then
sleeps. Before the fix, the child is still alive after the stream throws;
after it, it is not.

### 2.3 Make cancellation terminal

**Defect.** `sendCancellation()` writes one JSON line and stops there.
`Self.run` never awaits, so `task.cancel()` has no cooperative checkpoint to
observe. A helper that ignores or cannot reach its cancel point burns a
cooperative-pool thread permanently — and because the detached task captures
`self` strongly (`defer { self.unregister(...) }` with a capture list of only
`helperURL` and `environment`), it keeps the whole client alive with it.

**Fix.** Three parts:
- `[weak self]` in the detached task's capture list, with an early return.
- Run the blocking work on a dedicated `Thread`, not the cooperative pool.
- Escalate cancellation: send the protocol `cancel` line, then, after a
  bounded grace period with no terminal event, terminate the process. The
  protocol's cooperative contract is honoured first; the escalation is the
  backstop it currently lacks.

**Red first.** A helper script that accepts the cancel line and ignores it.
Before the fix the stream never finishes; after it, it finishes within the
grace period.

### 2.4 Bound the preflight

**Defect.** `refreshEngineStatus` has no timeout, so any of the above leaves
`engineReadiness` in `.checking` forever with nothing shown to the user
(`WorkspaceModel.swift:84`, `BatchModel.swift:458`).

**Fix.** Race the stream consumption against a timeout and fall through to
`.unavailable` with an actionable message.

**Done when.** `JSONLinesEngineClient` has tests covering: partial-line
buffering across reads, an unknown-`id` event being ignored, malformed JSON,
non-zero exit with diagnostics, a helper that dies without a terminal event,
stderr flooding, and ignored cancellation. That is the file's first test
coverage.

## Phase 3 — Contract fidelity

Two places where the adapter and `PROTOCOL.md` disagree. Both are small and
both are prerequisites for trusting batch state in Phase 5.

### 3.1 Durable batch state

`_write_batch_state` (`skiagrafia_engine.py:1515`) does `write_text` +
`os.replace` with no `fsync` and no cleanup of the `.tmp` on failure.
`PROTOCOL.md` calls this state durable.

An earlier draft of this plan also listed a missing symlink guard. That was
wrong and is recorded here rather than quietly dropped: `rename(2)` does not
follow a symlinked destination, so `os.replace` replaces the link itself. The
behaviour was checked directly before the fix was written. The two real gaps
are durability and the orphaned temporary.

**Fix.** Mirror `utils/security.atomic_write_bytes()` rather than import it.
Principle 2 prefers the core, and this is the exception it allows: batch state
is written before the core is imported, so persisting it must not require the
sibling checkout to be importable, and the adapter's own test suite stays free
of that dependency. The reason is recorded in the function's docstring.

**Coverage.** The orphaned temporary is observable and is tested. Durability
is not observable in-process, so `fsync` is deliberately untested rather than
covered by a test that only asserts it was called.

### 3.2 Domain Guide filename

`PROTOCOL.md` states `knowledgePackURL` must be the conventional
`skiagrafia_guide.toml`. `_stage_batch_knowledge_pack`
(`skiagrafia_engine.py:1460`) accepts any `.toml` inside the input directory,
while `_batch_knowledge_pack_path` enforces the exact name on resume. The
staged copy is renamed, so this is a contract divergence rather than a
containment hole — but the two halves of the same feature disagree.

**Fix.** Enforce the name at `batchStart`, matching resume.

**Red first.** Both fixes get a test that fails against current behaviour: a
staged state file that is truncated by a simulated crash, and a `notes.toml`
that is currently accepted.

## Phase 4 — Reconverge the adapter with the core

Each item here **removes** adapter code. None of it changes the protocol.

### 4.1 Security helpers — keep local, reason recorded

**Investigated.** The proposal was to replace `_is_within`,
`_validated_output_path` and `_validate_loopback_vlm_endpoint` with
`utils.security.safe_child_path`, `atomic_write_bytes` and
`validate_loopback_url`.

**Outcome: not done, deliberately.** `setupStatus` reports a missing local
checkout as a component of its own result (`legacy-source-missing`), so the
preflight must run when the core cannot be imported at all. Routing its
loopback validation through the core would defeat the very check that reports
the core is absent. `_is_within` has the same constraint: it runs during
`batchStart`, before any core import. `_validated_output_path` alone could be
converted, which would leave one of three helpers imported and two local —
worse than either consistent choice.

The core versions stay the reference implementation. Where behaviour must
match, it is matched deliberately, as `_write_batch_state` now does.

### 4.2 MLX SAM 3 — the bridge stays

**Investigated.** The plan assumed the subprocess existed because of a Python
version split, and that the split was gone. The second half is true:
`run-development-engine.sh` launches `${legacy_root}/.venv/bin/python`, so the
adapter already runs inside the core's own 3.13 environment, and
`_mlx_python_executable()` hands the worker that same interpreter. The first
half is wrong.

**The real reason is semantic, and it is load-bearing.** The core's
`models/mlx_sam3.MLXSAM3` and the adapter's bridge implement different
contracts:

| | core `MLXSAM3` | adapter bridge |
|---|---|---|
| MLX failure | sets `_failed`, warns, returns GroundingDINO + SAM 2.1 results | raises |
| `segment()` for a manual box | `return self.fallback.segment(...)` — always SAM 2.1, never MLX | native MLX geometric prompt |

`PROTOCOL.md` states that a selected MLX backend is "never replaced by
fabricated data, an implicit SAM 2.1 run, or a non-MLX substitute for a
manually prompted geometric box". Calling `build_detector()` would violate
both halves of that sentence: silently on a failed MLX call, and on every
manual box unconditionally.

**Outcome: the bridge is kept.** The duplication is real but it is not
redundancy — it is the only implementation of the contract the native app
publishes. Deleting it would be a behaviour regression disguised as cleanup.

The existing test `test_mlx_bridge_sends_a_native_geometric_prompt_for_manual_boxes`
already pins the half that matters most, asserting the SAM 2.1 owner's
`segment` is never called. No new test is added: the rest of the property is
the absence of fallback code, and a comment at the construction site is a
better guard against a future "simplification" than a test asserting that
something does not exist.

**If the duplication is to go**, it goes by giving the core a strict mode and a
real MLX `segment()`, then deleting the bridge — work in the sibling checkout,
which this plan holds out of scope.

### 4.3 Batch execution — investigated, and not done

The external blocker cleared: `chore/health-and-safety-pass` reached `main`,
`core/state_manager` stores JSON rather than pickles, and `sqlitedict` is gone
from the dependencies. With that out of the way the port was investigated
properly, and it should not happen. Four findings, each verified in the current
`main` rather than assumed:

**There is no parallelism to gain.** `BatchRunner.start()` computes
`workers = 1 if sys.platform == "darwin" or config.vlm_backend == "local" else
config.max_workers`. The comment gives the reason: the model stages share one
GPU, and parallel replicas multiply memory and contend for Metal. This app
targets macOS only, so `BatchRunner` here is a `ProcessPoolExecutor` with one
worker — exactly as sequential as the adapter already is. The headline benefit
does not exist on this platform, and the core reached that conclusion
deliberately.

**It would silently break the MLX guarantee.** `_process_single` runs in a
worker process and calls `_worker_orchestrator`, which rebuilds capabilities
there from a serialised `BatchConfig`. The adapter's strict
`MLXSAM3SubprocessBridge` is a live object injected as `capabilities.detector`
and `.segmenter`; there is no channel to send it across a process boundary. The
worker would build the core's `MLXSAM3` instead, which falls back to
GroundingDINO + SAM 2.1 whenever an MLX call fails and whose `segment()`
delegates to that fallback unconditionally. That is the substitution
`PROTOCOL.md` forbids in as many words, reintroduced for every batch run and
invisible in the result.

**It would dissolve per-job output isolation.** `_worker_orchestrator` sets
`output_dir=Path(config.output_dir) / config.batch_id`: one directory for the
whole batch. The adapter gives each job `jobs/<job_id>` and validates every
returned SVG, TIFF and mask against that directory before reporting it. The
protocol's per-job `outputs.outputDirectory` and the resume check that a
completed job's files still exist both rest on that isolation.

**Cancellation is a different thing.** `BatchRunner.stop()` calls
`shutdown(wait=False, cancel_futures=True)`. The protocol specifies cooperative
cancellation that stops at the next safe pipeline boundary, releases the
pipeline cache, and reports `cancelled`.

**Conclusion.** This is the third convergence item whose premise did not
survive contact, and the clearest: the port would trade two documented
guarantees for a benefit that is unavailable on this platform. The adapter's
batch engine stays.

What `BatchRunner` is still good for is its vocabulary. `BatchConfig`'s 42
fields are the list of what a batch can be told to do, and the native protocol
carries a small fraction of them. Widening the protocol against that list is
the work worth doing, and it is what unblocks batch templates in 6.3.

If the duplication is ever to go, it goes the same way as 4.2: by giving the
core a strict mode and per-job output directories, then using it. That is work
in the sibling checkout, which this plan holds out of scope.

### 4.4 Structural split

The refactors above make `skiagrafia_engine.py` smaller but not small enough;
it is 2.117 lines against an 800-line ceiling, with functions of 149, 147, 104
and 101 lines and one five-level nesting in `_run_batch`. Split into an
`Engine/adapter/` package along the responsibility boundaries the file already
has: protocol envelope, validation, environment resolution, setup preflight
(core/VLM/MLX), scan, process, batch triage, batch state, batch outputs, batch
run — with `skiagrafia_engine.py` reduced to an entry point.

On the Swift side: `BatchModel.swift` (857) splits into model, folder import,
label triage, output safety, and recent history; `EngineProtocol.swift` (561)
splits into requests, events, setup status, and wire envelope.

Job status and segmentation backend become enums in the same pass — the status
string appears 26 times with two different valid-value sets
(`skiagrafia_engine.py:1696` vs `:1839`). In-place mutation of job and state
dicts is replaced with new-value returns as each site is touched.

## Phase 5 — Widen the protocol to what the core already accepts

No core work. These are arguments the adapter leaves empty.

| Gap | Change |
|---|---|
| Domain Guide ignored by `scan` | Pass `knowledge_pack` to `interrogate()` |
| `children_by_parent` discarded | Carry child parts into `candidates`; the protocol already has `role`/`parentID` on layers |
| Guide is batch-only | Pass `knowledge_pack` to `Orchestrator` in the single-image path |
| `output_mode` hardcoded | Expose `vector` / `bitmap` / `vector+bitmap` |
| VTracer controls unreachable | Pass `corner_threshold`, `length_threshold`, `filter_speckle`, `splice_threshold` |
| `all_objects_tiff_path` dropped | Add to output metadata |
| PDF unreachable | `processors/output_writer.write_pdf()` exists; add an output field |

Protocol version handling: these are additive, so v1 stands. Swift decoders
already use `decodeIfPresent ... ?? []` for forward compatibility, which is
the one pattern in `EngineProtocolTests.swift` worth keeping.

Alongside, `SettingsView` grows from 4 fields toward the core's 40 —
prioritised by what changes output: `quality_profile`, `vlm_backend`,
`discover_parts`, `object_prompt`, the SAM thresholds, `preserve_path_detail`.
Until then a native user must open the Tkinter app to change half of what
affects their results.

The plan also called for removing the hardcoded `~/ai/claudecode/mozaix/models`
fallback as one machine's layout embedded in the adapter. That was wrong. The
core declares the identical path as `utils.preferences._SHARED_MODELS_DIR` and
calls it the single source of truth for the default model library, so the
adapter is mirroring the project's own default rather than inventing one. It
stays, and now says what it mirrors and why it is not imported: the resolution
runs during the preflight, which must work when the core cannot be imported.

Two further corrections found while implementing this phase. The all-objects
TIFF was described as dropped; it already travelled inside `tiffURLs`, so what
was missing was its identity, not the file. And PDF is not an argument the core
accepts: `write_pdf` is called only by the Tkinter UI, never by the
orchestrator, so exposing it means the adapter calling it, which is a different
piece of work from the rest of this phase and is not done here.

The VTracer controls and `quality_profile` were listed as unreachable. They are
not: `build_capabilities` falls back to the preference values when no override
is passed, so the adapter already honours whatever the user set in
`preferences.json`. What is missing is native control over them, which is a
smaller gap than the table implied.

## Phase 6 — Capabilities with no native counterpart

Two of the five are done. The other three are not larger versions of the same
work; each is blocked by something the plan did not account for, and is
recorded here rather than left as a proposal someone could act on.

### 6.1 Apple preset — done

`core/preset_library` ships a 200-line Apple Domain Guide and the selection
request that goes with it. The preflight now reports the presets the core
ships, and `scan`, `process` and `batchStart` accept a `presetID`, frozen into
the batch manifest like everything else. A preset and a folder's guide are
mutually exclusive: both supply a vocabulary, so a request carrying both is
rejected rather than resolved by precedence.

Choosing a preset fills the selection request with the preset's wording rather
than applying it behind the request, so the person reads what it asks for.

### 6.2 Managed local VLM — done

The core builds three semantic routes and the preflight already inspected
whichever one the Tkinter application had saved, so the managed local server
was visible and unreachable. It is now a Settings choice in the same shape as
the segmentation backend: a per-launch override that never edits the core's
preferences file, with the preflight reporting the effective route.

### 6.3 Batch templates — blocked on protocol coverage, not on plumbing

`core/batch_template.BatchTemplate` carries `output_mode`, `recursion_depth`,
`corner_threshold`, `speckle`, `smoothing`, `length_threshold`,
`vtracer_quality`, `interrogation_profile`, `fallback_mode`, `preferred_vlm`,
`text_reasoner_model` and `enable_tiled_fallback`. Of those the native protocol
now carries exactly one: `output_mode`.

Adopting a template today would apply a small fraction of it and silently drop
the rest, which is the kind of half-truth the rest of this app refuses to tell.
The work is therefore to widen the protocol to the remaining parameters first —
a continuation of Phase 5 — and only then to read templates. Reading them is
the small half.

**The precondition is met.** `processingOptions` carries `qualityProfile`,
`interrogationProfile`, `preservePathDetail`, `discoverParts`,
`cornerThreshold`, `speckle`, `lengthThreshold`, `boxThreshold` and
`textThreshold`, and `outputMode` and the guide travel alongside it. The three
remaining `BatchTemplate` fields were then traced, and none of them needs a new
protocol field:

- **`vtracer_quality` is `quality_profile` under another name.** The batch
  wizard translates it before building its config —
  `{"draft": "fast", "maximum": "detailed", "balanced": "balanced"}` at
  `ui/batch/batch_view.py:379` — and passes the result as `quality_profile`.
  What a template stores is the wizard's vocabulary for a setting
  `processingOptions.qualityProfile` already carries. Reading a template means
  applying that translation table, not adding a field.

- **`smoothing` reaches nothing.** `BatchConfig` declares it, `BatchTemplate`
  stores it, and `ui/single/left_panel.py:270` offers a 1–10 slider that
  collects it at line 435. No module under `core/`, `processors/` or `models/`
  reads it. `_worker_orchestrator` does not pass it, and the VTracer parameter
  it would plausibly map to, `splice_threshold`, is fixed at 45 in
  `core/factory.py:176` with no caller ever supplying the override.

- **`recursion_depth` reaches nothing.** Same shape: declared in both models,
  offered as a 1–3 slider at `ui/single/left_panel.py:267`, collected at line
  432, and read by nothing in the pipeline. Neither `build_capabilities` nor
  `Orchestrator` accepts such a parameter.

So batch templates can be read now. Carrying `smoothing` or `recursion_depth`
through the protocol would be carrying inert data, and doing so would create
exactly the false impression this app avoids — that setting them changes
something.

This is also a finding about the core rather than about this adapter: two
sliders in the Python application's Single mode can be dragged and do nothing,
and two template fields are inert. Whether to remove them, or to wire them up,
belongs to that project.

### 6.4 First-run model acquisition — a product decision, not a task

`utils/bootstrap.download_missing_weights()` and `pull_ollama_model()` download
from the network. This app states in its README that the helper "does not
install Python, sync packages, perform source-control, or access a network on
its own", and the protocol's first sentence is that the helper never opens a
network listener.

Adding downloads would contradict a documented invariant. That may well be the
right thing to do, with explicit per-download consent and a clear statement of
what is being fetched from where — but it is a decision about what this app
promises, not a gap to close quietly. It stays unbuilt until that decision is
made deliberately.

The core has since added `feat: verify a registry SHA-256 before a download is
installed`, which answers the integrity half of that question: a fetched file
is checked against a known digest before it is used. It does not answer the
question this app faces, which is whether its helper reaches the network at
all.

### 6.5 Layer editing — blocked by the process-per-operation design

`core/layer_editing.replace_layer_mask()` takes a live `PipelineResult`,
mutates its layers in place, re-traces the affected ones and rewrites their
outputs. It needs the object the pipeline produced to still be in memory.

The engine is one helper process per operation: `process` emits its layers and
the process exits, discarding the result. Supporting editing means either
keeping a pipeline result alive across requests — a stateful session, which the
protocol has no notion of and which the isolation guarantees were designed to
avoid — or re-running enough of the pipeline to rebuild the result before each
edit.

This is a protocol and lifecycle question rather than a feature to add, and it
is the one item here that should not be attempted without deciding that first.

## BatchModel's size, and the split that was not available

`BatchModel.swift` passed the 800-line ceiling as Phases 5 and 6 added real
settings. An earlier note here proposed the fix: split the class into two
`@MainActor` models, one for folder authorization and batch restoration and one
for run configuration, on the claim that they "share no state a second model
could not own outright".

**That claim was wrong, and checking it is what showed why.** Mapping every
method to the properties it assigns leaves two that genuinely write both
groups, and one of them is not incidental: `restoreBatch` reads a batch
directory back, and restoring a batch means restoring the input selection, the
confirmed labels, the per-image triage, the run status and the phase together.
There is no seam there. `loadFolder` is the same shape in miniature — choosing
a new folder clears the previous run.

What was available instead is the seam inside the method rather than between
the models. `restoreBatch` was 137 lines, of which about 110 were pure work:
decode the manifest, check it describes this directory, normalise the labels,
validate the exclusions and selection policies against them, and return a job
to pending when its recorded outputs have gone. None of that touches the
model. It now lives in `RestoredBatch`, a value type with a throwing
initialiser, and the method is the assignments it always was.

`BatchModel.swift` is 741 lines with every `private(set)` intact, and the
validation can now be tested directly rather than through the model, which is
how a test for the containment rule was found to be passing for the wrong
reason: it threw because the folder held no manifest at all, not because the
manifest named another directory.

## Test policy for this work

The existing Swift suite is 628 lines, most of it encode→decode round-trips of
types with synthesized `Codable`. Those cannot fail from an application
mistake — only from the compiler breaking — so they are not evidence of
anything and no more of them will be written. The two that exercise
`EngineEvent` and `EngineSetupStatus` are different: those types have a custom
`init(from:)` with backward-compatibility defaults, which is real code that can
break.

Every test added by this plan must have been observed failing first, and must
answer in one sentence what it catches that nothing else does. The gaps worth
that answer today:

- `JSONLinesEngineClient` — no coverage at all, highest-risk file.
- The `apply(_:)` event state machine in both models — no test drives a
  sequence of events through a fake client.
- `BatchModel` path containment — no adversarial test for `..`, symlinks, or
  the prefix collision `/tmp/batch-1` vs `/tmp/batch-12`.
- `EngineClientFactory` environment merging — untested.
- Bridge↔worker IPC — tested only on either side of the pipe, never through it.
  If Phase 4.2 deletes the bridge, this gap disappears with it.

## Out of scope

- Developer ID signing, hardened runtime, entitlements, notarization. The
  ad-hoc signature is correct for a development bundle;
  `Development-and-Release-Bundles.md` owns that boundary.
- The Swift ML engine. Unchanged from the existing plan: not before a
  SAM + VitMatte proof of concept meets the golden-corpus thresholds.
- Anything in the sibling `skiagrafia` checkout. This plan reads that core and
  calls it; it does not modify it.

## Sequence

Phases 1 → 2 → 3 are prerequisites and run in order. Phase 4 must not begin
before Phase 2 lands, because it is the phase most likely to need the tests
Phase 2 creates. Phases 5 and 6 are independent of each other and of 4.3, and
can be reordered by whatever the app needs next.

Phase 4 has since been investigated and answered in the negative throughout:
its premise was that the adapter duplicates the core and the duplicates can be
deleted. All three of its convergence items turned out to be deliberate, and
the third would actively break documented guarantees. What remained of Phase 4
was 4.4, hygiene rather than convergence, and it is done.

The phases that add capability are 5 and 6. What is left of them is one piece
of work with two payoffs: widening the protocol against `BatchConfig`'s field
list gives native control over the settings currently inherited silently from
the Tkinter application, and it is also the precondition for batch templates in
6.3.

No calendar estimate is given here. The audit measured the code; it did not
measure how long anyone takes to change it, and a number written without that
measurement would be the kind of figure this project has been burned by.
