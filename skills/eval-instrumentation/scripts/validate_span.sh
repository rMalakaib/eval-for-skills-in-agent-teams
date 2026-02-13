#!/usr/bin/env bash
set -euo pipefail

# =============================================================================
# validate_span.sh — Pre-write span validation
#
# Checks all invariants before a span is written to the ledger:
#   - trace_id matches ledger header
#   - parent_span_id exists in the ledger
#   - span_id is not a duplicate
#   - schema_version is compatible
#
# Usage:
#   ./validate_span.sh <ledger_path> <trace_id> <parent_span_id> <span_id>
#
# Arguments:
#   ledger_path    - Path to the agent's current_trace.jsonl
#   trace_id       - The trace_id to validate against
#   parent_span_id - The parent span ID (use "null" for root spans)
#   span_id        - The span ID to check for duplicates
#
# Output (stdout):
#   JSON object with validation result:
#   { "valid": true/false, "errors": [...] }
#
# Exit codes:
#   0 - All validations pass
#   1 - One or more validations failed (details in stdout JSON)
#   2 - Fatal error (missing ledger, bad arguments)
# =============================================================================

EXPECTED_SCHEMA_VERSION="1.0"

# --- Argument validation ---
if [[ $# -lt 4 ]]; then
  echo '{"valid":false,"errors":["Missing required arguments. Usage: validate_span.sh <ledger_path> <trace_id> <parent_span_id> <span_id>"]}' >&2
  exit 2
fi

LEDGER_PATH="$1"
TRACE_ID="$2"
PARENT_SPAN_ID="$3"
SPAN_ID="$4"

# --- Check ledger exists ---
if [[ ! -f "$LEDGER_PATH" ]]; then
  echo '{"valid":false,"errors":["Ledger file not found: '"$LEDGER_PATH"'"]}'
  exit 2
fi

# --- Read and parse ledger header (first line) ---
HEADER_LINE=$(head -1 "$LEDGER_PATH")

if [[ -z "$HEADER_LINE" ]]; then
  echo '{"valid":false,"errors":["Ledger file is empty — no header line found"]}'
  exit 2
fi

# --- Run all validations via python for reliable JSON parsing ---
python3 -c "
import json
import sys

errors = []
ledger_path = '$LEDGER_PATH'
expected_trace_id = '$TRACE_ID'
parent_span_id = '$PARENT_SPAN_ID'
span_id = '$SPAN_ID'
expected_schema = '$EXPECTED_SCHEMA_VERSION'

# Read the full ledger
try:
    with open(ledger_path, 'r') as f:
        lines = f.readlines()
except Exception as e:
    print(json.dumps({'valid': False, 'errors': [f'Failed to read ledger: {e}']}))
    sys.exit(2)

if not lines:
    print(json.dumps({'valid': False, 'errors': ['Ledger file is empty']}))
    sys.exit(2)

# Parse header
try:
    header = json.loads(lines[0])
except json.JSONDecodeError as e:
    print(json.dumps({'valid': False, 'errors': [f'Invalid JSON in ledger header: {e}']}))
    sys.exit(2)

# Check 1: schema_version compatibility
ledger_schema = header.get('schema_version', '')
if not ledger_schema.startswith(expected_schema.split('.')[0] + '.'):
    errors.append(
        f'Schema version mismatch: ledger uses v{ledger_schema}, '
        f'but this tool expects v{expected_schema}. Aborting.'
    )

# Check 2: trace_id matches header
ledger_trace_id = header.get('trace_id', '')
if ledger_trace_id != expected_trace_id:
    errors.append(
        f'trace_id mismatch: provided \"{expected_trace_id}\" but '
        f'ledger header has \"{ledger_trace_id}\"'
    )

# Check 3: Check for FINALIZE event (trace already closed)
for line in lines[1:]:
    line = line.strip()
    if not line:
        continue
    try:
        entry = json.loads(line)
        if entry.get('event') == 'FINALIZE':
            errors.append('Trace has been finalized — cannot write new spans')
            break
    except json.JSONDecodeError:
        continue

# Parse all span events from ledger for parent/duplicate checks
span_ids_seen = set()
for line in lines[1:]:
    line = line.strip()
    if not line:
        continue
    try:
        entry = json.loads(line)
        # Collect all span_ids from span_start events and full span objects
        sid = entry.get('span_id')
        if sid:
            span_ids_seen.add(sid)
    except json.JSONDecodeError:
        continue

# Check 4: span_id is not a duplicate
if span_id in span_ids_seen:
    errors.append(f'Duplicate span_id: \"{span_id}\" already exists in the ledger')

# Check 5: parent_span_id exists (unless null/root)
if parent_span_id != 'null' and parent_span_id:
    # The root span from header or any logged span_id counts
    if parent_span_id not in span_ids_seen:
        errors.append(
            f'parent_span_id \"{parent_span_id}\" not found in ledger. '
            f'Known span_ids: {sorted(span_ids_seen) if span_ids_seen else \"(none)\"}'
        )

# Output result
result = {
    'valid': len(errors) == 0,
    'errors': errors
}
print(json.dumps(result, indent=2))
sys.exit(0 if result['valid'] else 1)
"
