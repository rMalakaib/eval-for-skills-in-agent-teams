#!/usr/bin/env bash
set -euo pipefail

# =============================================================================
# read_inbox.sh — Cursor-based inbox reading
#
# Reads new events from the orchestrator inbox using a cursor to track position.
# Detects stale cursors from different readers. Outputs only new events as JSONL.
#
# Usage:
#   ./read_inbox.sh <inbox_path> <cursor_path> <reader_id>
#
# Arguments:
#   inbox_path  - Path to the orchestrator_inbox.jsonl
#   cursor_path - Path to the cursor JSON file (created if missing)
#   reader_id   - Identity of the reader (e.g. "orchestrator", "monitor-agent")
#
# Output (stdout):
#   New events as JSONL (one per line), followed by a summary line:
#   {"_cursor_summary": {"events_read": N, "new_cursor": M, "reader_id": "..."}}
#
# Exit codes:
#   0 - Success (even if no new events)
#   1 - Stale cursor from different reader detected
#   2 - Fatal error
# =============================================================================

# --- Argument validation ---
if [[ $# -lt 3 ]]; then
  echo "ERROR: Missing required arguments." >&2
  echo "Usage: $0 <inbox_path> <cursor_path> <reader_id>" >&2
  exit 2
fi

INBOX_PATH="$1"
CURSOR_PATH="$2"
READER_ID="$3"

# --- Check inbox exists ---
if [[ ! -f "$INBOX_PATH" ]]; then
  # No inbox yet — no events to read
  echo '{"_cursor_summary":{"events_read":0,"new_cursor":0,"reader_id":"'"$READER_ID"'","note":"Inbox file does not exist yet"}}'
  exit 0
fi

# --- Read or create cursor ---
LAST_LINE_READ=0
CURSOR_READER=""

if [[ -f "$CURSOR_PATH" ]]; then
  # Parse existing cursor
  CURSOR_DATA=$(python3 -c "
import json, sys
try:
    with open('${CURSOR_PATH}', 'r') as f:
        data = json.load(f)
    print(data.get('last_line_read', 0))
    print(data.get('reader', ''))
except:
    print(0)
    print('')
")
  LAST_LINE_READ=$(echo "$CURSOR_DATA" | head -1)
  CURSOR_READER=$(echo "$CURSOR_DATA" | tail -1)

  # --- Stale cursor detection ---
  if [[ -n "$CURSOR_READER" && "$CURSOR_READER" != "$READER_ID" ]]; then
    echo "ERROR: Stale cursor detected. Cursor owned by '${CURSOR_READER}', but reader '${READER_ID}' is trying to read." >&2
    echo "The cursor at ${CURSOR_PATH} belongs to a different reader." >&2
    echo "Delete the cursor file or use the correct reader_id." >&2
    exit 1
  fi
fi

# --- Count total lines in inbox ---
TOTAL_LINES=$(wc -l < "$INBOX_PATH" | tr -d ' ')

# --- Read new events ---
if [[ "$LAST_LINE_READ" -ge "$TOTAL_LINES" ]]; then
  # No new events
  echo '{"_cursor_summary":{"events_read":0,"new_cursor":'"$LAST_LINE_READ"',"reader_id":"'"$READER_ID"'"}}'
  exit 0
fi

# Read lines after the cursor position
START_LINE=$((LAST_LINE_READ + 1))
NEW_EVENTS=$(tail -n +"$START_LINE" "$INBOX_PATH")
EVENTS_READ=0

# Output new events as JSONL
while IFS= read -r line; do
  if [[ -n "$line" ]]; then
    echo "$line"
    EVENTS_READ=$((EVENTS_READ + 1))
  fi
done <<< "$NEW_EVENTS"

# --- Update cursor ---
NEW_CURSOR="$TOTAL_LINES"
TIMESTAMP=$(date -u +%Y-%m-%dT%H:%M:%SZ)

mkdir -p "$(dirname "$CURSOR_PATH")"

python3 -c "
import json
cursor = {
    'last_line_read': ${NEW_CURSOR},
    'last_timestamp': '${TIMESTAMP}',
    'reader': '${READER_ID}'
}
with open('${CURSOR_PATH}', 'w') as f:
    json.dump(cursor, f, indent=2)
"

# --- Output summary ---
echo '{"_cursor_summary":{"events_read":'"$EVENTS_READ"',"new_cursor":'"$NEW_CURSOR"',"reader_id":"'"$READER_ID"'"}}'
