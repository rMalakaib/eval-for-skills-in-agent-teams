> Detailed reference for eval-instrumentation. See [SKILL.md](../SKILL.md) for overview.

# ACTION 2: LOG_SPAN

## Purpose

Append a span event to the agent's ledger AND the orchestrator inbox in a single atomic operation. Before writing, run invariant checks to ensure data integrity. Reject writes that violate invariants.

## Required Parameters

| Parameter | Type | Description |
|---|---|---|
| `action` | string | Must be `"LOG_SPAN"` |
| `trace_id` | string | The trace ID from the trace context block |
| `agent_id` | string | The agent ID from the trace context block |
| `ledger_path` | string | Path to this agent's ledger file |
| `inbox_path` | string | Path to the orchestrator inbox file |
| `event_type` | string | One of: `span_start`, `span_end`, `tool_call`, `tool_attestation`, `condition_eval`, `heartbeat`, `error` |

## Event-Specific Required Parameters

### For `span_start` events:

| Parameter | Type | Description |
|---|---|---|
| `span_id` | string | The caller-generated span ID for this span |
| `parent_span_id` | string or null | Parent span (null only for root span) |
| `name` | string | Human-readable name (skill name, tool name, etc.) |
| `type` | string | One of: `skill`, `tool_call`, `file`, `nested-skill` |
| `start_time` | string | ISO 8601 UTC timestamp |
| `input` | object or null | Input data (see Input/Output Logging Rules below) |

### For `span_end` events:

| Parameter | Type | Description |
|---|---|---|
| `span_id` | string | The span ID matching the corresponding span_start |
| `name` | string | Same name as the span_start |
| `type` | string | Same type as the span_start |
| `status` | string | One of: `ok`, `error`, `skipped`, `orphaned` |
| `start_time` | string | Original start time from span_start |
| `end_time` | string | ISO 8601 UTC timestamp of completion |
| `duration_ms` | integer | Elapsed time in milliseconds |
| `output` | object or null | Output data (see Input/Output Logging Rules below) |
| `error` | string or null | Error message if status is `error` |
| `skip_reason` | string or null | Reason if status is `skipped` |
| `condition_evals` | object or null | Map of condition_key to boolean, if any conditions were evaluated |
| `validation` | object or null | Manifest cross-reference results for skill-type spans |

### For `tool_call` events:

| Parameter | Type | Description |
|---|---|---|
| `span_id` | string | Unique span ID for this tool call |
| `parent_span_id` | string | The span ID of the skill that called this tool |
| `name` | string | Tool name (e.g., `view`, `bash_tool`, `create_file`) |
| `status` | string | `ok` or `error` |
| `start_time` | string | Approximate start time |
| `end_time` | string | Approximate end time |
| `duration_ms` | integer | Approximate duration |
| `input` | object | Tool input parameters |
| `output` | object | Tool output summary |
| `error` | string or null | Error message if status is `error` |

### For `tool_attestation` events:

| Parameter | Type | Description |
|---|---|---|
| `span_id` | string | The span ID of the skill that is attesting |
| `skill_name` | string | Name of the skill making the attestation |
| `tools_called` | array of strings | List of tool names actually invoked |
| `tools_not_called` | array of strings | List of tool names NOT invoked |
| `timestamp` | string | ISO 8601 UTC timestamp |

### For `condition_eval` events:

| Parameter | Type | Description |
|---|---|---|
| `span_id` | string | The span ID of the skill where the condition was evaluated |
| `condition_key` | string | Machine-readable condition identifier |
| `value` | boolean | The evaluated condition value |
| `reasoning` | string | Human-readable explanation of why this value |
| `timestamp` | string | ISO 8601 UTC timestamp |

### For `heartbeat` events:

| Parameter | Type | Description |
|---|---|---|
| `active_span_id` | string | The span currently being worked on |
| `activity` | string | Brief description of current activity |
| `timestamp` | string | ISO 8601 UTC timestamp |

