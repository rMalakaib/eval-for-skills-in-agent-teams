> Detailed reference for eval-instrumentation. See [SKILL.md](../SKILL.md) for overview.

# ACTION 1: START_TRACE

## Purpose

Initialize a new trace session for this team member agent. Creates the ledger file, generates identifiers, and pushes a START event to the orchestrator inbox.

## Required Parameters

| Parameter | Type | Description |
|---|---|---|
| `action` | string | Must be `"START_TRACE"` |

## Optional Parameters

| Parameter | Type | Default | Description |
|---|---|---|---|
| `agent_id_override` | string | null | Explicit agent ID. If provided, takes highest priority. |
| `trace_root` | string | `/mnt/user-data/outputs/trace` | Override the default trace root directory. |

## Step-by-Step Execution

### Step 1.1: Read Configuration

Read the secrets file to get configuration values:

```bash
source TRACE_ROOT/config/secrets.env 2>/dev/null || true
```

Extract these values (using the defaults shown if not present in the file):
- `LANGSMITH_API_KEY` -- warn if missing, but continue (export will be skipped at FINALIZE)
- `LANGSMITH_PROJECT` -- default: `"default"`
- `LANGSMITH_ENDPOINT` -- default: `"https://api.smith.langchain.com"`
- `AGENT_ID` -- optional override from config
- `TRACE_STALE_THRESHOLD_HOURS` -- default: `4`

If the file does not exist at all, proceed with all defaults and issue a warning: `"[WARN] secrets.env not found at TRACE_ROOT/config/secrets.env. LangSmith export will be unavailable. Tracing will proceed locally."`

If `LANGSMITH_API_KEY` is missing or empty, issue a warning: `"[WARN] LANGSMITH_API_KEY is not set. Traces will be logged locally but will NOT be exported to LangSmith at FINALIZE_TRACE."` Continue execution -- this is not a fatal error.

CRITICAL: Never log, echo, or include the `LANGSMITH_API_KEY` value in any span, summary, output, or error message.

### Step 1.2: Resolve Agent ID

Resolve the agent identity using this strict priority order:

1. **Explicit override parameter:** If `agent_id_override` was passed to this action, use it.
2. **Config file:** If `AGENT_ID` is set in `secrets.env`, use it.
3. **Environment inference:** Run the following to attempt to detect an identity:
   ```bash
   whoami 2>/dev/null || echo ""
   ```
   If `whoami` returns a non-empty string, use it as the agent_id.
4. **Hash fallback:** If all of the above fail, generate a hash-based anonymous ID:
   ```bash
   echo "anon-$(date +%s)-$(head -c 8 /dev/urandom | xxd -p)" | tr -d '\n'
   ```

The resolved `AGENT_ID` must be a non-empty string containing only alphanumeric characters, hyphens, and underscores. If the resolved value contains other characters, sanitize by replacing them with hyphens.

Store the resolved value as `AGENT_ID` for the remainder of this action.

### Step 1.3: Detect and Handle Stale Ledger

Before creating a new ledger, check if one already exists for this agent:

```bash
LEDGER_PATH="TRACE_ROOT/agents/${AGENT_ID}/current_trace.jsonl"
test -f "$LEDGER_PATH" && echo "EXISTS" || echo "EMPTY"
```

**If the file does NOT exist:** Proceed to Step 1.4. State is EMPTY.

**If the file EXISTS:** Check whether it is stale or active.

1. Check for a FINALIZE event in the existing ledger:
   ```bash
   grep -c '"event_type":"finalize"' "$LEDGER_PATH" 2>/dev/null || echo "0"
   ```
   If the count is > 0, the ledger is in FINALIZED state (not yet archived). This is an error. Return:
   ```
   ERROR: Ledger at <LEDGER_PATH> is in FINALIZED state (has a finalize event but was not archived). Run FINALIZE_TRACE to complete archival, or manually move the file to quarantine before starting a new trace.
   ```
   HARD STOP. Do not proceed.

2. If no FINALIZE event, read the last event timestamp:
   ```bash
   tail -1 "$LEDGER_PATH" | python3 -c "import sys,json; d=json.load(sys.stdin); print(d.get('timestamp', d.get('created_at', '')))"
   ```

