#!/usr/bin/env bash
set -euo pipefail

# =============================================================================
# init_trace.sh — Initialize a new trace for an agent
#
# Creates a new trace session: generates TRACE_ID, root span_id, creates the
# agent directory, writes the ledger header, and handles stale ledger detection.
#
# Usage:
#   ./init_trace.sh <agent_id> <trace_base_dir>
#
# Arguments:
#   agent_id       - Unique identifier for the team member agent
#   trace_base_dir - Base directory for trace data (e.g. /path/to/trace)
#
# Output (stdout):
#   JSON object with trace context:
#   {
#     "trace_id": "...",
#     "agent_id": "...",
#     "span_id": "span-...",
#     "parent_span_id": null,
#     "ledger_path": "...",
#     "inbox_path": "..."
#   }
#
# Exit codes:
#   0 - Success
#   1 - Invalid arguments or fatal error
# =============================================================================

SCHEMA_VERSION="1.0"

# --- Argument validation ---
if [[ $# -lt 2 ]]; then
  echo "ERROR: Missing required arguments." >&2
  echo "Usage: $0 <agent_id> <trace_base_dir>" >&2
  exit 1
fi

AGENT_ID="$1"
TRACE_BASE_DIR="$2"

if [[ -z "$AGENT_ID" ]]; then
  echo "ERROR: agent_id cannot be empty." >&2
  exit 1
fi

if [[ -z "$TRACE_BASE_DIR" ]]; then
  echo "ERROR: trace_base_dir cannot be empty." >&2
  exit 1
fi

# --- Generate unique identifiers ---
# TRACE_ID: full UUID
TRACE_ID="$(uuidgen | tr '[:upper:]' '[:lower:]')"

# Root span_id: span-<8 char short uuid>
SHORT_UUID="$(uuidgen | tr '[:upper:]' '[:lower:]' | cut -c1-8)"
ROOT_SPAN_ID="span-${SHORT_UUID}"

# --- Derive paths ---
AGENT_DIR="${TRACE_BASE_DIR}/agents/${AGENT_ID}"
LEDGER_PATH="${AGENT_DIR}/current_trace.jsonl"
INBOX_PATH="${TRACE_BASE_DIR}/orchestrator_inbox.jsonl"

# --- Stale ledger detection and quarantine ---
if [[ -f "$LEDGER_PATH" ]]; then
  # Check if the existing ledger has a FINALIZE event
  # If not, it's a stale/orphaned trace that never completed
  FINALIZED=$(grep -c '"event"[[:space:]]*:[[:space:]]*"FINALIZE"' "$LEDGER_PATH" 2>/dev/null || true)

  if [[ "$FINALIZED" -eq 0 ]]; then
    # Stale ledger detected — quarantine it
    STALE_TIMESTAMP="$(date -u +%Y%m%dT%H%M%SZ)"

    # Try to extract the old trace_id from the header for the quarantine dir name
    OLD_TRACE_ID=$(head -1 "$LEDGER_PATH" 2>/dev/null | python3 -c "
import sys, json
try:
    data = json.load(sys.stdin)
    print(data.get('trace_id', 'unknown'))
except:
    print('unknown')
" 2>/dev/null || echo "unknown")

    QUARANTINE_DIR="${TRACE_BASE_DIR}/quarantine/${AGENT_ID}/${OLD_TRACE_ID}_${STALE_TIMESTAMP}"
    mkdir -p "$QUARANTINE_DIR"
    mv "$LEDGER_PATH" "${QUARANTINE_DIR}/stale_trace.jsonl"

    echo "WARNING: Stale ledger detected for agent '${AGENT_ID}'. Quarantined to: ${QUARANTINE_DIR}" >&2
  else
    # Already finalized — move to archive instead
    OLD_TRACE_ID=$(head -1 "$LEDGER_PATH" 2>/dev/null | python3 -c "
import sys, json
try:
    data = json.load(sys.stdin)
    print(data.get('trace_id', 'unknown'))
except:
    print('unknown')
" 2>/dev/null || echo "unknown")

    ARCHIVE_DIR="${TRACE_BASE_DIR}/archive/${AGENT_ID}/${OLD_TRACE_ID}"
    mkdir -p "$ARCHIVE_DIR"
    mv "$LEDGER_PATH" "${ARCHIVE_DIR}/trace.jsonl"

    echo "INFO: Previous finalized ledger archived to: ${ARCHIVE_DIR}" >&2
  fi
fi

# --- Create agent directory ---
mkdir -p "$AGENT_DIR"

# --- Create inbox directory if needed ---
mkdir -p "$(dirname "$INBOX_PATH")"

# --- Write ledger header ---
CREATED_AT="$(date -u +%Y-%m-%dT%H:%M:%SZ)"

HEADER=$(python3 -c "
import json
header = {
    'schema_version': '${SCHEMA_VERSION}',
    'trace_id': '${TRACE_ID}',
    'agent_id': '${AGENT_ID}',
    'created_at': '${CREATED_AT}'
}
print(json.dumps(header, separators=(',', ':')))")

echo "$HEADER" > "$LEDGER_PATH"

# --- Output trace context JSON ---
python3 -c "
import json
context = {
    'trace_id': '${TRACE_ID}',
    'agent_id': '${AGENT_ID}',
    'span_id': '${ROOT_SPAN_ID}',
    'parent_span_id': None,
    'ledger_path': '${LEDGER_PATH}',
    'inbox_path': '${INBOX_PATH}'
}
print(json.dumps(context, indent=2))"
