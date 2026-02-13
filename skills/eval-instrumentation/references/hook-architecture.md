# Hook Architecture

> **How the model knows when to log: six mechanisms that make tracing a hard
> dependency, not a polite suggestion.**

---

## The Core Problem

In natural-language orchestration, the model decides to call tools, calls them,
gets results, and moves on. There is no middleware layer for injecting before/after
hooks. Prompt-based instructions ("please remember to log") are unreliable in
complex chains.

The solution: structural patterns borrowed from Claude Code's "read before edit"
paradigm. That hook is nearly 100% reliable because reading is a **dependency**
for editing -- the model cannot produce a correct edit without the file content.
We apply this same principle to tracing.

---

## Mechanism 1: Skill Start Hooks -- Trace Context as Hard Dependency

**Owner:** Child skill (via preamble)

**Pattern:** The trace context block is a required input for every skill. The
skill cannot begin its real work without it because the context contains the
`ledger_path`, `parent_span_id`, and `span_id` that position the skill in the
execution tree.

**Caller-generated span_id:** The caller generates the `span_id` for each child
skill invocation before invoking the child. This `span_id` is passed in the trace
context block. The child uses it for `span_start`. The caller uses the same
`span_id` for `span_end` after the child returns. No communication gap.

**Binary branching in the preamble:**

- **Branch A:** All 6 fields present and parseable -- use provided `span_id`,
  validate ledger is ACTIVE, log `span_start`.
- **Branch B:** Any field null/missing or context absent -- call `START_TRACE`,
  use root `span_id` from the new session. Never mix partial context with a new
  trace.

**Why it works:** The model needs `parent_span_id` to know its position, needs
`span_id` to log its start, needs `ledger_path` to find shared state. The
preamble is the FIRST instruction, matching Claude Code's high-compliance
"read first" position.

**Why it is not 100%:** The model could theoretically skip the preamble and jump
to the skill's main instructions. This is rare but possible in long contexts.
Mitigation: `FINALIZE_TRACE` catches skills that produced output but never logged
a `span_start`.

**Estimated reliability:** ~90-95%

---

## Mechanism 2: Skill End Hooks -- Caller-Owned, Not Skill-Owned

**Owner:** Caller (parent skill / team member agent)

**Pattern:** The caller logs `span_end` for the child, not the child itself.

**How it works:**

1. Caller generates `span_id` for child.
2. Caller prepares trace context (sets `parent_span_id` to its own span, includes
   the generated `span_id`).
3. Caller invokes child skill with trace context.
4. After the child returns (or errors), the caller logs `span_end` using the same
   `span_id` from step 1.

**The child is responsible for:** `span_start`, doing its work, `tool_attestation`,
returning output.

**The child is NOT responsible for:** generating `span_id` or logging `span_end`.

**Why it works:** The caller always gets control back after a child completes.
Even if the child errored, the caller sees the error. Even if the child skipped,
the caller sees the skip response. The caller always has the correct `span_id`
reference because it generated the ID.

**For the root span:** The team member agent logs its own root `span_end` before
calling `FINALIZE_TRACE`.

**Estimated reliability:** ~95-98%

---

## Mechanism 3: Tool Call Logging -- Post-Hoc, Not Pre-Announced

**Owner:** Child skill (batch checkpoint)

**Pattern:** Log tool calls after they happen, in batches at natural breakpoints.

**The wrong approach:** "Before calling any tool, log a span_start for it." This
requires the model to pause its natural execution flow and is unreliable.

**The right approach:** After completing a logical group of tool calls (reading
all input files, completing a set of edits, generating output), log them as a
batch checkpoint:

- For each tool call since the last checkpoint, log a span with `type: "tool_call"`
- Set `start_time` and `end_time` based on when the call occurred
- Include tool name, input params, output summary
- Set `parent_span_id` to the current skill's `span_id`

**Why it works:**
- No interruption to the model's natural reasoning flow
- Logging happens at natural breakpoints between logical work phases
- The model has full information about what it did (already happened)
- Simpler instruction than "wrap every single tool call"

**Tradeoff:** Timestamps are approximate (post-hoc reconstruction). `duration_ms`
values are estimates. For eval purposes this is acceptable -- you care about which
tools ran with what I/O, not sub-second timing.

**Estimated reliability:** ~85-90%

---

## Mechanism 4: Condition Evaluation Logging

**Owner:** Child skill (inline at decision point)

**Pattern:** At any branching decision point, log a `condition_eval` event:

```json
{
  "event": "condition_eval",
  "span_id": "span-03",
  "condition_key": "prd_has_missing_sections",
  "value": true,
  "reasoning": "Sections 4 and 6 are absent"
}
```

Follows the same batch-checkpoint pattern as tool calls -- logged when the model
naturally makes the decision, not as a separate pre-announced step.

**Importance for skip handling:** When a skill determines it has no work, the
`condition_eval` provides the evidence trail for why the skip happened.
`FINALIZE_TRACE` validation confirms the skip was justified by checking the
condition value against the manifest's necessity classification.

