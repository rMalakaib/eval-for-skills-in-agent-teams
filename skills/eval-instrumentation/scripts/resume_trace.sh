#!/usr/bin/env bash
set -euo pipefail

# =============================================================================
# resume_trace.sh — Rehydrate trace context from an existing ledger
#
# Reads the agent's current_trace.jsonl, verifies no FINALIZE event exists,
# walks span_start/span_end events to find the last open span, and outputs
# the reconstituted trace context block.
#
# Usage:
#   ./resume_trace.sh <agent_id> <trace_base_dir>
#
# Arguments:
#   agent_id       - Unique identifier for the team member agent
#   trace_base_dir - Base directory for trace data
#
# Output (stdout):
#   JSON trace context block:
#   {
#     "trace_id": "...",
#     "agent_id": "...",
#     "span_id": "<last open span or root>",
#     "parent_span_id": "...",
#     "ledger_path": "...",
#     "inbox_path": "..."
#   }
#
# Exit codes:
#   0 - Success, trace context output
#   1 - No active trace found (finalized or missing)
# =============================================================================

# --- Argument validation ---
if [[ $# -lt 2 ]]; then
  echo "ERROR: Missing required arguments." >&2
  echo "Usage: $0 <agent_id> <trace_base_dir>" >&2
  exit 1
fi

AGENT_ID="$1"
TRACE_BASE_DIR="$2"

LEDGER_PATH="${TRACE_BASE_DIR}/agents/${AGENT_ID}/current_trace.jsonl"
INBOX_PATH="${TRACE_BASE_DIR}/orchestrator_inbox.jsonl"

# --- Check ledger exists ---
if [[ ! -f "$LEDGER_PATH" ]]; then
  echo "ERROR: No active trace found for agent '${AGENT_ID}'." >&2
  echo "Ledger not found at: ${LEDGER_PATH}" >&2
  echo "Call START_TRACE to begin a new trace session." >&2
  exit 1
fi

# --- Read ledger and reconstitute trace context ---
python3 -c "
import json
import sys

ledger_path = '${LEDGER_PATH}'
inbox_path = '${INBOX_PATH}'
agent_id = '${AGENT_ID}'

try:
    with open(ledger_path, 'r') as f:
        lines = f.readlines()
except Exception as e:
    print(f'ERROR: Failed to read ledger: {e}', file=sys.stderr)
    sys.exit(1)

if not lines:
    print('ERROR: Ledger file is empty.', file=sys.stderr)
    sys.exit(1)

# Parse header
try:
    header = json.loads(lines[0])
except json.JSONDecodeError as e:
    print(f'ERROR: Invalid JSON in ledger header: {e}', file=sys.stderr)
    sys.exit(1)

trace_id = header.get('trace_id')
if not trace_id:
    print('ERROR: No trace_id found in ledger header.', file=sys.stderr)
    sys.exit(1)

# Check for FINALIZE event
for line in lines[1:]:
    line = line.strip()
    if not line:
        continue
    try:
        entry = json.loads(line)
        if entry.get('event') == 'FINALIZE':
            print('ERROR: Trace has been finalized. No active trace.', file=sys.stderr)
            print('Call START_TRACE to begin a new trace session.', file=sys.stderr)
            sys.exit(1)
    except json.JSONDecodeError:
        continue

# Walk span_start and span_end events to find open spans
# A span is 'open' if it has a span_start but no corresponding span_end
span_starts = {}   # span_id -> entry (ordered by appearance)
span_ends = set()  # set of span_ids that have been ended
root_span_id = None

for line in lines[1:]:
    line = line.strip()
    if not line:
        continue
    try:
        entry = json.loads(line)
    except json.JSONDecodeError:
        continue

    event_type = entry.get('event', entry.get('event_type', ''))
    sid = entry.get('span_id', '')

    if event_type == 'span_start' and sid:
        span_starts[sid] = entry
        if root_span_id is None:
            root_span_id = sid
    elif event_type == 'span_end' and sid:
        span_ends.add(sid)

# Find open spans (started but not ended)
open_spans = []
for sid in span_starts:
    if sid not in span_ends:
        open_spans.append(sid)

if open_spans:
    # Use the last (most recent) open span
    active_span_id = open_spans[-1]
    active_entry = span_starts[active_span_id]
    parent_span_id = active_entry.get('parent_span_id', root_span_id)
else:
    # All spans closed — use root span, team member is between skills
    active_span_id = root_span_id if root_span_id else 'unknown'
    parent_span_id = None

# Output trace context
context = {
    'trace_id': trace_id,
    'agent_id': agent_id,
    'span_id': active_span_id,
    'parent_span_id': parent_span_id,
    'ledger_path': ledger_path,
    'inbox_path': inbox_path
}
print(json.dumps(context, indent=2))
"
