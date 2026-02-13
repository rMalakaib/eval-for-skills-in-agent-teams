> Detailed reference for eval-instrumentation. See [SKILL.md](../SKILL.md) for overview.

# ACTION 4: FINALIZE_TRACE

## Purpose

Close this agent's trace session. Validate the ledger against the skill manifest with full attestation cross-reference. Export to LangSmith if the API key is available. Archive the ledger. Return the ledger to EMPTY state.

## Required Parameters

| Parameter | Type | Description |
|---|---|---|
| `action` | string | Must be `"FINALIZE_TRACE"` |
| `agent_id` | string | The agent ID |
| `trace_id` | string | The trace ID |
| `ledger_path` | string | Path to the agent's ledger file |

## Optional Parameters

| Parameter | Type | Default | Description |
|---|---|---|---|
| `inbox_path` | string | `TRACE_ROOT/orchestrator_inbox.jsonl` | Path to orchestrator inbox |
| `trace_root` | string | `/mnt/user-data/outputs/trace` | Override trace root |

## Step-by-Step Execution

### Step 4.1: Read the Full Ledger

```bash
cat "<ledger_path>"
```

Parse every line as JSON. If any line fails to parse:
- Record the line number and raw content.
- Return error:
  ```
  ERROR: Ledger at <ledger_path> contains corrupted data at line <N>. Content: <first 100 chars of line>. Quarantine the ledger and start fresh.
  Quarantine command: mkdir -p TRACE_ROOT/quarantine && mv "<ledger_path>" "TRACE_ROOT/quarantine/<trace_id>_corrupt.jsonl"
  ```
  HARD STOP.

Validate the header (first line):
- `schema_version` must be `"1.0"`
- `trace_id` must match the provided `trace_id`
- `agent_id` must match the provided `agent_id`

If any mismatch: HARD STOP with descriptive error.

### Step 4.2: Auto-Close Orphaned Spans

Walk the ledger events:
- Collect all `span_start` events (set of span_ids that have been started)
- Collect all `span_end` events (set of span_ids that have been ended)
- Compute `orphaned_spans = started_spans - ended_spans`

For each orphaned span_id, append a synthetic `span_end` to the ledger:

```bash
FINALIZE_TS="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
```

For each orphaned span:
```bash
echo '{"span_id":"<orphaned_span_id>","parent_span_id":"<parent_from_start>","trace_id":"<trace_id>","type":"<type_from_start>","name":"<name_from_start>","status":"orphaned","start_time":"<start_time_from_start>","end_time":"'"${FINALIZE_TS}"'","duration_ms":null,"input":null,"output":{"summary":"Auto-closed by FINALIZE_TRACE: span_start logged but no span_end received.","byte_length":0,"hash":null},"error":"Orphaned span: span_start was logged but caller never logged span_end.","skip_reason":null,"condition_evals":null,"validation":null}' >> "<ledger_path>"
```

Record orphaned span_ids in a list: `orphaned_span_ids = [...]`

### Step 4.3: Read the Skill Manifest

```bash
cat "TRACE_ROOT/skill_manifest.json"
```

Parse the manifest JSON. If the file does not exist or fails to parse:
- Issue warning: `"[WARN] Skill manifest not found or invalid at TRACE_ROOT/skill_manifest.json. Validation will be skipped -- only structural checks will be performed."`
- Set `manifest_available = false`
- Skip to Step 4.5 (structural summary only)

If the manifest is available, set `manifest_available = true` and proceed.

### Step 4.4: Run Comprehensive Validation with Attestation Cross-Reference

This is the core validation logic. For each skill span in the ledger, cross-reference against THREE sources:

1. **Manifest**: What tools/skills are expected?
2. **Tool spans**: What tool calls were logged via batch checkpoints?
3. **Attestation**: What tools does the skill itself claim to have called?

#### Step 4.4.1: Collect Data from the Ledger

Walk the parsed ledger and build these data structures:

- `skill_spans`: List of all skill-type spans (type == "skill" or "nested-skill"), with their span_id, name, status, input, output
- `tool_spans`: Map from parent_span_id to list of tool names called under that span
- `attestations`: Map from span_id to the tool_attestation event (tools_called, tools_not_called)
- `condition_evals`: Map from condition_key to boolean value
- `all_tools_invoked`: Set of all tool names seen in tool_call events
- `all_skills_invoked`: Set of all skill names seen in skill-type spans

#### Step 4.4.2: Validate Each Skill Against the Manifest

For each skill in the manifest's `skills` object:

**A. Check `always` tools:**

For each tool in `tool_usage` where `necessity == "always"`:
1. Check if a tool_call span exists under this skill's span: look in `tool_spans[skill_span_id]` for the tool name
2. Check the attestation: look in `attestations[skill_span_id].tools_called` for the tool name