**Estimated reliability:** ~85-90%

---

## Mechanism 5: Tool Attestation -- High-Reliability Summary Checkpoint

**Owner:** Child skill (single checkpoint at completion)

**Pattern:** As the skill's final act before returning, write a single structured
summary of which tools it actually invoked:

```json
{
  "event": "tool_attestation",
  "span_id": "span-01",
  "trace_id": "abc-123",
  "agent_id": "agent-a",
  "skill_name": "prd_structure_analyzer",
  "tools_called": ["view", "create_file"],
  "tools_not_called": ["bash_tool"],
  "timestamp": "2025-02-12T10:03:00Z"
}
```

**Why it is more reliable than per-tool logging:**
- Single write at a natural transition point (skill completion)
- Model only needs to recall the set of tool names, not individual calls in order
- Last thing before returning = high-compliance position (like a return statement)

**How FINALIZE_TRACE uses it:** Cross-references three sources for each skill:

| Manifest says | Tool span exists | Attestation includes tool | Diagnosis |
|---|---|---|---|
| `always` | Yes | Yes | Correct |
| `always` | No | Yes | Tool was called, logging hook dropped (warning) |
| `always` | No | No | Tool was never called (error) |
| `always` | Yes | No | Attestation incomplete (warning, review skill) |
| `conditional` (true) | No | No | Condition met but tool not called (error) |
| `conditional` (false) | No | No | Correct -- condition not met |

**Three-way conflicts:** When manifest, spans, and attestation all disagree, there
is no programmatic ground truth. `FINALIZE_TRACE` flags as `"three_way_conflict"`
with all three data points attached -- explicit escalation to human review. The
system does not guess.

**Estimated reliability:** ~92-95%

---

## Mechanism 6: Heartbeat Events -- Activity Signal for Orchestrator

**Owner:** Team member (periodic, ~60s interval)

**Pattern:** Lightweight heartbeat events to the orchestrator inbox, independent
of span logging:

```json
{
  "event_type": "heartbeat",
  "agent_id": "agent-a",
  "trace_id": "abc-123",
  "active_span_id": "span-01",
  "activity": "Reading and analyzing PRD sections 3-6 via view tool",
  "timestamp": "2025-02-12T10:01:15Z"
}
```

**Key design property:** Heartbeats go ONLY to the orchestrator inbox, not to the
team member's ledger. The ledger stays clean (spans and attestations only). The
inbox is the orchestrator's activity feed.

**How the orchestrator uses heartbeats:**
- Heartbeats present, no span events: team member actively working in batch
  phase -- no intervention needed.
- Neither heartbeats nor span events for 90s: genuine stall -- trigger timeout.
- The `activity` field lets the orchestrator assess on-track status without
  interrupting.

**Estimated reliability:** ~85-90% (higher than shorter intervals because the
model only interrupts work once per minute)

---

## Combined Reliability Model

| Hook Type | Owner | Mechanism | Est. Reliability | Failure Detection |
|---|---|---|---|---|
| Skill start | Child skill (preamble) | Hard dependency -- trace context is required input | ~90-95% | FINALIZE: skill output exists but no `span_start` logged |
| Skill end | Caller (parent skill) | Caller logs child's end using caller-generated `span_id` | ~95-98% | FINALIZE: orphaned spans (start with no end) |
| Tool calls | Child skill (batch) | Post-hoc checkpoint logging | ~85-90% | Tool attestation cross-reference + manifest `always` validation |
| Tool attestation | Child skill (single checkpoint) | Summary of all tools called, written before return | ~92-95% | FINALIZE: missing attestation flagged; manifest cross-ref |
| Condition evals | Child skill (inline) | Logged at branch point decision time | ~85-90% | FINALIZE: conditional tool invoked but no `condition_key` logged |
| Heartbeats | Team member (periodic) | Lightweight activity signal to inbox only (~60s) | ~85-90% | Absence triggers timeout intervention |

---

## The Defense-in-Depth Principle

No single hook needs to be 100% reliable because `FINALIZE_TRACE`'s manifest-based
validation -- augmented by tool attestation -- catches what the hooks miss.

The system operates on three layers of defense:

1. **Span-level granularity (hooks):** When hooks fire correctly, you get detailed
   per-tool, per-skill trace data with timing and I/O.

2. **Skill-level correctness (attestation):** Even when individual tool-call hooks
   are dropped, the attestation provides a reliable summary of which tools a skill
   actually used. This disambiguates "hook dropped" from "tool never called."

3. **Pipeline-level completeness (manifest validation):** At finalization, the
   manifest cross-reference checks that all `always` tools/skills ran, all
   `conditional` tools/skills match their condition evals, and no unauthorized
   tools/skills appeared. This catches systematic failures that individual hooks
   cannot detect.

**Self-correcting property:** As you run traces and review `validation_summary`
in LangSmith, you see which skills most frequently drop hooks. Those skills get
targeted `SKILL.md` prompt improvements. The tracing layer tells you where the
tracing layer itself is failing.
