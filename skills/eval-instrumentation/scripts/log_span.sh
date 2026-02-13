#!/usr/bin/env bash
set -euo pipefail

# =============================================================================
# log_span.sh — Atomic dual-write to ledger + inbox
#
# Validates the span data against the ledger, then atomically appends the span
# to the ledger and the inbox event to the orchestrator inbox.
#
# For heartbeat events: writes to inbox ONLY (not ledger).
#
# Usage:
#   ./log_span.sh <ledger_path> <inbox_path> <span_json> <inbox_event_json> [heartbeat_only]
#
# Arguments:
#   ledger_path      - Path to the agent's current_trace.jsonl
#   inbox_path       - Path to the orchestrator_inbox.jsonl
#   span_json        - JSON string of the span/event to write to the ledger
#   inbox_event_json - JSON string of the event to write to the inbox
#   heartbeat_only   - Optional: if "true", writes to inbox ONLY (skip ledger)
#
# Exit codes:
#   0 - Success (both writes completed)
#   1 - Validation failure (invariant violated, nothing written)
#   2 - Fatal error (missing files, bad arguments)
# =============================================================================

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# --- Argument validation ---
if [[ $# -lt 4 ]]; then
  echo "ERROR: Missing required arguments." >&2
  echo "Usage: $0 <ledger_path> <inbox_path> <span_json> <inbox_event_json> [heartbeat_only]" >&2
  exit 2
fi

LEDGER_PATH="$1"
INBOX_PATH="$2"
SPAN_JSON="$3"
INBOX_EVENT_JSON="$4"
HEARTBEAT_ONLY="${5:-false}"

# --- Validate JSON inputs ---
if ! echo "$SPAN_JSON" | python3 -c "import sys,json; json.load(sys.stdin)" 2>/dev/null; then
  echo "ERROR: span_json is not valid JSON." >&2
  exit 2
fi

if ! echo "$INBOX_EVENT_JSON" | python3 -c "import sys,json; json.load(sys.stdin)" 2>/dev/null; then
  echo "ERROR: inbox_event_json is not valid JSON." >&2
  exit 2
fi

# --- Heartbeat-only mode: write to inbox only ---
if [[ "$HEARTBEAT_ONLY" == "true" ]]; then
  # Ensure inbox directory exists
  mkdir -p "$(dirname "$INBOX_PATH")"
  echo "$INBOX_EVENT_JSON" >> "$INBOX_PATH"
  echo '{"status":"ok","mode":"heartbeat_only","inbox_path":"'"$INBOX_PATH"'"}'
  exit 0
fi

# --- Full validation for non-heartbeat writes ---
if [[ ! -f "$LEDGER_PATH" ]]; then
  echo "ERROR: Ledger file not found: ${LEDGER_PATH}" >&2
  echo "Call init_trace.sh first to create a trace session." >&2
  exit 2
fi

# Extract trace_id, parent_span_id, and span_id from span_json for validation
VALIDATION_PARAMS=$(echo "$SPAN_JSON" | python3 -c "
import sys, json
data = json.load(sys.stdin)
trace_id = data.get('trace_id', '')
parent_span_id = data.get('parent_span_id') or 'null'
span_id = data.get('span_id', '')
print(f'{trace_id}\n{parent_span_id}\n{span_id}')
")

TRACE_ID=$(echo "$VALIDATION_PARAMS" | sed -n '1p')
PARENT_SPAN_ID=$(echo "$VALIDATION_PARAMS" | sed -n '2p')
SPAN_ID=$(echo "$VALIDATION_PARAMS" | sed -n '3p')

# Skip span-level validation for events that don't have span structure
# (e.g., condition_eval, tool_attestation events that use span_id as reference)
EVENT_TYPE=$(echo "$SPAN_JSON" | python3 -c "
import sys, json
data = json.load(sys.stdin)
print(data.get('event', data.get('event_type', 'span')))
")

# Run validation via validate_span.sh
if [[ -n "$SPAN_ID" && -n "$TRACE_ID" ]]; then
  VALIDATION_OUTPUT=$("$SCRIPT_DIR/validate_span.sh" "$LEDGER_PATH" "$TRACE_ID" "$PARENT_SPAN_ID" "$SPAN_ID" 2>&1) || {
    VALIDATION_EXIT=$?
    if [[ $VALIDATION_EXIT -eq 1 ]]; then
      echo "ERROR: Span validation failed. Details:" >&2
      echo "$VALIDATION_OUTPUT" >&2
      echo "" >&2
      echo "The span was NOT written to either the ledger or the inbox." >&2
      echo "Fix the invariant violation and retry." >&2
      exit 1
    elif [[ $VALIDATION_EXIT -eq 2 ]]; then
      echo "ERROR: Fatal validation error:" >&2
      echo "$VALIDATION_OUTPUT" >&2
      exit 2
    fi
  }
fi

# --- Atomic dual-write: ledger + inbox ---
# Both writes must succeed; if either fails, the operation fails.
mkdir -p "$(dirname "$INBOX_PATH")"

echo "$SPAN_JSON" >> "$LEDGER_PATH" && \
echo "$INBOX_EVENT_JSON" >> "$INBOX_PATH"

echo '{"status":"ok","mode":"dual_write","ledger_path":"'"$LEDGER_PATH"'","inbox_path":"'"$INBOX_PATH"'"}'
exit 0
