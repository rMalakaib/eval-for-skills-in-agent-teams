> Detailed reference for eval-instrumentation. See [SKILL.md](../SKILL.md) for overview.

# ACTION 3: RESUME_TRACE

## Purpose

Rehydrate the trace context block from the ledger file after a turn boundary, context window reset, or context loss. The ledger file is the source of truth, not the model's memory.

## Required Parameters

| Parameter | Type | Description |
|---|---|---|
| `action` | string | Must be `"RESUME_TRACE"` |
| `agent_id` | string | The agent ID to resume for |

## Optional Parameters

| Parameter | Type | Default | Description |
|---|---|---|---|
| `trace_root` | string | `/mnt/user-data/outputs/trace` | Override the default trace root directory |

## Step-by-Step Execution

### Step 3.1: Locate the Ledger File

```bash
LEDGER_PATH="TRACE_ROOT/agents/<agent_id>/current_trace.jsonl"
test -f "$LEDGER_PATH" && echo "EXISTS" || echo "NOT_FOUND"
```

**If NOT_FOUND:** Return error:
```
ERROR: No active trace found for agent <agent_id>. No ledger file exists at <LEDGER_PATH>. Call START_TRACE to begin a new trace session.
```
HARD STOP.

### Step 3.2: Read and Validate the Ledger Header

```bash
head -1 "$LEDGER_PATH"
```

Parse the JSON header. Validate:

1. **Valid JSON:** If not valid JSON, the ledger is corrupt. Return error:
   ```
   ERROR: Ledger at <LEDGER_PATH> is corrupted (header is not valid JSON). Quarantine the ledger and start fresh.
   Quarantine command: mkdir -p TRACE_ROOT/quarantine && mv "<LEDGER_PATH>" "TRACE_ROOT/quarantine/<unknown>_corrupt.jsonl"
   Then call START_TRACE.
   ```
   HARD STOP.

2. **Schema version:** If `schema_version` is not `"1.0"`, return error:
   ```
   ERROR: Trace ledger uses schema v<version>, but this skill expects v1.0. Aborting.
   ```
   HARD STOP.

3. Extract `trace_id` and `agent_id` from the header.

### Step 3.3: Check for FINALIZE Event

```bash
grep -c '"event_type":"finalize"\|"event_type":"span_end".*"__root__"' "$LEDGER_PATH" 2>/dev/null || echo "0"
```

More precisely, look for a finalize marker. If the ledger contains a finalize event, the trace is already complete:

```
ERROR: No active trace found. The ledger at <LEDGER_PATH> has already been finalized (contains a FINALIZE event). Call START_TRACE to begin a new trace session.
```
HARD STOP.

### Step 3.4: Detect Stale Ledger

Read the last event timestamp:

```bash
tail -1 "$LEDGER_PATH" | python3 -c "import sys,json; d=json.load(sys.stdin); print(d.get('timestamp', d.get('end_time', d.get('start_time', d.get('created_at', '')))))"
```

Read `TRACE_STALE_THRESHOLD_HOURS` from config (default 4). If the last event is older than the threshold:

- Quarantine the stale ledger:
  ```bash
  mkdir -p "TRACE_ROOT/quarantine"
  mv "$LEDGER_PATH" "TRACE_ROOT/quarantine/${TRACE_ID}_stale.jsonl"
  ```
- Return error:
  ```
  ERROR: Stale trace detected. Last event in ledger was at <timestamp>, which exceeds the staleness threshold of <threshold> hours. The ledger has been quarantined to TRACE_ROOT/quarantine/<trace_id>_stale.jsonl. Call START_TRACE to begin a fresh trace.
  ```
  HARD STOP.

### Step 3.5: Walk the Ledger to Find the Last Open Span

This is the core rehydration logic. Read all events in the ledger and find the currently active span.

```bash
cat "$LEDGER_PATH"
```

Parse each line as JSON. Build two sets:

1. **`started_spans`**: Set of `span_id` values from all `span_start` events (and lines with `event_type` containing "span_start")
2. **`ended_spans`**: Set of `span_id` values from all `span_end` events (lines that contain a `status` field and an `end_time` field, or have `event_type` of `span_end`)

Compute `open_spans = started_spans - ended_spans`.

**If `open_spans` is non-empty:**
- The most recent open span (the one with the latest `start_time`) is the currently active span.
- Use its `span_id` as `parent_span_id` in the trace context block.

**If `open_spans` is empty:**
- All spans have been closed. The agent is between skills.
- Read the header to get the root span. Use the first `span_id` that appears in a `span_start` event as the root span.
- Use the root `span_id` as `parent_span_id`.

Determine `span_id` for the trace context:
- If there are open spans, the `span_id` should be the same as the identified open span's `span_id`.
- If all spans are closed, generate a new span_id for the next piece of work:
  ```bash
  NEW_SPAN_ID="span-$(python3 -c "import uuid; print(str(uuid.uuid4())[:8])")"
  ```

### Step 3.6: Reconstruct and Return the Trace Context Block

Build the 6-field trace context block:

```json
{
  "trace_id": "<trace_id from header>",
  "agent_id": "<agent_id from header>",
  "parent_span_id": "<determined in Step 3.5>",
  "span_id": "<determined in Step 3.5>",
  "ledger_path": "<LEDGER_PATH>",
  "inbox_path": "TRACE_ROOT/orchestrator_inbox.jsonl"
}
```

All six fields MUST be present and non-null. Return this block to the caller.
