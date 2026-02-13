> Detailed reference for eval-instrumentation. See [SKILL.md](../SKILL.md) for overview.

# Ledger States Reference

| State | File Exists? | Has FINALIZE? | Description |
|---|---|---|---|
| EMPTY | No | N/A | No active session. Clean slate. Ready for START_TRACE. |
| ACTIVE | Yes | No | Session in progress. Spans being logged. |
| FINALIZED | Yes | Yes | Session complete. Awaiting archive step. (Transient state during FINALIZE_TRACE.) |
| ARCHIVED | No (moved) | Yes (in archive) | Ledger moved to archive/. Active slot cleared. |
| INVALID | Yes | Possibly corrupt | Failed invariant check. Requires intervention. |

## State Transitions

```
EMPTY ──START_TRACE──> ACTIVE
ACTIVE ──LOG_SPAN──> ACTIVE (append, stay in state)
ACTIVE ──RESUME_TRACE──> ACTIVE (rehydrate, stay)
ACTIVE ──FINALIZE_TRACE──> FINALIZED ──archive──> ARCHIVED ──clear──> EMPTY
ACTIVE ──INVALIDATE──> INVALID ──quarantine+recover──> EMPTY
ACTIVE ──SESSION_TIMEOUT──> INVALID (detected on next START_TRACE or RESUME_TRACE)
```
