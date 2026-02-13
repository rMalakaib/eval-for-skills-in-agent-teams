> Detailed reference for eval-instrumentation. See [SKILL.md](../SKILL.md) for overview.

# Invalidation Conditions Reference

## 1. Orphaned Spans

- **Detected by:** FINALIZE_TRACE
- **Cause:** Caller forgot end hook, skill errored midway, turn boundary interrupted
- **Recovery:** FINALIZE_TRACE auto-closes with `status: "orphaned"` and `end_time` set to finalize timestamp. Flagged in validation_summary. Trace is still exported.

## 2. Duplicate Span IDs

- **Detected by:** LOG_SPAN pre-write validation
- **Cause:** Caller hallucinated a span_id or reused one from a previous context window
- **Recovery:** LOG_SPAN rejects the write entirely. Returns error: `"Duplicate span_id [X] already exists in the ledger. Generate a new unique span_id and retry."`

## 3. Broken Parent Chain

- **Detected by:** LOG_SPAN pre-write validation
- **Cause:** Model carried a stale or hallucinated parent_span_id across a context boundary
- **Recovery:** LOG_SPAN rejects the write. Returns error: `"parent_span_id [X] does not exist in the ledger. Call RESUME_TRACE to rehydrate, then retry."`

## 4. Stale Ledger

- **Detected by:** START_TRACE or RESUME_TRACE
- **Cause:** Previous session crashed, user closed tab, conversation abandoned
- **Threshold:** `TRACE_STALE_THRESHOLD_HOURS` (default 4 hours)
- **Recovery:** Move to `TRACE_ROOT/quarantine/<trace_id>_stale.jsonl`. State returns to EMPTY. START_TRACE proceeds.

## 5. Trace ID Mismatch

- **Detected by:** LOG_SPAN pre-write validation
- **Cause:** Model drifted and is carrying a trace context from a different session
- **Recovery:** LOG_SPAN refuses to write. Returns error: `"Trace ID mismatch. Call RESUME_TRACE to rehydrate from the ledger."`

## 6. Corrupted Ledger

- **Detected by:** Any action that reads the ledger (LOG_SPAN, RESUME_TRACE, FINALIZE_TRACE)
- **Cause:** Interrupted file write, filesystem error, model wrote non-JSON content
- **Recovery:** Move to `TRACE_ROOT/quarantine/<trace_id>_corrupt.jsonl`. Start fresh with START_TRACE.
