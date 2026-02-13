---
name: eval-instrumentation
description: Manages JSONL trace ledgers and orchestrator inbox for multi-agent eval pipelines, with LangSmith export. Use when starting a traced session, logging span events or tool attestations, resuming trace context after a turn boundary, or finalizing and exporting a completed trace.
---

# Eval Instrumentation Skill

## Overview

This is the **sole entry point** for all trace logging in the eval + tracing system. No other skill or agent writes to the trace ledger or orchestrator inbox directly. This skill supports exactly four actions:

| Action | Purpose |
|---|---|
| `START_TRACE` | Create a new trace session: generate TRACE_ID, initialize the ledger, push START event to inbox |
| `LOG_SPAN` | Append a span event to the ledger AND inbox (atomic dual-write), with pre-write invariant validation |
| `RESUME_TRACE` | Rehydrate trace context from the ledger file after a turn boundary or context loss |
| `FINALIZE_TRACE` | Close the trace: validate against the manifest, export to LangSmith, archive the ledger |

## How to Invoke This Skill

This skill is invoked with an `action` parameter that selects which of the four operations to run. The action MUST be one of: `START_TRACE`, `LOG_SPAN`, `RESUME_TRACE`, `FINALIZE_TRACE`. Any other value is an error.

Each action has additional required and optional parameters documented in its detailed reference.

## File System Paths

All paths in this document use a `TRACE_ROOT` prefix. The default value is:

```
TRACE_ROOT=/mnt/user-data/outputs/trace
```

Key locations:
- **Config:** `TRACE_ROOT/config/secrets.env`
- **Agent ledger:** `TRACE_ROOT/agents/<agent_id>/current_trace.jsonl`
- **Orchestrator inbox:** `TRACE_ROOT/orchestrator_inbox.jsonl`
- **Archive:** `TRACE_ROOT/archive/<agent_id>/<trace_id>/trace.jsonl`
- **Quarantine:** `TRACE_ROOT/quarantine/<trace_id>_<reason>.jsonl`
- **Skill manifest:** `TRACE_ROOT/skill_manifest.json`
- **Helper scripts:** `scripts/` directory (relative to this SKILL.md)

## Schema Version

This skill implements ledger schema version `1.0`. Every `LOG_SPAN` call checks the ledger header's `schema_version` field. If the version does not match `1.0`, the skill halts with error: `"Trace ledger uses schema v<X>, but this instrumentation skill expects v1.0. Aborting."`

---

# ACTION 1: START_TRACE

Initialize a new trace session. Creates the ledger file, generates TRACE_ID and ROOT_SPAN_ID, and pushes a START event to the orchestrator inbox.

**Full procedure:** [references/action-start-trace.md](references/action-start-trace.md)

| Parameter | Type | Required | Description |
|---|---|---|---|
| `action` | string | Yes | Must be `"START_TRACE"` |
| `agent_id_override` | string | No | Explicit agent ID override |
| `trace_root` | string | No | Override default trace root directory |

**Key steps:** Read config, resolve agent ID (override > config > whoami > hash), detect/quarantine stale ledgers, generate identifiers, write ledger header, push inbox event, return 6-field trace context block.

**Returns:** Trace context block (trace_id, agent_id, parent_span_id, span_id, ledger_path, inbox_path). All fields non-null.

---

# ACTION 2: LOG_SPAN

Append a span event to the agent's ledger AND the orchestrator inbox in a single atomic operation. Runs pre-write invariant checks before writing.

**Full procedure:** [references/action-log-span.md](references/action-log-span.md)

| Parameter | Type | Required | Description |
|---|---|---|---|
| `action` | string | Yes | Must be `"LOG_SPAN"` |
| `trace_id` | string | Yes | From trace context block |
| `agent_id` | string | Yes | From trace context block |
| `ledger_path` | string | Yes | Path to agent's ledger |
| `inbox_path` | string | Yes | Path to orchestrator inbox |
| `event_type` | string | Yes | One of: `span_start`, `span_end`, `tool_call`, `tool_attestation`, `condition_eval`, `heartbeat`, `error` |

Event-specific parameters vary by event_type. See the full procedure reference.

**Key steps:** Validate event type, handle heartbeats specially (inbox-only), validate ledger header (schema version, trace_id match), validate parent span exists, check for duplicate span_id, construct ledger and inbox JSON, atomic dual-write.

**Input/output logging rules:**
- Tool inputs: actual parameters (small, needed for validation)
- Skill inputs <500 chars: summary + raw params
- Skill inputs >=500 chars: summary + hash + byte_length only
- All outputs: summary + hash + byte_length. Never log full output text.

---

# ACTION 3: RESUME_TRACE

Rehydrate the trace context block from the ledger file after a turn boundary or context loss. The ledger is the source of truth, not the model's memory.

**Full procedure:** [references/action-resume-trace.md](references/action-resume-trace.md)

| Parameter | Type | Required | Description |
|---|---|---|---|
| `action` | string | Yes | Must be `"RESUME_TRACE"` |
| `agent_id` | string | Yes | The agent ID to resume for |
| `trace_root` | string | No | Override default trace root |

**Key steps:** Locate ledger, validate header, check for FINALIZE event, detect stale ledger, walk ledger to find last open span, reconstruct trace context block.

**Returns:** Trace context block with span_id/parent_span_id reflecting current ledger state.

---

# ACTION 4: FINALIZE_TRACE

Close this agent's trace session. Validate the ledger against the skill manifest with full attestation cross-reference. Export to LangSmith if available. Archive the ledger.

