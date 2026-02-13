# Caller Invocation Pattern

> **How a caller (team member agent running a parent skill) invokes a child skill
> with proper trace context and span lifecycle management.**

---

## Overview

The caller owns the child skill's span lifecycle boundaries: it generates the
`span_id` before invocation and logs `span_end` after the child returns. The
child skill uses the caller-provided `span_id` for its `span_start` and internal
logging, but never logs its own `span_end`.

This inversion of responsibility ensures that `span_end` is always logged, even
when the child errors or skips.

---

## The Pattern

When invoking any child skill, follow these four steps exactly:

### Step 1: Generate span_id for the child

Before invoking the child skill, generate a unique `span_id` that will identify
the child's execution span. Use a format like `span-<uuid>` or `span-<counter>`.

### Step 2: Prepare the trace context block

Build the trace context block to pass to the child. Set `parent_span_id` to your
current span, and include the generated `span_id`:

```json
{
  "trace_id": "<your trace_id>",
  "agent_id": "<your agent_id>",
  "parent_span_id": "<your current span_id>",
  "span_id": "<the span_id you generated in step 1>",
  "ledger_path": "<your ledger_path>",
  "inbox_path": "<your inbox_path>"
}
```

All six fields must be present and non-null. The child's preamble will validate
this and take Branch A (use provided context) when all fields are valid.

### Step 3: Invoke the child skill with trace context

Pass the trace context block as input to the child skill. The child will:
- Validate the trace context (Branch A of its preamble)
- Log `span_start` using the provided `span_id`
- Execute its work (or determine it should skip)
- Write a `tool_attestation` before returning
- Return its output to you

### Step 4: Log span_end after the child returns

After the child skill returns (or errors), **you** log `span_end` using the
**same span_id** you generated in Step 1. Set the status based on what happened:

- `"ok"` -- child completed successfully
- `"error"` -- child returned an error or threw an exception
- `"skipped"` -- child returned `{"action": "skipped", ...}`

---

## Examples

### Example: Successful invocation (status: ok)

```
# Step 1: Generate span_id
child_span_id = "span-07"

# Step 2: Prepare trace context
trace_context = {
  "trace_id": "abc-123",
  "agent_id": "agent-a",
  "parent_span_id": "span-01",    # my current span
  "span_id": "span-07",           # generated for child
  "ledger_path": "/mnt/user-data/outputs/trace/agents/agent-a/current_trace.jsonl",
  "inbox_path": "/mnt/user-data/outputs/trace/orchestrator_inbox.jsonl"
}

# Step 3: Invoke child skill
result = invoke("prd_structure_analyzer", trace_context)
# result = {"structure_assessment": {...}, "status": "ok"}

# Step 4: Log span_end
LOG_SPAN(span_end, {
  "span_id": "span-07",
  "parent_span_id": "span-01",
  "trace_id": "abc-123",
  "type": "skill",
  "name": "prd_structure_analyzer",
  "status": "ok",
  "start_time": "<when child was invoked>",
  "end_time": "<now>",
  "output": {
    "summary": "Analyzed PRD structure, found 6 sections present",
    "byte_length": 1240,
    "hash": "sha256:..."
  },
  "error": null,
  "skip_reason": null
})
```

### Example: Child returns error (status: error)

```
# Steps 1-2: Same as above
child_span_id = "span-08"

# Step 3: Invoke child skill
result = invoke("prd_section_generator", trace_context)
# result = ERROR: "Failed to generate section: template not found"

# Step 4: Log span_end with error status
LOG_SPAN(span_end, {
  "span_id": "span-08",
  "parent_span_id": "span-01",
  "trace_id": "abc-123",
  "type": "skill",
  "name": "prd_section_generator",
  "status": "error",
  "start_time": "<when child was invoked>",
  "end_time": "<now>",
  "output": {
    "summary": "Skill errored during execution",
    "byte_length": 0,
    "hash": null
  },
  "error": "Failed to generate section: template not found",
  "skip_reason": null
})
```

### Example: Child determines no work needed (status: skipped)

```
# Steps 1-2: Same as above
child_span_id = "span-09"

# Step 3: Invoke child skill
result = invoke("prd_section_generator", trace_context)
# result = {
#   "action": "skipped",
#   "skip_reason": "PRD already contains all required sections (6/6 present)"
# }

# Step 4: Log span_end with skipped status
LOG_SPAN(span_end, {
  "span_id": "span-09",
  "parent_span_id": "span-01",
  "trace_id": "abc-123",
  "type": "skill",
  "name": "prd_section_generator",
  "status": "skipped",
  "start_time": "<when child was invoked>",
  "end_time": "<now>",
  "output": {
    "summary": "PRD already contains all required sections. No generation needed.",
    "byte_length": 0,
    "hash": null
  },
  "error": null,
  "skip_reason": "PRD already contains all required sections (6/6 present). No gaps detected."
})
```

---

## Key Rules

1. **The caller always generates the span_id.** The child never generates its own.
   This eliminates the communication gap where a child generates an ID the caller
   cannot reference.

2. **The caller always logs span_end.** Even if the child errors or skips. The
   caller always regains control after a child returns, so this is highly reliable
   (~95-98%).

3. **The child logs span_start, tool calls, attestation, and condition evals.**
   The child owns the internal trace data. The caller owns the lifecycle boundaries.

4. **Use the same span_id in both span_start and span_end.** The caller-generated
   ID is the single source of truth for matching start/end pairs.

5. **For the team member's top-level (root) span:** The team member agent itself
   logs the root `span_end` before calling `FINALIZE_TRACE`. This is an explicit
   lifecycle step -- the root span has no external caller, so the team member
   owns both its start and end.
