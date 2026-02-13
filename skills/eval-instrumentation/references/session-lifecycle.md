# Session Lifecycle Reference

> **End-to-end flow from session initialization through finalization,
> including ledger states, transitions, invalidation, and recovery.**

---

## Turn 1 -- Session Initialization

```
1. Skill Manifest Command runs (BOOTSTRAP -- UNTRACED)
   - Reads all SKILL.md files
   - Generates skill_manifest.json
   - Generates skill_manifest_report.json (checksum,
     ambiguities, stats)
   - No tracing infrastructure involved

2. Orchestrator delegates tasks to team member agents
   - Each agent receives: task description +
     assigned skill list
   - If 3+ concurrent agents: orchestrator also
     delegates inbox monitoring to a Monitor Agent
     with the skill manifest + assignment list

3. Each team member: START_TRACE (owns their own lifecycle)
   - Reads secrets.env, validates LangSmith API key
   - Resolves their own AGENT_ID
   - Generates their own TRACE_ID + root span_id
   - Creates agents/<agent_id>/current_trace.jsonl
   - Writes header line
   - Pushes START event to orchestrator_inbox.jsonl
   - Creates their own trace context block

4. Each team member executes assigned skills
   - Caller generates child span_id before invocation
   - Each skill: preamble (uses caller-provided span_id)
     --> span_start --> do work (or skip)
     --> write tool_attestation --> return to caller
   - Caller: logs span_end using same span_id
   - Tool calls logged at batch checkpoints
   - All writes: atomic dual-write to ledger + inbox
   - Heartbeats emitted ~every 60s to inbox only

5. Orchestrator: Verify via shared inbox
   - Reads orchestrator_inbox.jsonl directly (<=2 agents)
     OR receives reports from Monitor Agent (3+ agents)
   - Filters events by agent_id
   - Cross-references events + attestations against
     skill manifest
   - Detects violations --> tells member to retry + why
   - Detects timeouts (no events AND no heartbeats
     for 90s) --> asks member to summarize + guides
```

---

## Turn 2+ -- Continuation (if needed)

```
6. Each team member: RESUME_TRACE (if needed)
   - Reads their own current_trace.jsonl
   - Walks ledger for last OPEN span (span_start
     with no matching span_end)
   - Reconstructs trace context block from file
   - Continues logging

7. More skills execute
   - Same hook + attestation + heartbeat pattern
     as Turn 1

8. Orchestrator: Continue verification
   - Same inbox + timeout pattern as Turn 1
```

**RESUME_TRACE details:**

1. Read `/mnt/user-data/outputs/trace/agents/<agent_id>/current_trace.jsonl`
2. If exists and has an open trace (no FINALIZE event):
   a. Extract `trace_id` from header line.
   b. Walk the ledger: scan all `span_start` events, match against `span_end`
      events. The most recent unmatched `span_start` is the active span -- use
      its `span_id` as `parent_span_id`.
   c. If all spans are closed, use the root span as `parent_span_id` (team
      member is between skills).
3. Reconstruct trace context block from the ledger (file is source of truth).
4. Continue logging.

If no active trace found: "No active trace found. Call `START_TRACE` to begin
a new one."

---

## Final Turn -- Wrap-Up

```
9. Each team member: Close root span + FINALIZE_TRACE
   - Logs span_end for root span (explicit step)
   - Calls FINALIZE_TRACE
   - Reads their full ledger + manifest
   - Runs validation (with attestation cross-reference)
   - Builds validation_summary (including hook_drop_count)
   - Reads secrets.env (API key + agent_id)
   - Converts ledger to LangSmith RunCreate objects
   - Sets top-level Run metadata
   - Attaches trace_ledger.jsonl
   - Posts trace + attachments to LangSmith
   - Archives ledger to trace/archive/
   - Clears active directory

10. Orchestrator: Final verification
    - Confirms all team members have finalized
      (via FINALIZE events in inbox)
    - If Monitor Agent was used: Monitor Agent finalizes
      its own trace (capturing its verification work)
    - Reviews validation_summaries across all members
    - Reports overall pipeline status
    - Archives or clears orchestrator_inbox.jsonl
    - Clears orchestrator_cursor.json
```

---

## Ledger States

Each team member's ledger can be in exactly one of five states at any point:

| State | Meaning | File Exists? | Has FINALIZE event? |
|---|---|---|---|
| EMPTY | No active session. Clean slate. | No | N/A |
| ACTIVE | Session in progress. Spans being logged. | Yes | No |
| FINALIZED | Session complete. Awaiting archive. | Yes | Yes |
| ARCHIVED | Moved to `trace/archive/`. Active slot cleared. | No (moved) | Yes (in archive) |
| INVALID | Failed invariant check. Requires intervention. | Yes | Possibly corrupt |

---

## State Transitions

```
EMPTY --START_TRACE--> ACTIVE
                         |
    |--LOG_SPAN--> ACTIVE (append, stay in state)
                         |
    |--RESUME_TRACE--> ACTIVE (rehydrate, stay)
                         |
    |--FINALIZE_TRACE--> FINALIZED --archive--> ARCHIVED
                         |                        --clear--> EMPTY
                         |
    |--INVALIDATE--> INVALID --recover--> EMPTY
                         |        (stale ledger quarantined)
                         |
    +--SESSION_TIMEOUT--> INVALID
              (detected on next START_TRACE or RESUME)
```