| Tool span exists | Attestation includes | Diagnosis | Severity |
|---|---|---|---|
| Yes | Yes | Correct | pass |
| No | Yes | Tool was called but logging hook dropped | warning (hook_drop) |
| No | No | Tool was never called -- real violation | error |
| Yes | No | Attestation incomplete | warning (attestation_gap) |

**B. Check `conditional` tools:**

For each tool in `tool_usage` where `necessity == "conditional"`:
1. Look up the `condition_key` in `condition_evals`
2. If `condition_key` was evaluated to `true`:
   - The tool SHOULD have been called. Apply the same 4-way check as `always` tools.
   - If not called (neither span nor attestation): error
3. If `condition_key` was evaluated to `false`:
   - The tool should NOT have been called. Its absence is correct.
   - If it WAS called: warning (unnecessary invocation)
4. If `condition_key` was never evaluated:
   - Warning: `"condition_key <key> was never evaluated for conditional tool <tool_name> in skill <skill_name>"`

**C. Check `fallback` tools:**

For each tool in `tool_usage` where `necessity == "fallback"`:
1. Look up the `condition_key` (which represents the primary path failure condition)
2. If the condition was `true` (primary path failed): the fallback tool SHOULD have been called
3. If the condition was `false` (primary path succeeded): the fallback tool should NOT have been called; its absence is the happy path

**D. Check for unexpected tools:**

For each tool_call span under this skill, check if the tool name appears in the manifest's `tool_usage` for this skill. If not:
- Flag as `unexpected_tool`: `"Tool <tool_name> was invoked in skill <skill_name> but is not in the manifest."`
- Cross-reference attestation: if attestation also lists the tool, it is confirmed unexpected.

**E. Check skill invocations:**

For each skill in `skill_invocations`:
- Apply the same `always`/`conditional`/`fallback` logic as tools
- Check if the invoked skill appears in `all_skills_invoked`

**F. Check for skipped `always` skills:**

If a skill span has `status == "skipped"` and the manifest says this skill's necessity is `always`:
- Flag as warning: `"Skill <skill_name> is marked 'always' in manifest but was skipped. skip_reason: <reason>"`
- Attach the skip_reason and condition_evals for human review

**G. Check for missing tool_attestation events:**

For each skill span, check if `attestations[span_id]` exists. If not:
- Flag as warning: `"Skill <skill_name> (span_id: <span_id>) did not produce a tool_attestation event. Attestation compliance issue."`

**H. Detect three-way conflicts:**

When all three sources disagree for a single tool on a single skill span:
- Manifest says one thing, tool spans say another, attestation says a third
- Flag as `three_way_conflict` with all three data points:
  ```json
  {
    "type": "three_way_conflict",
    "skill_name": "<name>",
    "tool_name": "<tool>",
    "manifest_says": "<necessity>",
    "tool_span_exists": <boolean>,
    "attestation_includes": <boolean>,
    "note": "All three sources disagree. Escalate to human review."
  }
  ```
- Three-way conflicts are NOT auto-resolved. They are escalated.

#### Step 4.4.3: Build the Validation Summary

Assemble the validation results:

```json
{
  "validation_summary": {
    "status": "<pass|warnings|errors|critical>",
    "skill_count": <number of skill spans>,
    "tool_count": <number of tool spans>,
    "skipped_count": <number of skipped skills>,
    "attestation_count": <number of skills with attestation events>,
    "hook_drop_count": <number of tools attested but not logged>,
    "orphaned_span_count": <number of orphaned spans auto-closed>,
    "total_duration_ms": <wall-clock from first event to last>,
    "errors": [<list of error objects>],
    "warnings": [<list of warning objects>],
    "three_way_conflicts": [<list of conflict objects>],
    "orphaned_spans": [<list of orphaned span_ids>]
  }
}
```

Status is determined by:
- `"pass"` -- no errors, no warnings, no conflicts
- `"warnings"` -- warnings present but no errors
- `"errors"` -- at least one error
- `"critical"` -- three-way conflicts present OR corrupted data detected

### Step 4.5: Read Configuration for Export

```bash
source TRACE_ROOT/config/secrets.env 2>/dev/null || true
```

Extract:
- `LANGSMITH_API_KEY`
- `LANGSMITH_PROJECT` (default: `"default"`)
- `LANGSMITH_ENDPOINT` (default: `"https://api.smith.langchain.com"`)

If `LANGSMITH_API_KEY` is missing or empty:
- Issue warning: `"[WARN] LANGSMITH_API_KEY not available. Skipping LangSmith export. The trace will still be archived locally."`
- Set `export_enabled = false`
- Skip to Step 4.8 (archive)

Otherwise, set `export_enabled = true`.

### Step 4.6: Convert Ledger to LangSmith RunCreate Objects