3. Compare the last event timestamp to now. If the difference exceeds `TRACE_STALE_THRESHOLD_HOURS` (default 4 hours):
   - The ledger is STALE. Quarantine it:
     ```bash
     TRACE_ID_OLD=$(head -1 "$LEDGER_PATH" | python3 -c "import sys,json; print(json.load(sys.stdin)['trace_id'])")
     mkdir -p "TRACE_ROOT/quarantine"
     mv "$LEDGER_PATH" "TRACE_ROOT/quarantine/${TRACE_ID_OLD}_stale.jsonl"
     ```
   - Issue warning: `"[WARN] Stale ledger detected for agent <AGENT_ID>. Trace <TRACE_ID_OLD> quarantined to TRACE_ROOT/quarantine/<TRACE_ID_OLD>_stale.jsonl. Starting fresh."`
   - Proceed to Step 1.4.

4. If the difference is LESS than `TRACE_STALE_THRESHOLD_HOURS`:
   - The ledger is ACTIVE. Another trace is in progress. Return error:
     ```
     ERROR: Active ledger exists at <LEDGER_PATH> for agent <AGENT_ID>. The existing trace <TRACE_ID_OLD> was last written to <LAST_TIMESTAMP>. Either call RESUME_TRACE to continue this trace, or call FINALIZE_TRACE to close it before starting a new one.
     ```
   - HARD STOP. Do not proceed.

### Step 1.4: Generate Identifiers

Generate the trace ID and root span ID:

```bash
TRACE_ID="trace-$(python3 -c "import uuid; print(str(uuid.uuid4()))")"
ROOT_SPAN_ID="span-$(python3 -c "import uuid; print(str(uuid.uuid4())[:8])")"
CREATED_AT="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
```

Store these values:
- `TRACE_ID` -- unique trace identifier (format: `trace-<uuid>`)
- `ROOT_SPAN_ID` -- root span identifier (format: `span-<8-char-uuid-prefix>`)
- `CREATED_AT` -- ISO 8601 UTC timestamp

### Step 1.5: Create Directory and Write Ledger Header

```bash
mkdir -p "TRACE_ROOT/agents/${AGENT_ID}"
```

Write the header line as the first line of the ledger. This MUST be valid JSON conforming to the LedgerHeader schema:

```bash
echo '{"schema_version":"1.0","trace_id":"'"${TRACE_ID}"'","agent_id":"'"${AGENT_ID}"'","created_at":"'"${CREATED_AT}"'"}' > "TRACE_ROOT/agents/${AGENT_ID}/current_trace.jsonl"
```

Verify the write succeeded:

```bash
test -f "TRACE_ROOT/agents/${AGENT_ID}/current_trace.jsonl" && echo "OK" || echo "FAIL"
```

If FAIL: Return error `"ERROR: Failed to create ledger file at <path>. Check filesystem permissions."` HARD STOP.

### Step 1.6: Push START Event to Orchestrator Inbox

Push a START event to the shared orchestrator inbox. This tells the orchestrator that this agent has begun a trace session.

```bash
echo '{"event_type":"span_start","span_id":"'"${ROOT_SPAN_ID}"'","skill_name":"__root__","agent_id":"'"${AGENT_ID}"'","timestamp":"'"${CREATED_AT}"'","trace_id":"'"${TRACE_ID}"'"}' >> "TRACE_ROOT/orchestrator_inbox.jsonl"
```

If the inbox file does not exist yet, this command creates it. Verify:

```bash
test -f "TRACE_ROOT/orchestrator_inbox.jsonl" && echo "OK" || echo "FAIL"
```

If FAIL: Issue warning `"[WARN] Failed to write START event to orchestrator inbox. The orchestrator will not be aware of this trace session. Ledger logging will continue."` This is a warning, not a fatal error -- the agent's own ledger is authoritative.

### Step 1.7: Build and Return the Trace Context Block

Construct the 6-field trace context block. This block is the return value of START_TRACE and MUST be passed to all subsequent skill invocations.

```json
{
  "trace_id": "<TRACE_ID>",
  "agent_id": "<AGENT_ID>",
  "parent_span_id": "<ROOT_SPAN_ID>",
  "span_id": "<ROOT_SPAN_ID>",
  "ledger_path": "TRACE_ROOT/agents/<AGENT_ID>/current_trace.jsonl",
  "inbox_path": "TRACE_ROOT/orchestrator_inbox.jsonl"
}
```

All six fields MUST be present and non-null. Return this block to the caller.

### State After START_TRACE

- Ledger state: **ACTIVE**
- Ledger file exists at `TRACE_ROOT/agents/<AGENT_ID>/current_trace.jsonl`
- Ledger contains exactly one line (the header)
- Orchestrator inbox contains a `span_start` event for `__root__`
- Trace context block is available for use