### Normal Path

`EMPTY` --> `ACTIVE` --> `FINALIZED` --> `ARCHIVED` --> `EMPTY`

This is the only clean path. The ledger is never silently wiped -- it is always
archived first.

### What Happens at FINALIZE_TRACE (Normal Cleanup)

After the trace is exported to LangSmith (or export is skipped due to missing
API key):

1. Copy `agents/<agent_id>/current_trace.jsonl` to
   `archive/<agent_id>/<trace_id>/trace.jsonl`
2. Delete `agents/<agent_id>/current_trace.jsonl`
3. State returns to EMPTY

The orchestrator inbox is NOT archived per-agent. It is a shared, session-level
file archived or cleared by the orchestrator at the end of the full pipeline
session.

---

## Invalidation Conditions

All invalidation is a **hard stop** -- no best-effort logging, no
warning-and-continue. The team member must correct the issue.

### 1. Orphaned Spans (start logged, no matching end)

**Detected by:** `FINALIZE_TRACE` reads the ledger and finds `span_start` events
with no corresponding `span_end`.

**Cause:** Caller forgot the end hook, skill errored without caller catching it,
or a turn boundary interrupted execution.

**Recovery:** `FINALIZE_TRACE` automatically closes all orphaned spans with
`status: "orphaned"` and `end_time` set to the finalize timestamp. The
`validation_summary` flags each orphaned span:
`"orphaned_spans": ["span-03", "span-07"]`. The trace is still exported --
orphaned spans are a data quality issue, not a fatal error.

### 2. Duplicate Span IDs

**Detected by:** `LOG_SPAN` attempts to write a `span_id` that already exists
in the ledger.

**Cause:** Caller hallucinated a `span_id` or reused one from a previous context.

**Recovery:** `LOG_SPAN` rejects the write entirely (neither ledger nor inbox).
Returns error: "Duplicate span_id [span-03] already exists in the ledger. Generate
a new unique span_id and retry."

### 3. Broken Parent Chain

**Detected by:** `LOG_SPAN` checks the ledger for the claimed parent before
logging.

**Cause:** Model carried a stale or hallucinated `parent_span_id` across a
context boundary.

**Recovery:** `LOG_SPAN` rejects the write. Returns error: "parent_span_id
[span-99] does not exist in the ledger. Call `RESUME_TRACE` to rehydrate your
trace context from the ledger file, then retry with the correct parent."

### 4. Stale Ledger (crashed/abandoned session)

**Detected by:** `START_TRACE` or `RESUME_TRACE` finds an existing ledger with
no FINALIZE event and last event timestamp older than the staleness threshold
(default: 4 hours).

**Cause:** Previous session crashed, user closed the tab, or conversation was
abandoned.

**Recovery:** Stale ledger is moved to `trace/quarantine/<trace_id>_stale.jsonl`.
Warning logged. State returns to EMPTY. `START_TRACE` proceeds normally.

### 5. TRACE_ID Mismatch

**Detected by:** `LOG_SPAN` reads the ledger header and the provided `trace_id`
does not match.

**Cause:** Model drifted and is carrying a trace context from a different session.

**Recovery:** `LOG_SPAN` refuses to write. Returns error: "Trace ID mismatch:
expected [ledger_trace_id], got [provided_trace_id]. Call `RESUME_TRACE` to
rehydrate from the ledger."

### 6. Corrupted Ledger (malformed JSON, truncated file)

**Detected by:** Any action that reads the ledger fails to parse one or more
lines.

**Cause:** Interrupted file write, filesystem error, or model wrote non-JSON
content.

**Recovery:** Move corrupted ledger to
`trace/quarantine/<trace_id>_corrupt.jsonl`. Start fresh with a new trace.
Valid JSONL lines up to the corruption point can be manually extracted from
the quarantined file.

---

## Orchestrator-Driven Recovery

When the orchestrator detects an invalid ledger state (via inbox silence, error
events, Monitor Agent reports, or direct ledger reads):

1. **Tell the team member what is wrong:** "Your ledger is in INVALID state
   because [specific reason]."

2. **Tell the team member how to fix it:** "Call `RESUME_TRACE` to rehydrate
   your trace context" or "Your ledger is corrupted. Call `START_TRACE` to
   begin a fresh trace, then re-run [skill_name]."

3. **Specify the correct manifest pattern:** "Per the skill manifest,
   [skill_name] should use `view` (always), then `create_file` (conditional
   on `prd_has_missing_sections`). Follow this pattern on retry."

The team member executes the recovery. The orchestrator never modifies the team
member's ledger directly.

---

## Quarantine Directory

```
/mnt/user-data/outputs/trace/
+-- quarantine/
    +-- trace-abc-123_stale.jsonl
    +-- trace-def-456_corrupt.jsonl
    +-- ...
```

Quarantined files are never automatically deleted. They are forensic evidence for
debugging systemic issues (e.g., "why do 30% of Agent B's traces end up stale?").

---

## Configuration

Staleness threshold and recovery parameters in `secrets.env`:

```
TRACE_STALE_THRESHOLD_HOURS=4
ORCHESTRATOR_EVENT_TIMEOUT_SECONDS=90
ORCHESTRATOR_TIMEOUT_ESCALATION_COUNT=2
```