**Full procedure:** [references/action-finalize-trace.md](references/action-finalize-trace.md)

| Parameter | Type | Required | Description |
|---|---|---|---|
| `action` | string | Yes | Must be `"FINALIZE_TRACE"` |
| `agent_id` | string | Yes | The agent ID |
| `trace_id` | string | Yes | The trace ID |
| `ledger_path` | string | Yes | Path to ledger file |
| `inbox_path` | string | No | Path to orchestrator inbox |
| `trace_root` | string | No | Override trace root |

**Key steps:** Read full ledger, auto-close orphaned spans, read skill manifest, run 3-source validation (manifest + tool spans + attestations), convert to LangSmith RunCreate objects, post to LangSmith API, push FINALIZE event to inbox, archive ledger, clear active slot.

**Returns:** Validation summary, export status, archive path, ledger state (EMPTY).

---

# Error Handling Philosophy

Hard stops for all invariant violations. No "best-effort" modes for data integrity issues. If pre-write validation fails, the write is rejected entirely. If the ledger is corrupted, it is quarantined. If trace ID mismatches, the caller must go through RESUME_TRACE.

Soft failures (warnings only): missing LangSmith API key, inbox write failure at START_TRACE, individual LangSmith API post failures during export, missing skill manifest at FINALIZE, span_end without matching span_start.

---

# Helper Scripts

| Script | Purpose |
|---|---|
| `scripts/init_trace.sh` | Initialize trace: create ledger, generate IDs |
| `scripts/log_span.sh` | Atomic dual-write to ledger + inbox |
| `scripts/validate_span.sh` | Pre-write invariant checks |
| `scripts/resume_trace.sh` | Rehydrate trace context from ledger |
| `scripts/finalize_trace.sh` | Validate, archive, export |
| `scripts/export_langsmith.sh` | Convert and post to LangSmith |
| `scripts/read_inbox.sh` | Cursor-based inbox reading |

---

# Trace Context Block Schema

Every START_TRACE and RESUME_TRACE returns a trace context block with exactly these 6 fields. All must be present and non-null.

```json
{
  "trace_id": "trace-<uuid>",
  "agent_id": "<resolved agent identity>",
  "parent_span_id": "<span_id of parent/root>",
  "span_id": "<span_id for current work>",
  "ledger_path": "TRACE_ROOT/agents/<agent_id>/current_trace.jsonl",
  "inbox_path": "TRACE_ROOT/orchestrator_inbox.jsonl"
}
```

Schema reference: `assets/trace_context.schema.json`

---

# Quick Reference: Which Action to Call When

| Situation | Action |
|---|---|
| Starting a new work session | `START_TRACE` |
| About to log a skill start, tool call, attestation, condition eval, or error | `LOG_SPAN` |
| Need to send a heartbeat to the orchestrator | `LOG_SPAN` with `event_type: "heartbeat"` |
| Resuming after a turn boundary or context reset | `RESUME_TRACE` |
| All assigned work is done, ready to close the trace | `FINALIZE_TRACE` |
| Existing ledger found but it is stale | `START_TRACE` handles this automatically (quarantines and starts fresh) |
| Got a trace_id mismatch error | Call `RESUME_TRACE` first, then retry the failed operation |
| Got a parent_span_id not found error | Call `RESUME_TRACE` first, then retry |
| Got a duplicate span_id error | Generate a new span_id and retry the LOG_SPAN call |
| Ledger is corrupted | Quarantine it manually, then call `START_TRACE` |

---

# REQUIRED References

| Document | Description | Audience |
|---|---|---|
| [references/action-start-trace.md](references/action-start-trace.md) | Full START_TRACE procedure | Team members MUST read |
| [references/action-log-span.md](references/action-log-span.md) | Full LOG_SPAN procedure with all event types | Team members MUST read |
| [references/action-resume-trace.md](references/action-resume-trace.md) | Full RESUME_TRACE procedure | Team members MUST read |
| [references/action-finalize-trace.md](references/action-finalize-trace.md) | Full FINALIZE_TRACE procedure with validation | Team members MUST read |
| [references/ledger-states.md](references/ledger-states.md) | State machine: EMPTY/ACTIVE/FINALIZED/ARCHIVED/INVALID | Team lead MUST read; Team members MUST read |
| [references/invalidation-conditions.md](references/invalidation-conditions.md) | Orphaned spans, duplicates, stale ledgers, corruption | Team lead MUST read; Team members MUST read |
| [references/hook-architecture.md](references/hook-architecture.md) | Six mechanisms for reliable tracing | Team members MUST read; Team lead should read |
| [references/orchestrator-guide.md](references/orchestrator-guide.md) | Verifier/supervisor role, inbox verification | Team lead MUST read |
| [references/session-lifecycle.md](references/session-lifecycle.md) | End-to-end flow, ledger states, recovery | Team lead MUST read; Team members MUST read |
| [references/skill-preamble-template.md](references/skill-preamble-template.md) | Copy-paste preamble for traced skills | Team members MUST read |
| [references/caller-invocation-pattern.md](references/caller-invocation-pattern.md) | How callers manage child span lifecycle | Team members MUST read |
| [references/sample-trace.jsonl](references/sample-trace.jsonl) | Example JSONL trace ledger | Team members MUST read |
| [references/sample-inbox.jsonl](references/sample-inbox.jsonl) | Example orchestrator inbox | Team lead MUST read |
| [references/sample-validation-summary.json](references/sample-validation-summary.json) | Example validation summary output | Team lead MUST read; Team members should read |
