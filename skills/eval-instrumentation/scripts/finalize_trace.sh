#!/usr/bin/env bash
set -euo pipefail

# =============================================================================
# finalize_trace.sh — Validate, archive, and clean up a trace
#
# Reads the full ledger and manifest, runs validation checks, auto-closes
# orphaned spans, builds a validation_summary, archives the ledger, and
# deletes the active ledger file.
#
# Usage:
#   ./finalize_trace.sh <agent_id> <trace_base_dir> <manifest_path>
#
# Arguments:
#   agent_id       - Unique identifier for the team member agent
#   trace_base_dir - Base directory for trace data
#   manifest_path  - Path to skill_manifest.json
#
# Output (stdout):
#   JSON validation_summary object
#
# Exit codes:
#   0 - Finalized successfully (even if warnings present)
#   1 - Fatal error (missing ledger, no active trace)
# =============================================================================

# --- Argument validation ---
if [[ $# -lt 3 ]]; then
  echo "ERROR: Missing required arguments." >&2
  echo "Usage: $0 <agent_id> <trace_base_dir> <manifest_path>" >&2
  exit 1
fi

AGENT_ID="$1"
TRACE_BASE_DIR="$2"
MANIFEST_PATH="$3"

LEDGER_PATH="${TRACE_BASE_DIR}/agents/${AGENT_ID}/current_trace.jsonl"

# --- Check ledger exists ---
if [[ ! -f "$LEDGER_PATH" ]]; then
  echo "ERROR: No active trace found for agent '${AGENT_ID}'." >&2
  echo "Ledger not found at: ${LEDGER_PATH}" >&2
  exit 1
fi

# --- Check manifest exists (warn but don't fail if missing) ---
MANIFEST_EXISTS="True"
if [[ ! -f "$MANIFEST_PATH" ]]; then
  echo "WARNING: Manifest not found at: ${MANIFEST_PATH}. Skipping manifest validation." >&2
  MANIFEST_EXISTS="False"
fi

# --- Run full validation and finalization via python ---
python3 -c "
import json
import sys
import os
import shutil
from datetime import datetime, timezone

ledger_path = '${LEDGER_PATH}'
trace_base_dir = '${TRACE_BASE_DIR}'
agent_id = '${AGENT_ID}'
manifest_path = '${MANIFEST_PATH}'
manifest_exists = ${MANIFEST_EXISTS}

# ---- Read ledger ----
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

trace_id = header.get('trace_id', 'unknown')

# Check for existing FINALIZE event
for line in lines[1:]:
    line = line.strip()
    if not line:
        continue
    try:
        entry = json.loads(line)
        if entry.get('event') == 'FINALIZE':
            print('ERROR: Trace already finalized.', file=sys.stderr)
            sys.exit(1)
    except json.JSONDecodeError:
        continue

# ---- Parse all events from ledger ----
events = []
for line in lines[1:]:
    line = line.strip()
    if not line:
        continue
    try:
        entry = json.loads(line)
        events.append(entry)
    except json.JSONDecodeError:
        continue

# ---- Categorize events ----
span_starts = {}      # span_id -> event
span_ends = {}        # span_id -> event
tool_calls = []       # list of tool_call events
attestations = {}     # span_id -> attestation event
condition_evals = []  # list of condition_eval events
errors_list = []      # list of error events

for evt in events:
    etype = evt.get('event', evt.get('event_type', ''))
    sid = evt.get('span_id', '')

    if etype == 'span_start' and sid:
        span_starts[sid] = evt
    elif etype == 'span_end' and sid:
        span_ends[sid] = evt
    elif etype == 'tool_call':
        tool_calls.append(evt)
    elif etype == 'tool_attestation' and sid:
        attestations[sid] = evt
    elif etype == 'condition_eval':
        condition_evals.append(evt)
    elif etype == 'error':
        errors_list.append(evt)

# ---- Find orphaned spans (started but not ended) ----
orphaned_spans = []
now_iso = datetime.now(timezone.utc).strftime('%Y-%m-%dT%H:%M:%SZ')

for sid, start_evt in span_starts.items():
    if sid not in span_ends:
        orphaned_spans.append(sid)
        # Auto-close the orphaned span
        auto_close = {
            'event': 'span_end',
            'span_id': sid,
            'trace_id': trace_id,
            'status': 'orphaned',
            'end_time': now_iso,
            'auto_closed': True,
            'reason': 'Auto-closed at FINALIZE_TRACE: no matching span_end found'
        }
        # Append to ledger content (will be written to archive)
        events.append(auto_close)
        span_ends[sid] = auto_close

# ---- Read manifest for cross-reference validation ----
manifest = None
manifest_warnings = []
manifest_errors = []

if manifest_exists:
    try:
        with open(manifest_path, 'r') as f:
            manifest = json.load(f)
    except Exception as e:
        manifest_warnings.append(f'Failed to read manifest: {e}')

# ---- Attestation cross-reference ----
attestation_results = []
if manifest and 'skills' in manifest:
    skills = manifest['skills']
    for sid, start_evt in span_starts.items():
        skill_name = start_evt.get('name', start_evt.get('skill_name', ''))
        if not skill_name or skill_name not in skills:
            continue

        skill_def = skills[skill_name]
        expected_tools = {t['tool_name'] for t in skill_def.get('tool_usage', [])
                         if t.get('necessity') == 'always'}

        # Get attested tools
        attest = attestations.get(sid, {})
        attested_tools = set(attest.get('tools_called', []))

        # Get tool spans under this skill span
        span_tool_calls = set()
        for tc in tool_calls:
            if tc.get('parent_span_id') == sid:
                span_tool_calls.add(tc.get('name', tc.get('tool_name', '')))

        # Cross-reference: manifest vs attestation vs spans
        result = {
            'span_id': sid,
            'skill_name': skill_name,
            'expected_always': sorted(expected_tools),
            'attested': sorted(attested_tools),
            'span_logged': sorted(span_tool_calls),
            'issues': []
        }

        for tool in expected_tools:
            in_spans = tool in span_tool_calls
            in_attest = tool in attested_tools
            if not in_spans and not in_attest:
                result['issues'].append({
                    'tool': tool,
                    'diagnosis': 'missing_never_called',
                    'severity': 'error'
                })
            elif not in_spans and in_attest:
                result['issues'].append({
                    'tool': tool,
                    'diagnosis': 'logging_hook_dropped',
                    'severity': 'warning'
                })
            elif in_spans and not in_attest:
                result['issues'].append({
                    'tool': tool,
                    'diagnosis': 'attestation_incomplete',
                    'severity': 'warning'
                })

        # Check for three-way conflicts
        all_tools = expected_tools | attested_tools | span_tool_calls
        for tool in all_tools:
            in_manifest = tool in expected_tools
            in_spans = tool in span_tool_calls
            in_attest = tool in attested_tools
            if in_manifest != in_spans and in_spans != in_attest and in_manifest != in_attest:
                result['issues'].append({
                    'tool': tool,
                    'diagnosis': 'three_way_conflict',
                    'severity': 'escalation',
                    'manifest': in_manifest,
                    'spans': in_spans,
                    'attestation': in_attest
                })

        if result['issues']:
            attestation_results.append(result)

# ---- Build validation_summary ----
validation_summary = {
    'trace_id': trace_id,
    'agent_id': agent_id,
    'finalized_at': now_iso,
    'total_spans': len(span_starts),
    'completed_spans': sum(1 for sid in span_starts if sid in span_ends
                          and span_ends[sid].get('status') != 'orphaned'),
    'orphaned_spans': len(orphaned_spans),
    'orphaned_span_ids': orphaned_spans,
    'error_spans': sum(1 for sid, evt in span_ends.items()
                       if evt.get('status') == 'error'),
    'skipped_spans': sum(1 for sid, evt in span_ends.items()
                         if evt.get('status') == 'skipped'),
    'tool_call_count': len(tool_calls),
    'attestation_count': len(attestations),
    'condition_eval_count': len(condition_evals),
    'error_event_count': len(errors_list),
    'attestation_issues': attestation_results,
    'manifest_warnings': manifest_warnings,
    'manifest_errors': manifest_errors,
    'status': 'clean' if not orphaned_spans and not attestation_results and not manifest_errors
              else 'issues_found'
}

# ---- Write FINALIZE event to ledger ----
finalize_event = {
    'event': 'FINALIZE',
    'trace_id': trace_id,
    'agent_id': agent_id,
    'timestamp': now_iso,
    'validation_summary': validation_summary
}

try:
    with open(ledger_path, 'a') as f:
        # Write any auto-close events
        for sid in orphaned_spans:
            auto_evt = {
                'event': 'span_end',
                'span_id': sid,
                'trace_id': trace_id,
                'status': 'orphaned',
                'end_time': now_iso,
                'auto_closed': True
            }
            f.write(json.dumps(auto_evt, separators=(',', ':')) + '\n')
        # Write FINALIZE event
        f.write(json.dumps(finalize_event, separators=(',', ':')) + '\n')
except Exception as e:
    print(f'ERROR: Failed to write FINALIZE event: {e}', file=sys.stderr)
    sys.exit(1)

# ---- Archive the ledger ----
archive_dir = os.path.join(trace_base_dir, 'archive', agent_id, trace_id)
os.makedirs(archive_dir, exist_ok=True)
archive_path = os.path.join(archive_dir, 'trace.jsonl')

try:
    shutil.copy2(ledger_path, archive_path)
except Exception as e:
    print(f'WARNING: Failed to archive ledger: {e}', file=sys.stderr)
    # Don't fail the finalization — the ledger still has the FINALIZE event

# ---- Delete active ledger ----
try:
    os.remove(ledger_path)
except Exception as e:
    print(f'WARNING: Failed to delete active ledger: {e}', file=sys.stderr)

# ---- Output validation_summary ----
print(json.dumps(validation_summary, indent=2))
"