### For `error` events:

| Parameter | Type | Description |
|---|---|---|
| `span_id` | string | The span where the error occurred |
| `skill_name` | string or null | Skill name if applicable |
| `tool_name` | string or null | Tool name if applicable |
| `error_summary` | string | Description of the error |
| `timestamp` | string | ISO 8601 UTC timestamp |

## Input/Output Logging Rules

These rules are MANDATORY. They control what data is captured in span input/output fields.

### Tool Inputs

Log the actual parameters. Tool inputs are small and needed for validation.

```json
{
  "summary": "Reading draft PRD at /path/to/file.md",
  "params": {"path": "/path/to/file.md"},
  "byte_length": 28
}
```

### Skill Inputs

If raw input is under ~500 characters: log a natural-language summary AND raw params.

```json
{
  "summary": "Analyzing PRD structure for missing sections",
  "params": {"draft_prd_path": "/path/to/file.md"},
  "byte_length": 45
}
```

If raw input is 500+ characters: log summary + hash + byte_length only. Do NOT include raw params.

```json
{
  "summary": "Processing large PRD document with 12 sections",
  "byte_length": 24500,
  "hash": "sha256:a1b2c3d4..."
}
```

To compute the hash:
```bash
echo -n "<raw_input_text>" | sha256sum | awk '{print "sha256:" $1}'
```

### All Outputs (Tools and Skills)

ALWAYS log: summary + hash + byte_length. NEVER log full output text for tools like `view` or `bash_tool`.

```json
{
  "summary": "Retrieved 847 lines, PRD contains 6 sections: Overview, Goals, ...",
  "byte_length": 24500,
  "hash": "sha256:e5f6g7h8..."
}
```

## Step-by-Step Execution

### Step 2.1: Validate Event Type

Confirm `event_type` is one of the seven valid values: `span_start`, `span_end`, `tool_call`, `tool_attestation`, `condition_eval`, `heartbeat`, `error`.

If not, return error: `"ERROR: Invalid event_type '<value>'. Must be one of: span_start, span_end, tool_call, tool_attestation, condition_eval, heartbeat, error."` HARD STOP.

### Step 2.2: Special Handling for Heartbeat Events

If `event_type` is `heartbeat`:
- **Skip all ledger validation** (Steps 2.3-2.6).
- **Skip the ledger write.** Heartbeats do NOT go to the ledger.
- **Write ONLY to the orchestrator inbox** (Step 2.8, inbox portion only).
- Construct the heartbeat JSON:
  ```json
  {
    "event_type": "heartbeat",
    "agent_id": "<AGENT_ID>",
    "trace_id": "<TRACE_ID>",
    "active_span_id": "<active_span_id>",
    "activity": "<activity>",
    "timestamp": "<timestamp>"
  }
  ```
- Write to inbox:
  ```bash
  echo '<heartbeat_json>' >> "<inbox_path>"
  ```
- Return success. Done.

### Step 2.3: Read and Validate Ledger Header

Read the first line of the ledger file:

```bash
head -1 "<ledger_path>"
```

Parse the JSON. Validate:

1. **File exists:** If `head -1` fails or returns empty, return error:
   ```
   ERROR: Ledger file not found at <ledger_path>. The trace may not have been started. Call START_TRACE first.
   ```
   HARD STOP.

2. **Valid JSON:** If the first line is not valid JSON, return error:
   ```
   ERROR: Ledger header at <ledger_path> is corrupted (not valid JSON). The ledger is in INVALID state. Move it to quarantine and call START_TRACE to begin a fresh trace.
   Quarantine command: mkdir -p TRACE_ROOT/quarantine && mv "<ledger_path>" "TRACE_ROOT/quarantine/<trace_id>_corrupt.jsonl"
   ```
   HARD STOP.