Map each ledger span to a LangSmith Run object. The mapping is:

| Ledger Field | LangSmith Run Field |
|---|---|
| `trace_id` | `session_name` (or top-level run `id`) |
| `span_id` | `id` (run ID) |
| `parent_span_id` | `parent_run_id` |
| `type: "skill"` | `run_type: "chain"` |
| `type: "tool_call"` | `run_type: "tool"` |
| `type: "nested-skill"` | `run_type: "chain"` |
| `name` | `name` |
| `start_time` | `start_time` |
| `end_time` | `end_time` |
| `input` | `inputs` dict |
| `output` | `outputs` dict |
| `status: "ok"` | no error |
| `status: "error"` | `error` field set |
| `status: "skipped"` | `outputs.skip_reason` set |
| `status: "orphaned"` | `error` = "Orphaned span" |

For the **top-level Run** (the root span), set metadata:

```json
{
  "metadata": {
    "agent_id": "<agent_id>",
    "validation_summary": <validation_summary_from_step_4.4.3>,
    "skill_count": <N>,
    "tool_count": <N>,
    "skipped_count": <N>,
    "attestation_count": <N>,
    "hook_drop_count": <N>,
    "total_duration_ms": <N>
  }
}
```

Build the list of RunCreate objects as a JSON array.

### Step 4.7: Post to LangSmith via API

Use curl to post each run. Post runs in parent-before-child order (the top-level run first, then its children in chronological order).

For each run:

```bash
curl -s -X POST "${LANGSMITH_ENDPOINT}/runs" \
  -H "Content-Type: application/json" \
  -H "x-api-key: ${LANGSMITH_API_KEY}" \
  -d '<run_create_json>'
```

Check the HTTP response code. If the response is not 2xx:
- Log warning: `"[WARN] LangSmith API returned status <code> for run <span_id>. Response: <body>"`
- Continue posting remaining runs -- partial export is better than none.

After posting all runs, attach the raw ledger as an artifact on the top-level run:

```bash
curl -s -X POST "${LANGSMITH_ENDPOINT}/runs/<root_span_id>/artifacts" \
  -H "x-api-key: ${LANGSMITH_API_KEY}" \
  -F "file=@<ledger_path>;type=application/jsonl;filename=trace_ledger.jsonl"
```

If any curl command fails entirely (connection error, timeout):
- Issue warning: `"[WARN] LangSmith export failed: <error>. The trace will still be archived locally. You can re-export later from the archive."`
- Set `export_status = "failed"`
- Continue to Step 4.8.

If all posts succeed:
- Set `export_status = "success"`

### Step 4.8: Push FINALIZE Event to Orchestrator Inbox

```bash
FINALIZE_TS="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
echo '{"event_type":"span_end","span_id":"<root_span_id>","skill_name":"__root__","agent_id":"<agent_id>","status":"<validation_status>","timestamp":"'"${FINALIZE_TS}"'","trace_id":"<trace_id>"}' >> "<inbox_path>"
```

### Step 4.9: Archive the Ledger

Copy the ledger to the archive directory, then delete the active ledger:

```bash
mkdir -p "TRACE_ROOT/archive/<agent_id>/<trace_id>"
cp "<ledger_path>" "TRACE_ROOT/archive/<agent_id>/<trace_id>/trace.jsonl"
rm "<ledger_path>"
```

Verify the archive:
```bash
test -f "TRACE_ROOT/archive/<agent_id>/<trace_id>/trace.jsonl" && echo "ARCHIVED" || echo "ARCHIVE_FAILED"
```

If ARCHIVE_FAILED:
- Return error: `"ERROR: Failed to archive ledger. The active ledger at <ledger_path> was NOT deleted. Manual intervention required."`
- Do NOT delete the active ledger if archival failed.

Verify the active ledger is gone:
```bash
test -f "<ledger_path>" && echo "STILL_EXISTS" || echo "CLEARED"
```

If STILL_EXISTS after the rm: issue warning but continue (the archive copy is the priority).

### Step 4.10: Return Result

Return the full FINALIZE_TRACE result:

```json
{
  "status": "ok",
  "trace_id": "<trace_id>",
  "agent_id": "<agent_id>",
  "validation_summary": <validation_summary>,
  "export_status": "<success|failed|skipped>",
  "archive_path": "TRACE_ROOT/archive/<agent_id>/<trace_id>/trace.jsonl",
  "ledger_state": "EMPTY"
}
```

### State After FINALIZE_TRACE

- Ledger state: **EMPTY** (active file deleted)
- Archive contains the completed trace at `TRACE_ROOT/archive/<agent_id>/<trace_id>/trace.jsonl`
- Orchestrator inbox contains the finalize event
- LangSmith has the trace (if export was enabled and succeeded)
