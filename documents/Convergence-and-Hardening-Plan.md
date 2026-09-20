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

### 4.1 Security helpers

Replace `_is_within`, `_validated_output_path` and
`_validate_loopback_vlm_endpoint` with `utils.security.safe_child_path`,
`atomic_write_bytes` and `validate_loopback_url`.

One constraint discovered during the audit: the adapter's preflight runs
before any core import in some paths. Where a core import is not yet possible,
the local helper stays and gains a comment saying why — that is the "written
reason" Principle 2 requires.

### 4.2 MLX SAM 3

`core/factory.build_detector()` already selects `models.mlx_sam3.MLXSAM3` when
the checkpoint exists, with `GroundedSAM` as the constructor-injected
fallback. The adapter bypasses this with `MLXSAM3SubprocessBridge` (250 lines)
plus `mlx_sam3_worker.py` (179 lines).

**Work.** Establish first whether the subprocess boundary is still needed. Its
original justification was a Python-version split; the core is now pinned to
`>=3.13,<3.14` and the adapter launches that same interpreter. If the split is
gone, the bridge and worker are deleted and `build_detector()` is used
directly — removing 429 measured lines and the entire IPC surface with them.

**Guard.** Before deleting, one comparison run on the same image through both
paths, asserting identical mask output. The bridge's IoU-selection rule for
manual boxes (`PROTOCOL.md`, "greatest mask-to-prompt IoU") must be preserved
or consciously moved into the core; it is the one behaviour the bridge has
that `MLXSAM3` may not.

### 4.3 Batch execution

The adapter's batch half (roughly `skiagrafia_engine.py:1359–2008`) is a
sequential state machine over `native-batch-state.json`. The core has
`BatchRunner` (`ProcessPoolExecutor`, `max_workers`), `StateManager` (SQLite,
JSON records since the core's own `9efdbdd`), and `batch_session`
(`load_resumable_batch`).

**Work.** Port the native batch onto `BatchRunner`, keeping the protocol's
`batchStatus` shape unchanged so the Swift side is untouched. `BatchConfig`
already carries `labels_by_image` and `selections_by_image`, which map exactly
onto the protocol's triage decisions and selection policies.

**Gain.** Parallel batch processing, and the removal of the adapter's
duplicated state machine.

**Risk.** Highest of any phase. It is last in this group deliberately, and it
must not start before Phase 2 gives the seam tests.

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

Also in this phase: remove the hardcoded `~/ai/claudecode/mozaix/models`
fallback (`skiagrafia_engine.py:464`). It is one machine's layout embedded in
the adapter, and on another machine it either does not exist or resolves to
something unrelated.

## Phase 6 — Capabilities with no native counterpart

New surface, separate from everything above, ordered by value per unit of
work.

1. **Apple preset** — `core/preset_library.load_apple_preset()` returns a
   `KnowledgePack` and a selection request. Smallest useful addition.
2. **Batch templates** — `core/batch_template.BatchTemplate`, the
   "Use as batch template" flow.
3. **Managed local VLM** — `vlm_backend="local"` via `models/local_vlm.py`.
   The adapter's preflight already inspects it; the app cannot select it.
4. **First-run model acquisition** — `utils/bootstrap.download_missing_weights()`
   and `pull_ollama_model()`. Today the app reports a missing model as an
   error telling the user to install it themselves.
5. **Layer editing** — `core/layer_editing.replace_layer_mask()` edits a layer
   without a full re-run. Largest of the five: it needs new protocol methods
   and `dx`/`dy`/`preview_opacity` on the layer shape.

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

No calendar estimate is given here. The audit measured the code; it did not
measure how long anyone takes to change it, and a number written without that
measurement would be the kind of figure this project has been burned by.