3. **Schema version check:** If `schema_version` is not `"1.0"`, return error:
   ```
   ERROR: Trace ledger uses schema v<schema_version>, but this instrumentation skill expects v1.0. Aborting. Archive or quarantine the ledger and start a new trace.
   ```
   HARD STOP.

4. **Trace ID match:** If the header's `trace_id` does not match the provided `trace_id`, return error:
   ```
   ERROR: Trace ID mismatch. Ledger has trace_id=<ledger_trace_id>, but you provided trace_id=<provided_trace_id>. Call RESUME_TRACE to rehydrate your trace context from the ledger file, then retry with the correct trace_id.
   ```
   HARD STOP.

### Step 2.4: Validate Parent Span Exists (if applicable)

If `parent_span_id` is provided and is not null, check that it exists in the ledger:

```bash
grep -c '"span_id":"<parent_span_id>"' "<ledger_path>" 2>/dev/null || echo "0"
```

If the count is 0, return error:
```
ERROR: parent_span_id <parent_span_id> does not exist in the ledger at <ledger_path>. Call RESUME_TRACE to rehydrate your trace context from the ledger file, then retry with the correct parent_span_id.
```
HARD STOP.

NOTE: For root spans (where parent_span_id is null), skip this check.

### Step 2.5: Check for Duplicate Span ID (for span_start and tool_call events)

If `event_type` is `span_start` or `tool_call`, check that the `span_id` does not already exist in the ledger:

```bash
grep -c '"span_id":"<span_id>"' "<ledger_path>" 2>/dev/null || echo "0"
```

If the count is > 0, return error:
```
ERROR: Duplicate span_id <span_id> already exists in the ledger at <ledger_path>. Generate a new unique span_id and retry. Command to generate: echo "span-$(python3 -c "import uuid; print(str(uuid.uuid4())[:8])")"
```
HARD STOP.

### Step 2.6: Check for Matching span_start (for span_end events)

If `event_type` is `span_end`, verify that a corresponding `span_start` with the same `span_id` exists:

```bash
grep -c '"event_type":"span_start".*"span_id":"<span_id>"' "<ledger_path>" 2>/dev/null || echo "0"
```

If the count is 0:
- This means we are closing a span that was never opened in the ledger.
- Return a warning (not a hard stop): `"[WARN] span_end for span_id <span_id> has no matching span_start in the ledger. The span_start may have been logged to the inbox only, or the logging hook was dropped. Proceeding with the write."`
- Continue to Step 2.7 -- we still write the span_end to maintain data completeness.

### Step 2.7: Construct the Ledger Line

Build the JSON line for the ledger. The format depends on the event type.

**For `span_start`:**
```json
{
  "event_type": "span_start",
  "span_id": "<span_id>",
  "parent_span_id": "<parent_span_id>",
  "trace_id": "<trace_id>",
  "type": "<type>",
  "name": "<name>",
  "start_time": "<start_time>",
  "input": <input_object_or_null>
}
```

**For `span_end`:**
```json
{
  "span_id": "<span_id>",
  "parent_span_id": "<parent_span_id>",
  "trace_id": "<trace_id>",
  "type": "<type>",
  "name": "<name>",
  "status": "<status>",
  "start_time": "<start_time>",
  "end_time": "<end_time>",
  "duration_ms": <duration_ms>,
  "input": <input_object_or_null>,
  "output": <output_object_or_null>,
  "error": <error_or_null>,
  "skip_reason": <skip_reason_or_null>,
  "condition_evals": <condition_evals_or_null>,
  "validation": <validation_or_null>
}
```

**For `tool_call`:**
```json
{
  "event_type": "tool_call",
  "span_id": "<span_id>",
  "parent_span_id": "<parent_span_id>",
  "trace_id": "<trace_id>",
  "type": "tool_call",
  "name": "<name>",
  "status": "<status>",
  "start_time": "<start_time>",
  "end_time": "<end_time>",
  "duration_ms": <duration_ms>,
  "input": <input_object>,
  "output": <output_object>,
  "error": <error_or_null>
}
```

