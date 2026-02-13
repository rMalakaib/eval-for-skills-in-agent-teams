#!/usr/bin/env bash
set -euo pipefail

# =============================================================================
# export_langsmith.sh — Export trace to LangSmith
#
# Parses a trace JSONL file, converts spans to LangSmith RunCreate API calls,
# maps parent_span_id to parent_run_id, and POSTs via curl. Attaches raw JSONL
# as an artifact.
#
# Usage:
#   ./export_langsmith.sh <trace_jsonl_path> <secrets_env_path>
#
# Arguments:
#   trace_jsonl_path - Path to the trace JSONL file (active or archived)
#   secrets_env_path - Path to secrets.env with LangSmith credentials
#
# Expected secrets.env keys:
#   LANGSMITH_API_KEY      - Required. LangSmith API key.
#   LANGSMITH_PROJECT      - Required. LangSmith project name.
#   LANGSMITH_ENDPOINT     - Optional. Defaults to https://api.smith.langchain.com
#
# Output (stdout):
#   JSON with export results or warning message
#
# Exit codes:
#   0 - Success (or graceful skip if no API key)
#   1 - Fatal error
# =============================================================================

# --- Argument validation ---
if [[ $# -lt 2 ]]; then
  echo "ERROR: Missing required arguments." >&2
  echo "Usage: $0 <trace_jsonl_path> <secrets_env_path>" >&2
  exit 1
fi

TRACE_JSONL_PATH="$1"
SECRETS_ENV_PATH="$2"

# --- Check trace file exists ---
if [[ ! -f "$TRACE_JSONL_PATH" ]]; then
  echo "ERROR: Trace JSONL file not found: ${TRACE_JSONL_PATH}" >&2
  exit 1
fi

# --- Parse secrets.env ---
LANGSMITH_API_KEY=""
LANGSMITH_PROJECT=""
LANGSMITH_ENDPOINT="https://api.smith.langchain.com"

if [[ -f "$SECRETS_ENV_PATH" ]]; then
  # Read key=value pairs, skip comments and blank lines
  while IFS='=' read -r key value; do
    # Trim whitespace and skip comments/blanks
    key="$(echo "$key" | xargs 2>/dev/null || true)"
    [[ -z "$key" || "$key" == \#* ]] && continue
    # Remove surrounding quotes from value
    value="$(echo "$value" | sed -e 's/^"//' -e 's/"$//' -e "s/^'//" -e "s/'$//" | xargs 2>/dev/null || true)"
    case "$key" in
      LANGSMITH_API_KEY)  LANGSMITH_API_KEY="$value" ;;
      LANGSMITH_PROJECT)  LANGSMITH_PROJECT="$value" ;;
      LANGSMITH_ENDPOINT) LANGSMITH_ENDPOINT="$value" ;;
    esac
  done < "$SECRETS_ENV_PATH"
else
  echo "WARNING: secrets.env not found at: ${SECRETS_ENV_PATH}" >&2
fi

# --- Graceful handling of missing API key ---
if [[ -z "$LANGSMITH_API_KEY" ]]; then
  echo '{"status":"skipped","reason":"LANGSMITH_API_KEY not found in secrets.env. Trace was logged locally but not exported to LangSmith.","trace_path":"'"$TRACE_JSONL_PATH"'"}'
  exit 0
fi

if [[ -z "$LANGSMITH_PROJECT" ]]; then
  echo "ERROR: LANGSMITH_PROJECT not set in secrets.env." >&2
  exit 1
fi

# --- Convert JSONL to LangSmith runs and POST ---
python3 -c "
import json
import sys
import subprocess
import uuid
from datetime import datetime, timezone

trace_path = '${TRACE_JSONL_PATH}'
api_key = '${LANGSMITH_API_KEY}'
project = '${LANGSMITH_PROJECT}'
endpoint = '${LANGSMITH_ENDPOINT}'.rstrip('/')

# Read the trace file
try:
    with open(trace_path, 'r') as f:
        lines = f.readlines()
except Exception as e:
    print(f'ERROR: Failed to read trace file: {e}', file=sys.stderr)
    sys.exit(1)

if not lines:
    print(json.dumps({'status': 'error', 'reason': 'Empty trace file'}))
    sys.exit(1)

# Parse header
try:
    header = json.loads(lines[0])
except json.JSONDecodeError as e:
    print(f'ERROR: Invalid header JSON: {e}', file=sys.stderr)
    sys.exit(1)

trace_id = header.get('trace_id', str(uuid.uuid4()))
agent_id = header.get('agent_id', 'unknown')

# Parse all events
events = []
for line in lines[1:]:
    line = line.strip()
    if not line:
        continue
    try:
        events.append(json.loads(line))
    except json.JSONDecodeError:
        continue

# Build span pairs: match span_start with span_end
span_starts = {}
span_ends = {}
tool_call_spans = []  # Full span objects (already have start+end)
validation_summary = None

for evt in events:
    etype = evt.get('event', evt.get('event_type', ''))
    sid = evt.get('span_id', '')

    if etype == 'span_start':
        span_starts[sid] = evt
    elif etype == 'span_end':
        span_ends[sid] = evt
    elif etype == 'FINALIZE':
        validation_summary = evt.get('validation_summary')

    # Check if it's a complete span object (has both start_time and end_time)
    if evt.get('start_time') and evt.get('end_time') and evt.get('type'):
        tool_call_spans.append(evt)

# Map span_id -> LangSmith run_id (UUID)
span_to_run = {}

# Generate a deterministic run_id for the trace itself (top-level run)
trace_run_id = str(uuid.uuid5(uuid.NAMESPACE_URL, f'trace:{trace_id}'))

# Process span_starts and create RunCreate objects
runs = []

# First pass: assign run_ids to all spans
all_span_ids = set(span_starts.keys())
for sid in all_span_ids:
    span_to_run[sid] = str(uuid.uuid5(uuid.NAMESPACE_URL, f'span:{trace_id}:{sid}'))

# Also assign run_ids for complete span objects
for span in tool_call_spans:
    sid = span.get('span_id', '')
    if sid and sid not in span_to_run:
        span_to_run[sid] = str(uuid.uuid5(uuid.NAMESPACE_URL, f'span:{trace_id}:{sid}'))

# Second pass: build RunCreate objects from span_start/span_end pairs
for sid, start_evt in span_starts.items():
    end_evt = span_ends.get(sid, {})

    run_id = span_to_run[sid]
    parent_sid = start_evt.get('parent_span_id')
    parent_run_id = span_to_run.get(parent_sid) if parent_sid else None

    # Determine run type
    span_type = start_evt.get('type', 'chain')
    run_type = 'tool' if span_type == 'tool_call' else 'chain'

    run = {
        'id': run_id,
        'name': start_evt.get('name', start_evt.get('skill_name', sid)),
        'run_type': run_type,
        'inputs': start_evt.get('input', {}),
        'outputs': end_evt.get('output', {}),
        'start_time': start_evt.get('start_time', start_evt.get('timestamp')),
        'end_time': end_evt.get('end_time', end_evt.get('timestamp')),
        'status': end_evt.get('status', 'ok') if end_evt else 'running',
        'error': end_evt.get('error'),
        'extra': {
            'metadata': {
                'agent_id': agent_id,
                'trace_id': trace_id,
                'span_id': sid,
                'span_type': span_type
            }
        },
        'session_name': project,
        'reference_example_id': None,
        'parent_run_id': parent_run_id
    }

    # Add validation info if present in end event
    if end_evt.get('validation'):
        run['extra']['metadata']['validation'] = end_evt['validation']

    runs.append(run)

# Third pass: build RunCreate objects from complete span objects (tool calls etc.)
for span in tool_call_spans:
    sid = span.get('span_id', '')
    if sid in span_starts:
        continue  # Already handled above

    run_id = span_to_run.get(sid, str(uuid.uuid4()))
    parent_sid = span.get('parent_span_id')
    parent_run_id = span_to_run.get(parent_sid) if parent_sid else None

    span_type = span.get('type', 'tool_call')
    run_type = 'tool' if span_type == 'tool_call' else 'chain'

    run = {
        'id': run_id,
        'name': span.get('name', sid),
        'run_type': run_type,
        'inputs': span.get('input', {}),
        'outputs': span.get('output', {}),
        'start_time': span.get('start_time'),
        'end_time': span.get('end_time'),
        'status': span.get('status', 'ok'),
        'error': span.get('error'),
        'extra': {
            'metadata': {
                'agent_id': agent_id,
                'trace_id': trace_id,
                'span_id': sid,
                'span_type': span_type
            }
        },
        'session_name': project,
        'reference_example_id': None,
        'parent_run_id': parent_run_id
    }
    runs.append(run)

# Add top-level metadata with validation summary
if validation_summary and runs:
    runs[0]['extra']['metadata']['validation_summary'] = validation_summary

# ---- POST runs to LangSmith ----
results = []
api_url = f'{endpoint}/runs'

for run in runs:
    run_json = json.dumps(run)
    try:
        proc = subprocess.run(
            [
                'curl', '-s', '-w', '\\n%{http_code}',
                '-X', 'POST',
                api_url,
                '-H', f'x-api-key: {api_key}',
                '-H', 'Content-Type: application/json',
                '-d', run_json
            ],
            capture_output=True,
            text=True,
            timeout=30
        )
        output_lines = proc.stdout.strip().split('\\n')
        http_code = output_lines[-1] if output_lines else 'unknown'
        body = '\\n'.join(output_lines[:-1]) if len(output_lines) > 1 else ''

        results.append({
            'run_id': run['id'],
            'name': run['name'],
            'http_status': http_code,
            'success': http_code.startswith('2')
        })
    except subprocess.TimeoutExpired:
        results.append({
            'run_id': run['id'],
            'name': run['name'],
            'http_status': 'timeout',
            'success': False
        })
    except Exception as e:
        results.append({
            'run_id': run['id'],
            'name': run['name'],
            'http_status': 'error',
            'success': False,
            'error': str(e)
        })

# ---- Upload raw JSONL as artifact ----
artifact_result = None
if runs:
    first_run_id = runs[0]['id']
    artifact_url = f'{endpoint}/runs/{first_run_id}/artifacts'
    try:
        proc = subprocess.run(
            [
                'curl', '-s', '-w', '\\n%{http_code}',
                '-X', 'POST',
                artifact_url,
                '-H', f'x-api-key: {api_key}',
                '-F', f'file=@{trace_path};type=application/jsonl',
            ],
            capture_output=True,
            text=True,
            timeout=60
        )
        output_lines = proc.stdout.strip().split('\\n')
        http_code = output_lines[-1] if output_lines else 'unknown'
        artifact_result = {
            'http_status': http_code,
            'success': http_code.startswith('2')
        }
    except Exception as e:
        artifact_result = {
            'http_status': 'error',
            'success': False,
            'error': str(e)
        }

# ---- Build output ----
successful = sum(1 for r in results if r['success'])
failed = len(results) - successful

output = {
    'status': 'exported' if failed == 0 else 'partial',
    'trace_id': trace_id,
    'project': project,
    'endpoint': endpoint,
    'runs_exported': successful,
    'runs_failed': failed,
    'results': results,
    'artifact_upload': artifact_result
}

# Construct a LangSmith URL for the trace
if runs:
    output['langsmith_url'] = f'{endpoint.replace(\"api.smith\", \"smith\")}/o/default/projects/p/{project}?run={runs[0][\"id\"]}'

print(json.dumps(output, indent=2))
"