**For `tool_attestation`:**
```json
{
  "event": "tool_attestation",
  "span_id": "<span_id>",
  "trace_id": "<trace_id>",
  "agent_id": "<agent_id>",
  "skill_name": "<skill_name>",
  "tools_called": [<tools_called>],
  "tools_not_called": [<tools_not_called>],
  "timestamp": "<timestamp>"
}
```

**For `condition_eval`:**
```json
{
  "event": "condition_eval",
  "span_id": "<span_id>",
  "trace_id": "<trace_id>",
  "agent_id": "<agent_id>",
  "condition_key": "<condition_key>",
  "value": <boolean>,
  "reasoning": "<reasoning>",
  "timestamp": "<timestamp>"
}
```

**For `error`:**
```json
{
  "event_type": "error",
  "span_id": "<span_id>",
  "trace_id": "<trace_id>",
  "agent_id": "<agent_id>",
  "skill_name": "<skill_name_or_null>",
  "tool_name": "<tool_name_or_null>",
  "error_summary": "<error_summary>",
  "timestamp": "<timestamp>"
}
```

### Step 2.8: Atomic Dual-Write (Ledger + Inbox)

This is the critical write operation. BOTH files must be written in a single bash command so that if either fails, the entire operation fails.

Construct the inbox event line. The inbox event is a minimal summary of the ledger event:

**For `span_start` inbox event:**
```json
{"event_type":"span_start","span_id":"<span_id>","skill_name":"<name>","agent_id":"<agent_id>","timestamp":"<start_time>","trace_id":"<trace_id>"}
```

**For `span_end` inbox event:**
```json
{"event_type":"span_end","span_id":"<span_id>","skill_name":"<name>","agent_id":"<agent_id>","status":"<status>","skip_reason":<skip_reason_or_null>,"timestamp":"<end_time>","trace_id":"<trace_id>"}
```

**For `tool_call` inbox event:**
```json
{"event_type":"tool_call","span_id":"<span_id>","tool_name":"<name>","agent_id":"<agent_id>","status":"<status>","timestamp":"<end_time>","trace_id":"<trace_id>"}
```

**For `tool_attestation` inbox event:**
```json
{"event_type":"tool_attestation","span_id":"<span_id>","skill_name":"<skill_name>","agent_id":"<agent_id>","tools_called":[<tools_called>],"timestamp":"<timestamp>","trace_id":"<trace_id>"}
```

**For `condition_eval` inbox event:**
```json
{"event_type":"condition_eval","span_id":"<span_id>","condition_key":"<condition_key>","value":<boolean>,"agent_id":"<agent_id>","timestamp":"<timestamp>","trace_id":"<trace_id>"}
```

**For `error` inbox event:**
```json
{"event_type":"error","span_id":"<span_id>","skill_name":<skill_name_or_null>,"tool_name":<tool_name_or_null>,"agent_id":"<agent_id>","error_summary":"<error_summary>","timestamp":"<timestamp>","trace_id":"<trace_id>"}
```

Execute the atomic dual-write:

```bash
echo '<ledger_json_line>' >> "<ledger_path>" && \
echo '<inbox_json_line>' >> "<inbox_path>"
```

**If the command succeeds:** Return success with the span_id and event_type.

**If the command fails:** Return error:
```
ERROR: Atomic dual-write failed. Neither the ledger nor the inbox were updated (or they are now potentially desynced). Check filesystem permissions for both: <ledger_path> and <inbox_path>. Retry the LOG_SPAN call.
```
HARD STOP.

### Step 2.9: Return Result

Return a structured result:

```json
{
  "status": "ok",
  "event_type": "<event_type>",
  "span_id": "<span_id>",
  "trace_id": "<trace_id>",
  "ledger_path": "<ledger_path>"
}
```
