# Claude Skills Eval + Tracing Architecture

## v4.1 — Refactored: Team-Member-Owned Lifecycles, Orchestrator as Verifier

# The Problem

You're building a Claude skills-based PRD pre-processing system: a skill tree (plus "agent team" structure) that can take any draft PRD and transform it into a final PRD.

The blocker is **observability**:

In Claude skills, execution is largely natural-language orchestration, not your own programmatic agent loop. You can't easily see (or automatically capture) what skill was invoked, with what inputs, what tools were used, what outputs were produced, what errored, what was skipped, and why.

Without that, you can't run real evals (correctness, completeness, formatting adherence, tool usage correctness, failure modes), and you can't iterate the skill tree with confidence.

**The hard part is end-to-end tracing across a skill ecosystem:**

- One agent calls a skill.
- Skills reference other `.md` context files.
- Skills call tools.
- Multiple team member agents may be working on different parts of the same pipeline, each with their own trace.
- You want each agent's work to be self-contained and traceable, while the orchestrator independently verifies correctness across the full team.

**The second blocker is persistence and correctness of the trace context:**

If you rely only on the model to "remember" a trace ID, you risk drift. You want a semi-persistent, inspectable, external-to-the-model record of what happened, so you can validate behavior and debug.

You also want invariant checks so the system can detect "wrong trace ID / broken chain" and trigger a corrective action (restart/abort/retry) instead of silently logging garbage.

**The ideal end-state** is a reusable, agnostic eval + tracing layer you can drop into any Claude skill library you build, so it "just works" across all skills you author — without rewriting bespoke instrumentation every time.

---

# The Agent Team Model

## Orchestrator as Verifier, Not Executor

The **orchestrator** (the top-level pipeline coordinator) is a **verifier and supervisor**. It never runs skills itself. It never executes tools for pipeline work. It does not own the session lifecycle of any team member — each team member owns their own.

The orchestrator's responsibilities are:

- **Delegating tasks** to team member agents.
- **Verifying team member behavior** by reading the shared orchestrator inbox and cross-referencing events against the skill manifest.
- **Detecting violations** — a team member ran a skill or tool not in their manifest, a team member's ledger is in an invalid state, a team member hasn't emitted a heartbeat or event within the 90-second timeout window.
- **Issuing corrections** — when a violation is detected, the orchestrator tells the team member what went wrong and how to retry in the correct skill manifest pattern.
- **Monitoring progress** — using inbox events to track which team members have started, which are in progress, which have completed, and which have errored or skipped.

The orchestrator **does not**:

- Run skills or call tools (view, bash_tool, create_file, etc.) for pipeline work.
- Own any team member's `START_TRACE` or `FINALIZE_TRACE`.
- Directly modify any team member's ledger.

The orchestrator **does** use `view` (or equivalent read tools) for its **supervisory role** — specifically, reading the shared orchestrator inbox file. This is explicitly permitted: the restriction on tool use applies to *pipeline work products*, not to the orchestrator's own verification duties.

### Monitor Agent — Delegated Inbox Verification

The orchestrator processes sequentially. If it's engaged in a timeout intervention conversation with Agent A, it cannot simultaneously monitor Agents B and C. For pipelines with three or more concurrent team members, this creates a supervision gap.

**The solution:** The orchestrator can delegate inbox monitoring to a dedicated **Monitor Agent**. The Monitor Agent is a team member agent whose sole assigned task is reading the orchestrator inbox and reporting verification results back to the orchestrator.

**How the Monitor Agent works:**

- The orchestrator delegates a standing task to the Monitor Agent: "Continuously read `orchestrator_inbox.jsonl`. For each new event, cross-reference it against the skill manifest. Report any violations, stalls, or anomalies to me immediately."
- The Monitor Agent receives the skill manifest and the list of assigned skills per team member as its task context.
- The Monitor Agent reads the inbox, applies the same verification logic the orchestrator would (unauthorized skills, unauthorized tools, attestation mismatches, timeout detection), and reports findings back to the orchestrator as structured summaries.
- The Monitor Agent does **not** intervene with team members directly. It reports to the orchestrator, and the orchestrator issues corrections. This preserves the single-authority model — team members only receive instructions from the orchestrator.

**The Monitor Agent is itself traced.** Unlike the Skill Manifest Command (which is a bootstrap exemption), the Monitor Agent runs a standard trace with `START_TRACE` / `FINALIZE_TRACE`. Its trace captures what inbox events it read, what verification checks it performed, and what findings it reported. This makes the verification process itself auditable.

**When to use a Monitor Agent:**

- **2 or fewer concurrent team members:** The orchestrator can handle inbox monitoring directly. No Monitor Agent needed.
- **3+ concurrent team members:** Delegate inbox monitoring to a Monitor Agent. The orchestrator focuses on receiving reports and issuing corrections.

**The Monitor Agent does not:**

- Issue corrections or retry instructions to team members (orchestrator only).
- Modify any ledger or the inbox.
- Make decisions about reassigning work (orchestrator only).

The Monitor Agent is a **read-only verifier** that extends the orchestrator's attention span across concurrent agents.

## Team Member Agents

Each **team member agent** is a Claude instance (in a Claude Teams environment, potentially different team members) that receives a delegated task from the orchestrator. A team member agent:

- **Owns its own session lifecycle.** It calls `START_TRACE` to create its own ledger before beginning work, and calls `FINALIZE_TRACE` after all its assigned work is complete.
- **Maintains its own ledger.** Each team member has a separate ledger file and trace context. No two team members share a ledger.
- **Pushes events to the shared orchestrator inbox.** Every ledger write simultaneously appends an event to `/trace/orchestrator_inbox.jsonl` via an atomic dual-write.
- **Emits heartbeat events** at a fixed interval (every 60 seconds) during active work, independent of span logging, so the orchestrator always has a recent signal of activity.
- Receives a task description from the orchestrator.
- Executes one or more assigned skills, following each skill's `SKILL.md` instructions (including the tracing preamble).
- Calls tools as needed within its assigned skills.
- **Logs its own top-level `span_end`** after the last assigned skill returns, before calling `FINALIZE_TRACE`.
- Returns results to the orchestrator.

## Execution Flow

```
User Prompt
    │
    ▼
┌───────────────────────────────────────────────────────────────┐
│              ORCHESTRATOR (Verifier)                           │
│                                                               │
│  1. Skill Manifest Command runs (bootstrap, untraced)         │
│  2. Delegate tasks to team member agents                      │
│  3. (If 3+ agents) Delegate inbox monitoring to Monitor Agent │
│  4. Receive verification reports (from self or Monitor Agent) │
│  5. Detect violations → tell member to retry + why            │
│  6. Detect timeouts → ask member to summarize + guide         │
│  7. Collect results when all members finalize                 │
└────────┬──────────┬──────────┬──────────┬─────────────────────┘
         │          │          │          │
         │(push)    │(push)    │(push)    │(reads inbox,
         │          │          │          │ reports to
         │          │          │          │ orchestrator)
         │          │          │          │
    ┌────▼────┐ ┌───▼────┐ ┌──▼─────┐ ┌─▼───────────┐
    │Agent A  │ │Agent B │ │Agent C │ │Monitor Agent│
    │         │ │        │ │        │ │(optional)   │
    │OWN      │ │OWN     │ │OWN     │ │             │
    │LEDGER   │ │LEDGER  │ │LEDGER  │ │OWN LEDGER   │
    │         │ │        │ │        │ │(traces its  │
    │START    │ │START   │ │START   │ │own reads +  │
    │TRACE    │ │TRACE   │ │TRACE   │ │verifications│
    │ ↓       │ │ ↓      │ │ ↓      │ │)            │
    │Skill 1  │ │Skill 3 │ │Skill 5 │ │             │
    │Skill 2  │ │Skill 4 │ │        │ │Reads inbox  │
    │ ↓       │ │ ↓      │ │ ↓      │ │Cross-refs   │
    │span_end │ │span_end│ │span_end│ │manifest     │
    │(root)   │ │(root)  │ │(root)  │ │Reports      │
    │ ↓       │ │ ↓      │ │ ↓      │ │findings     │
    │FINALIZE │ │FINALIZE│ │FINALIZE│ │ ↓            │
    │TRACE    │ │TRACE   │ │TRACE   │ │FINALIZE     │
    └─────────┘ └────────┘ └────────┘ └─────────────┘
         │          │          │          │
         └──────────┴──────────┴──────────┘
                        │
              ┌─────────▼──────────┐
              │ orchestrator_inbox │
              │     .jsonl         │
              └────────────────────┘
```

Each team member's ledger is independently created, written, and finalized. The orchestrator reads the shared inbox but never writes to any team member's ledger.

---

# Step-by-Step: How We're Solving It

## Step 1: Define a Single Global Tracing Model

Each team member's "work session" = their own `TRACE_ID`. Every unit of work (skill start/end, tool call, file-read event, nested skill) = `RUN_ID` / `SPAN`. Every trace is tagged with an `AGENT_ID` identifying which team member agent produced it.

Each span records:

- **type** — `skill` / `tool` / `file` / `nested-skill`
- **name** — human-readable identifier
- **timestamp** — start/end + `duration_ms`
- **input** — summary + params (if small) + `byte_length` + hash
- **output** — summary + `byte_length` + hash
- **status** — `ok` / `error` / `skipped`
- **parent_span_id** — pointer for hierarchy
- **error** — null or error message
- **skip_reason** — null, or a human-readable reason when `status` is `skipped` (see Step 4)

Each trace-level header additionally records:

- **agent_id** — unique identifier for the team member agent that owns this trace

The span format maps directly to LangSmith's data model:

| Ledger Concept | LangSmith Concept |
|---|---|
| `trace_id` | Run (top-level) |
| skill span | Child Run (type: "chain") |
| tool span | Child Run (type: "tool") |
| nested skill span | Nested Child Run (type: "chain") |
| `parent_span_id` | `parent_run_id` |
| input/output | input/output dicts on the Run |

### Agent Identification

In a Claude Teams environment, multiple team member agents run skills within the same pipeline. Each team member's trace must be tagged so you can filter and compare in LangSmith by who ran what.

The `agent_id` is set by each team member at their own `START_TRACE` time and recorded in two places:

1. The ledger header line (first line of that team member's JSONL file) — so the raw file is self-describing.
2. The top-level LangSmith Run metadata — so you can filter traces by agent in the LangSmith UI.

**How `agent_id` is determined:**

The Eval Instrumentation skill resolves the agent identity using this priority order:

1. **Explicit override in `secrets.env`:** If `AGENT_ID=jane-product` is set, use it. This is for teams that want human-readable, stable identifiers.
2. **Environment inference:** If no override, the skill reads available environment signals (username, session ID, or any team-level identifier exposed by the Claude Teams runtime) and constructs a deterministic ID.
3. **Fallback:** If nothing is available, generate a hash-based anonymous ID from the session timestamp + a random seed. This is worst-case — traces are still distinguishable but not human-labeled.

**`secrets.env` addition:**

```
LANGSMITH_API_KEY=lsv2_pt_xxxxxxxxxxxxxxxxxxxx
LANGSMITH_PROJECT=prd-pipeline-evals
LANGSMITH_ENDPOINT=https://api.smith.langchain.com
AGENT_ID=jane-product
```

The `AGENT_ID` is optional. If omitted, the system falls back to inference/anonymous.

**How it appears in LangSmith:**

The `agent_id` is attached as metadata on the top-level Run, so you can:

- Filter all traces by a specific team member
- Compare how different team members' runs diverge on the same input PRD
- Track per-agent error rates and skill completion patterns

### Full Span Example

```json
{
  "span_id": "span-04",
  "parent_span_id": "span-01",
  "trace_id": "abc-123",
  "type": "tool_call",
  "name": "view",
  "status": "ok",
  "start_time": "2025-02-12T10:01:02Z",
  "end_time": "2025-02-12T10:01:03Z",
  "duration_ms": 1100,
  "input": {
    "summary": "Reading uploaded PRD draft at /mnt/user-data/uploads/draft_prd.md",
    "params": {"path": "/mnt/user-data/uploads/draft_prd.md"},
    "byte_length": 42
  },
  "output": {
    "summary": "Retrieved 847 lines, PRD contains 6 sections: Overview, Goals, ...",
    "byte_length": 24500,
    "hash": "sha256:a1b2c3..."
  },
  "error": null,
  "skip_reason": null
}
```

For skill-type spans specifically, add a validation field (populated at span-end by cross-referencing the skill manifest):

```json
"validation": {
  "expected_tools": ["view", "bash_tool"],
  "actual_tools": ["view"],
  "missing_tools": ["bash_tool"],
  "unexpected_tools": [],
  "output_fields_present": ["structure_assessment"],
  "output_fields_missing": []
}
```

### Input/Output Logging Rules

- **For tool inputs:** log actual parameters (they're small and needed for validation).
- **For skill inputs:** natural-language summary + raw params if under ~500 chars, otherwise summary + hash + `byte_length`.
- **For outputs:** always a natural-language summary (this is what you read in LangSmith). Plus hash and `byte_length` so you can detect when two runs produced different outputs for the same inputs. Never log full output text for tools like `view` or `bash_tool`.

---

## Step 2: Create One Dedicated "Eval Instrumentation" Skill

This is the only place where logging logic lives. Each team member agent uses it to manage their own trace. It supports four conceptual actions:

| Action | Purpose |
|---|---|
| `START_TRACE` | Create this team member's `TRACE_ID` and initialize their ledger |
| `LOG_SPAN` | Append a span event to this team member's ledger **and** push to the orchestrator inbox (atomic dual-write) |
| `RESUME_TRACE` | Rehydrate this team member's trace context from their ledger file across turn boundaries |
| `FINALIZE_TRACE` | Close this team member's trace, run validation against the manifest, export to LangSmith |

### Atomic Dual-Write: Ledger + Orchestrator Inbox

Every `LOG_SPAN` call writes to two files simultaneously:

1. The team member's own ledger (`/trace/agents/<agent_id>/current_trace.jsonl`)
2. The shared orchestrator inbox (`/trace/orchestrator_inbox.jsonl`)

These writes happen in a **single atomic bash operation** to prevent desync:

```bash
echo '{"span_data":"..."}' >> /mnt/user-data/outputs/trace/agents/<agent_id>/current_trace.jsonl && \
echo '{"event_data":"..."}' >> /mnt/user-data/outputs/trace/orchestrator_inbox.jsonl
```

If either write fails, the entire operation fails. The calling skill sees the error and retries. This eliminates the class of bugs where the ledger and inbox diverge silently.

### LangSmith API Key Configuration

The Eval Instrumentation skill needs access to a LangSmith API key in order to export traces. This is handled via a `.env`-style secrets file that the skill reads at `START_TRACE` and `FINALIZE_TRACE` time:

**File:** `/mnt/user-data/outputs/trace/config/secrets.env`

```
LANGSMITH_API_KEY=lsv2_pt_xxxxxxxxxxxxxxxxxxxx
LANGSMITH_PROJECT=prd-pipeline-evals
LANGSMITH_ENDPOINT=https://api.smith.langchain.com
AGENT_ID=jane-product
```

**The Eval Instrumentation skill:**

1. **At `START_TRACE`:** reads `secrets.env` and validates that `LANGSMITH_API_KEY` is present. If missing, it issues a warning but continues (traces still get logged to the local ledger — export just won't happen at finalize).
2. **At `FINALIZE_TRACE`:** reads `secrets.env` again, uses the key to authenticate with the LangSmith API, and posts the trace.
3. **Never** logs or echoes the API key in spans, summaries, or outputs.

---

## Step 3: Add a File-Based "Trace Ledger" as Semi-Persistent Memory

Each team member gets their own ledger. When a team member calls `START_TRACE`, it creates an append-only JSONL file scoped to that agent:

- **Location:** `/mnt/user-data/outputs/trace/agents/<agent_id>/current_trace.jsonl`
- **Archives go to:** `/mnt/user-data/outputs/trace/archive/<agent_id>/<trace_id>/`

The shared orchestrator inbox lives at:

- **Location:** `/mnt/user-data/outputs/trace/orchestrator_inbox.jsonl`

The first line of each ledger is always a header:

```json
{
  "schema_version": "1.0",
  "trace_id": "abc-123",
  "agent_id": "agent-a",
  "created_at": "2025-02-12T10:00:00Z"
}
```

This ledger is the authoritative "ground truth" for that team member's work during their session. It exists outside the model's context window, so it remains inspectable even if the model forgets details.

The `schema_version` field protects you when you iterate on the format. The Eval Instrumentation skill checks it on every `LOG_SPAN` call. If the schema version is unrecognized, it halts with a clear error: "Trace ledger uses schema v2.1, but this instrumentation skill expects v1.x. Aborting." Old archived traces remain parseable because the export logic can handle multiple schema versions.

**Why per-agent ledgers?** Each team member operates independently. Their traces are self-contained. The orchestrator reads the shared inbox for verification, but never writes to any team member's ledger. If one team member's ledger gets corrupted, it doesn't affect anyone else. Per-agent ledgers also mean team members can `START_TRACE` and `FINALIZE_TRACE` at different times without coordination overhead.

**Why a shared orchestrator inbox instead of per-agent event streams?** A single inbox file centralizes the orchestrator's read surface to one location. The orchestrator reads one file instead of polling N agent directories. Events in the inbox are tagged with `agent_id`, so filtering by agent is trivial. The inbox is append-only and write-contention is minimal (JSONL lines from different agents interleave safely).

---

## Step 4: Early Exit and Skill Skip Handling

A skill may determine — after evaluating its preconditions — that it has no work to do. For example, a "gap analysis" skill might find the PRD already has all required sections. The system needs to handle this cleanly without producing ambiguous trace data.

### The Problem

Without explicit skip handling, you get two bad outcomes:

1. **The skill runs and does nothing, logged as `status: "ok"`** — The trace shows a skill that "succeeded" but produced no meaningful output. When you're reviewing traces or running evals, you can't distinguish "did its job and happened to produce nothing" from "had nothing to do."
2. **The skill doesn't appear in the trace at all** — That's correct if the team member decided before invocation that the skill wasn't needed (a `conditional` skill whose condition was false). But if the skill was invoked and the skill itself determined it wasn't applicable, the absence is misleading.

### The Solution: `skipped` Status with `skip_reason`

Add `"skipped"` as a first-class span status, alongside `ok` and `error`. When a skill determines it has no work, it follows this protocol:

**Inside the skill (after the preamble completes):**

1. The skill evaluates its preconditions (e.g., reads the PRD, checks for missing sections).
2. If preconditions are not met (no work needed), the skill:
   - Logs a `condition_eval` event for the relevant condition (e.g., `"prd_has_missing_sections": false`).
   - Sets its output to include a `skip_reason` field explaining why.
   - Returns to the caller with a structured response indicating `"action": "skipped"`.
3. The skill does **not** log its own `span_end` — the caller still owns that (Mechanism 2).

**The caller (team member agent running a parent skill) then:**

1. Sees the `"action": "skipped"` return from the skill.
2. Logs `span_end` with `status: "skipped"` and `skip_reason` populated.
3. Uses the `span_id` it generated and passed to the child (see Step 6, Mechanism 1) to write the matching `span_end`.

### Span Example for a Skipped Skill

```json
{
  "span_id": "span-08",
  "parent_span_id": "span-01",
  "trace_id": "abc-123",
  "type": "skill",
  "name": "prd_section_generator",
  "status": "skipped",
  "start_time": "2025-02-12T10:02:00Z",
  "end_time": "2025-02-12T10:02:03Z",
  "duration_ms": 3000,
  "input": {
    "summary": "Evaluating whether PRD needs section generation",
    "params": {"draft_prd_path": "/mnt/user-data/uploads/draft_prd.md"}
  },
  "output": {
    "summary": "PRD already contains all 6 required sections. No generation needed.",
    "byte_length": 0,
    "hash": null
  },
  "error": null,
  "skip_reason": "PRD already contains all required sections (6/6 present). No gaps detected.",
  "condition_evals": {
    "prd_has_missing_sections": false,
    "prd_needs_section_generation": false
  }
}
```

### How This Interacts with Manifest Validation

At `FINALIZE_TRACE`, the validation logic handles `skipped` spans as follows:

- **`always` skills/tools that were skipped:** Flag as a **warning** for human review. The skill ran but determined it had no work. The `skip_reason` and `condition_evals` are attached for review. This might be correct (the PRD was already complete) or might indicate a bug in the skill's precondition logic.
- **`conditional` skills that were skipped:** Check the `condition_eval` value. If the condition was `false` and the skill was skipped, that's **correct behavior** — no flag raised. If the condition was `true` and the skill was skipped, that's flagged as an **error**.
- **`fallback` skills that were skipped:** Always correct — fallback skills should be skipped in the happy path.

### Status Value Reference

| Status | Meaning | When Used |
|---|---|---|
| `ok` | Skill executed and produced meaningful output | Normal successful execution |
| `error` | Skill encountered an error during execution | Exceptions, tool failures, invalid input |
| `skipped` | Skill was invoked, evaluated preconditions, determined no work needed | Early exit after precondition check |
| `orphaned` | Skill start was logged but no end was ever recorded | Set by `FINALIZE_TRACE` during cleanup |

---

## Step 5: Standardize a "Trace Context Block" Per Team Member

Each team member carries their own trace context block. This is a tiny structured payload that the team member creates at `START_TRACE` time and preserves across all skills it runs:

```json
{
  "trace_id": "abc-123",
  "agent_id": "agent-a",
  "parent_span_id": "span-01",
  "ledger_path": "/mnt/user-data/outputs/trace/agents/agent-a/current_trace.jsonl",
  "inbox_path": "/mnt/user-data/outputs/trace/orchestrator_inbox.jsonl"
}
```

**Fields:**

- **`trace_id`** — this team member's trace identifier (created by their own `START_TRACE`)
- **`agent_id`** — this team member's identity
- **`parent_span_id`** — the span that invoked the current skill (enables nesting within this team member's trace)
- **`ledger_path`** — pointer to this team member's ledger file
- **`inbox_path`** — pointer to the shared orchestrator inbox

This is what enables "one trace per team member across all skills that member runs." When a team member invokes a skill that calls a nested skill, the `parent_span_id` updates to reflect the nesting — but the `trace_id`, `agent_id`, `ledger_path`, and `inbox_path` remain constant for that team member's entire session.

**How the orchestrator knows where to look:** The orchestrator reads the single shared file at `/mnt/user-data/outputs/trace/orchestrator_inbox.jsonl`. All team member events are pushed there, tagged with `agent_id`. No need to know or poll individual agent directories.

---

## Step 6: Hook Architecture — How the Model Knows When to Log

This is the hardest problem in the entire system. The question is: how does a model "know" it's about to run a tool before it runs it? And how does it "know" it's done? Prompt-based instructions ("please remember to log before and after") are unreliable in complex chains.

We need structural patterns that make logging a **hard dependency**, not a polite suggestion.

The key insight comes from Claude Code's "read before edit" pattern. That hook is nearly 100% reliable not because the model "remembers" to do it, but because reading the file is a structural prerequisite for editing it — the model literally cannot produce a correct edit without seeing the file content first. The hook succeeds because it's a **dependency**, not a courtesy.

We apply this same principle to tracing hooks through five mechanisms:

### Mechanism 1: Skill Start Hooks — Trace Context as Hard Dependency (with Caller-Generated `span_id`)

**The pattern:** The trace context block is a required input for every skill. A skill cannot begin its real work without it, because the trace context contains the `ledger_path` and `parent_span_id` that the skill needs to know where it sits in the execution tree.

**Caller-generated `span_id`:** The **caller** generates the `span_id` for each child skill invocation *before* invoking the child. This `span_id` is passed to the child in the trace context block. The child uses it for its `span_start` log. The caller uses the same `span_id` for the `span_end` log after the child returns. This eliminates the problem of the child generating an ID that the caller can't reference.

**How it works in `SKILL.md`:**

Every skill's `SKILL.md` starts with an identical preamble block (copy-pasted, not paraphrased):

```
## REQUIRED PREAMBLE — DO NOT SKIP

Before doing ANY work, you MUST:

1. Check if a trace context block was provided as input
   (trace_id, agent_id, parent_span_id, span_id,
   ledger_path, inbox_path).

   BRANCH A — Trace context IS present AND parseable:
     a. Confirm ALL six fields are present and non-null.
        If any field is null or missing, treat as BRANCH B.
     b. Use the provided span_id. Do NOT generate your own.
     c. Read the trace ledger file at ledger_path to
        confirm the trace is ACTIVE and trace_id matches.
     d. Log span_start to the ledger using the PROVIDED
        span_id (via Eval Instrumentation LOG_SPAN).

   BRANCH B — No trace context, OR trace context is
   malformed/incomplete (any field null or missing):
     a. Call START_TRACE to create a new session.
     b. START_TRACE returns a trace context block with a
        freshly generated root span_id.
     c. Use THAT root span_id. Do NOT reuse any span_id
        from a partial/malformed context block.
     d. Log span_start using the root span_id from
        START_TRACE.

   CRITICAL: There is no middle ground. Either ALL six
   fields are present and valid (Branch A) or you start
   fresh (Branch B). Never mix a provided span_id with
   a new trace, and never generate a new span_id when
   a valid one was provided.

2. Only AFTER span_start succeeds, proceed with the
   skill's actual work below.
```

**Why this is reliable:** The model cannot do the skill's real work without the trace context, because:

- It needs `parent_span_id` to know its position in the skill tree.
- It needs `span_id` (provided by the caller) to log its start.
- It needs `ledger_path` to know where to find shared state.
- The preamble is the FIRST instruction — same position as Claude Code's "read the SKILL.md first" pattern, which has high compliance.
- The branching logic is binary with no ambiguous middle state: either the full context is valid (use it) or it isn't (start fresh). This prevents the failure mode where a partially-parsed context block leads to a mismatched span_id.

**Why it's not 100%:** The model could theoretically skip the preamble and jump straight to the skill's main instructions. This is rare but possible in long contexts. The mitigation is the invariant check in Step 8 — if a skill produces output but never logged a `span_start`, `FINALIZE_TRACE` catches it.

**The first skill a team member runs:** The team member calls `START_TRACE` itself (either in the preamble's step 1 fallback, or before invoking its first skill). `START_TRACE` creates the team member's ledger file, generates the `TRACE_ID`, writes the header line, and returns the trace context block including a root `span_id`. For all subsequent child skill invocations, the team member generates the child's `span_id` before invocation and passes it in.

**Estimated reliability:** ~90-95%. The preamble-as-first-instruction pattern is one of the most reliable prompt patterns available.

### Mechanism 2: Skill End Hooks — Caller-Owned, Not Skill-Owned

**The problem:** The model doesn't "know" it's about to finish. It might error midway. It might get interrupted by a turn boundary. Relying on the skill itself to log its own end is fragile.

**The solution:** Invert the responsibility. The **caller** (the team member agent running a parent skill that invokes a child skill) owns the end hook, not the child skill.

**How it works:**

The caller follows this pattern when invoking any child skill:

```
1. Generate a span_id for the child skill.
2. Prepare trace context block for child skill
   (set parent_span_id to current span, include the
   generated span_id).
3. Invoke child skill with trace context.
4. AFTER the child skill returns (or errors), the CALLER
   logs span_end using the same span_id it generated
   in step 1.
```

**The child skill is responsible for:**

- Logging its own `span_start` using the caller-provided `span_id` (via the preamble — Mechanism 1)
- Doing its work (or determining it should skip — see Step 4)
- Writing a `tool_attestation` event listing tools it actually called (Mechanism 5)
- Returning its output (including `"action": "skipped"` if applicable)

**The child skill is NOT responsible for:**

- Generating its own `span_id` — the caller provides it
- Logging its own `span_end` — the caller does this

**Why this is reliable:** The caller always gets control back after a child skill completes. Even if the child errored, the caller sees the error and can log `span_end` with `status: "error"`. Even if the child skipped, the caller sees the skip response and logs `span_end` with `status: "skipped"` plus the `skip_reason`. Since the caller generated the `span_id`, it always has the correct reference for the `span_end` — no communication gap.

**For the team member's top-level span:** The team member agent itself logs the top-level `span_end` *before* calling `FINALIZE_TRACE`. This is an explicit step in the session lifecycle (see Session Lifecycle). The team member logs its root span's `span_end` with the final status and output summary, then calls `FINALIZE_TRACE` which handles validation and export.

**Estimated reliability:** ~95-98%. The caller always regains control unless the entire session crashes.

### Mechanism 3: Tool Call Logging — Post-Hoc, Not Pre-Announced

**The problem:** The model doesn't "pre-announce" tool calls. In the natural-language orchestration model, the model decides to call `view`, calls it, gets the result, and moves on. There's no middleware layer where you can inject a "before" hook.

**The wrong approach:** "Before calling any tool, log a `span_start` for it." This requires the model to pause its natural execution flow, do a side-task (logging), then resume. It's unreliable and disrupts the model's reasoning.

**The right approach:** Log tool calls **after** they happen, with both timestamps reconstructed.

**How it works:**

The skill's instructions include a periodic checkpoint pattern instead of per-tool hooks:

```
## TOOL CALL LOGGING

After completing a logical group of tool calls (e.g., after
reading all input files, after completing a set of edits,
after generating output), log them as a batch:

For each tool call you made since the last checkpoint:
- Log a span with type "tool_call"
- Set start_time and end_time based on when the call occurred
- Include the tool name, input params, and output summary
- Set parent_span_id to this skill's span_id
```

**The batch logging pattern produces spans like:**

```json
{"span_id": "span-04", "type": "tool_call", "name": "view",
 "status": "ok",
 "start_time": "2025-02-12T10:01:02Z",
 "end_time": "2025-02-12T10:01:03Z",
 "input": {"params": {"path": "/mnt/user-data/uploads/draft.md"}},
 "output": {"summary": "847 lines, 6 sections"},
 "parent_span_id": "span-01"}
```

**Why this is more reliable than pre/post hooks per tool:**

- The model doesn't have to interrupt its natural flow.
- Logging happens at natural breakpoints (between logical phases of work), not mid-reasoning.
- The model has full information about what it did (tool name, params, results) because it already happened.
- Checkpoint logging is a simpler instruction to comply with than "wrap every single tool call."

**The tradeoff:** Timestamps are approximate (the model reconstructs them, it doesn't capture them in real-time). `duration_ms` values are estimates. For eval purposes, this is fine — you care about "which tools were called with what inputs/outputs," not sub-second timing precision.

**Estimated reliability:** ~85-90%. Lower than the other mechanisms because it requires the model to remember a batch of tool calls. The mitigation is the tool attestation (Mechanism 5), which provides a single high-reliability checkpoint to cross-reference.

### Mechanism 4: Condition Evaluation Logging

For any condition evaluation (branching logic), the skill logs a `condition_eval` event at the decision point:

```json
{"event": "condition_eval", "span_id": "span-03",
 "condition_key": "prd_has_missing_sections",
 "value": true, "reasoning": "Sections 4 and 6 are absent"}
```

This follows the same batch-checkpoint pattern as tool calls — the model logs the condition evaluation when it naturally makes the decision, not as a separate pre-announced step.

Condition evals are especially important for the **early exit / skip handling** (Step 4). When a skill determines it has no work to do, the `condition_eval` event provides the evidence trail for why the skip happened, and `FINALIZE_TRACE` validation can confirm the skip was justified.

### Mechanism 5: Tool Attestation — High-Reliability Summary Checkpoint

**The problem with tool call logging (Mechanism 3):** Batch logging has ~85-90% reliability. When a tool span is missing from the ledger, `FINALIZE_TRACE` validation can't distinguish between "the tool was called but the logging was dropped" and "the tool was never called at all." This ambiguity undermines eval reliability.

**The solution:** Each skill writes a **tool attestation** event as its final act before returning to the caller. This is a single, structured summary of which tools the skill actually invoked during its execution:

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

**Why this is more reliable than per-tool logging:**

- It's a **single write** at a natural transition point (skill completion), not N writes during active work.
- The model doesn't need to remember individual tool calls in order — just the set of tool names it used.
- It's the last thing the skill does before returning, which is a high-compliance position (analogous to a function's return statement).

**How `FINALIZE_TRACE` uses the attestation:**

At validation time, for each skill span, the system cross-references three sources:

1. **Manifest:** What tools are expected (`always` / `conditional` / `fallback`)?
2. **Tool spans:** What tool calls were logged via batch checkpoints (Mechanism 3)?
3. **Attestation:** What tools does the skill itself claim to have called?

This produces three distinct diagnostic cases:

| Manifest says | Tool span exists | Attestation includes tool | Diagnosis |
|---|---|---|---|
| `always` | Yes | Yes | ✅ Correct |
| `always` | No | Yes | ⚠️ Tool was called, logging hook dropped |
| `always` | No | No | ❌ Tool was never called — real violation |
| `always` | Yes | No | ⚠️ Attestation incomplete — review skill |
| `conditional` (true) | No | No | ❌ Condition met but tool not called |
| `conditional` (false) | No | No | ✅ Correct — condition not met |

The attestation eliminates the most damaging ambiguity: false-positive "missing tool" flags that are actually just dropped logging hooks.

**When all three sources disagree, there is no ground truth.** If the manifest says `always`, the tool span exists, but the attestation omits the tool — or the manifest says `always`, the attestation includes the tool, but a tool span shows a *different* tool name — you cannot programmatically determine what actually happened. The model is both the executor and the reporter; when its two self-reports (spans and attestation) conflict with each other *and* the manifest, the system has exhausted its ability to disambiguate automatically.

In this case, `FINALIZE_TRACE` flags the span as `"three_way_conflict"` in the `validation_summary` with all three data points attached. This is an explicit escalation to human review — the system does not guess, does not default to any source, and does not suppress the conflict. Three-way conflicts should be rare (they require two independent hooks to both fail in contradictory ways), but when they occur, only a human examining the actual output can determine what happened.

**Estimated reliability:** ~92-95%. Higher than batch tool-call logging because it's a single checkpoint at a natural transition point.

### Mechanism 6: Heartbeat Events — Activity Signal for Orchestrator

**The problem:** Batch tool-call logging (Mechanism 3) creates legitimate silent periods where the team member is actively working but hasn't written to the ledger or inbox. The orchestrator's timeout mechanism would misinterpret these as stalls.

**The solution:** Team members emit lightweight heartbeat events at a fixed interval (every ~60 seconds) to the orchestrator inbox, independent of span logging. Each heartbeat includes a brief description of current activity.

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

**How heartbeats are emitted:**

The tracing preamble in each `SKILL.md` includes a heartbeat instruction:

```
## HEARTBEAT

While doing active work, emit a heartbeat event to the
orchestrator inbox approximately every 60 seconds:
- Include your current activity as a brief description
- Include the span_id of the skill you're currently in
- Use the Eval Instrumentation LOG_SPAN action with
  event_type "heartbeat"

Heartbeats do NOT go to your ledger — only to the
orchestrator inbox.
```

**Key design property:** Heartbeats are written **only to the orchestrator inbox**, not to the team member's ledger. The ledger remains a clean record of spans and attestations. The inbox is the orchestrator's activity feed.

**How the orchestrator uses heartbeats:**

- If the orchestrator sees heartbeats but no span events for a while, the team member is actively working in a batch phase — no intervention needed.
- If the orchestrator sees **neither** heartbeats nor span events for 90 seconds, that's a genuine stall — trigger the timeout intervention.
- The `activity` field in the heartbeat lets the orchestrator assess whether the team member is on-track without needing to interrupt and ask.

**Estimated reliability:** ~85-90%. Higher than at shorter intervals because the model only needs to interrupt its work once per minute — a much less disruptive cadence. Partial compliance is sufficient — even sporadic heartbeats prevent false timeout triggers.

### Combined Reliability Model

| Hook Type | Owner | Mechanism | Est. Reliability | Failure Detection |
|---|---|---|---|---|
| Skill start | Child skill (preamble) | Hard dependency — trace context is required input | ~90-95% | FINALIZE: skill output exists but no `span_start` logged |
| Skill end | Caller (parent skill within team member) | Caller logs child's end using caller-generated `span_id` | ~95-98% | FINALIZE: orphaned spans (start with no end) |
| Tool calls | Child skill (batch) | Post-hoc checkpoint logging | ~85-90% | Tool attestation cross-reference + manifest `always` validation |
| Tool attestation | Child skill (single checkpoint) | Summary of all tools called, written before return | ~92-95% | FINALIZE: missing attestation flagged; manifest cross-ref |
| Condition evals | Child skill (inline) | Logged at branch point decision time | ~85-90% | FINALIZE: conditional tool invoked but no `condition_key` logged |
| Heartbeats | Team member (periodic) | Lightweight activity signal to inbox only (~60s) | ~85-90% | Absence triggers timeout intervention |

**The defense-in-depth principle:** No single hook needs to be 100% reliable because `FINALIZE_TRACE`'s manifest-based validation — now augmented by tool attestation — catches what the hooks miss. The hooks give you span-level granularity when they work. The attestation gives you skill-level tool correctness. The manifest validation gives you pipeline-level completeness checking.

**Improving reliability over time:** As you run traces and review the `validation_summary` in LangSmith, you'll see which skills most frequently drop hooks. Those skills get targeted `SKILL.md` prompt improvements. The system is self-correcting — the tracing layer tells you where the tracing layer itself is failing.

---

## Step 7: Orchestrator Inbox — Centralized Verification Feed

The orchestrator is a supervisor that delegates work and verifies behavior. It needs to know what's happening across its team — which skills are starting, which are completing, which are skipping, which are erroring, and critically, **whether team members are staying within the bounds of their assigned skill manifest** — without modifying any team member's ledger.

### The Mechanism: Push-Based Events to a Shared Inbox

Every time a team member's ledger file is appended to (via `LOG_SPAN`), the Eval Instrumentation skill **simultaneously pushes a structured event** to the shared orchestrator inbox via the atomic dual-write (see Step 2). The orchestrator reads this single file for all team member activity.

**Location:** `/mnt/user-data/outputs/trace/orchestrator_inbox.jsonl`

### Cursor-Based Reading

The inbox is append-only and grows throughout the session. To avoid re-reading and re-parsing the entire file on every checkpoint, the inbox reader maintains a **cursor file** that tracks how far it has read:

**File:** `/mnt/user-data/outputs/trace/orchestrator_cursor.json`

```json
{
  "last_line_read": 247,
  "last_timestamp": "2025-02-12T10:03:15Z",
  "reader": "monitor-agent"
}
```

**How it works:**

1. On each checkpoint, the reader runs `tail -n +248 orchestrator_inbox.jsonl` (line after the cursor) to get only new events.
2. It processes the new lines — filtering by `agent_id`, cross-referencing against the manifest, detecting violations and timeouts.
3. It updates `orchestrator_cursor.json` with the new line count and timestamp.
4. If the cursor file doesn't exist (first read), the reader starts from line 1.

**Who owns the cursor:** Exactly one entity reads the inbox at any time. For pipelines with ≤2 concurrent agents, the orchestrator reads the inbox directly and owns the cursor. For pipelines with 3+ concurrent agents, the Monitor Agent reads the inbox and owns the cursor. They never both read — delegation means handoff, not duplication. The `reader` field in the cursor file records who owns it, so a stale cursor from a different reader is detectable.

**Cost:** Read cost per checkpoint is proportional to *new* events since the last read, not total events. The inbox still grows unbounded during a session, but since it's only appended to and read forward, this has no performance impact. The full inbox file is available for post-session analysis if needed.

Each event is a minimal summary of what just changed, tagged with the source agent:

```json
{
  "event_type": "span_start",
  "span_id": "span-08",
  "skill_name": "prd_section_generator",
  "agent_id": "agent-a",
  "timestamp": "2025-02-12T10:02:00Z",
  "trace_id": "abc-123"
}
```

```json
{
  "event_type": "span_end",
  "span_id": "span-08",
  "skill_name": "prd_section_generator",
  "agent_id": "agent-a",
  "status": "skipped",
  "skip_reason": "PRD already contains all required sections",
  "timestamp": "2025-02-12T10:02:03Z",
  "trace_id": "abc-123"
}
```

```json
{
  "event_type": "tool_call",
  "span_id": "span-04",
  "tool_name": "view",
  "agent_id": "agent-a",
  "status": "ok",
  "timestamp": "2025-02-12T10:01:03Z",
  "trace_id": "abc-123"
}
```

```json
{
  "event_type": "tool_attestation",
  "span_id": "span-01",
  "skill_name": "prd_structure_analyzer",
  "agent_id": "agent-a",
  "tools_called": ["view", "create_file"],
  "timestamp": "2025-02-12T10:03:00Z",
  "trace_id": "abc-123"
}
```

```json
{
  "event_type": "condition_eval",
  "span_id": "span-03",
  "condition_key": "prd_has_missing_sections",
  "value": false,
  "agent_id": "agent-a",
  "timestamp": "2025-02-12T10:01:30Z",
  "trace_id": "abc-123"
}
```

```json
{
  "event_type": "heartbeat",
  "agent_id": "agent-a",
  "trace_id": "abc-123",
  "active_span_id": "span-01",
  "activity": "Analyzing PRD section structure via view tool",
  "timestamp": "2025-02-12T10:01:15Z"
}
```

### Event Types

| Event Type | Emitted When | Key Fields | Written To |
|---|---|---|---|
| `span_start` | A skill begins execution | `skill_name`, `agent_id` | Ledger + Inbox |
| `span_end` | A skill completes (any status) | `skill_name`, `status`, `skip_reason` (if skipped) | Ledger + Inbox |
| `tool_call` | A tool call span is logged | `tool_name`, `status` | Ledger + Inbox |
| `tool_attestation` | A skill finishes and attests its tool usage | `skill_name`, `tools_called` | Ledger + Inbox |
| `condition_eval` | A branching condition is evaluated | `condition_key`, `value` | Ledger + Inbox |
| `error` | A span ends with error status | `skill_name` or `tool_name`, `error_summary` | Ledger + Inbox |
| `heartbeat` | Periodic activity signal (~every 60s) | `active_span_id`, `activity` | Inbox only |

### How the Orchestrator Uses the Inbox for Verification

The orchestrator reads the shared inbox at natural checkpoints and cross-references against the **skill manifest** to verify correctness. It filters events by `agent_id` to assess each team member. For pipelines with 3+ concurrent agents, this verification is delegated to the Monitor Agent, which reads the inbox continuously and reports findings to the orchestrator (see Monitor Agent section in The Agent Team Model).

**Manifest-based verification patterns:**

1. **Unauthorized skill invocation:** The orchestrator assigned Agent A to run `prd_structure_analyzer`. The inbox shows a `span_start` from Agent A for `prd_formatting_fixer` — a skill not in Agent A's assignment. The orchestrator flags this and tells Agent A to stop and retry with only the assigned skills.

2. **Unauthorized tool usage:** The manifest says `prd_structure_analyzer` uses `view` (always) and `create_file` (conditional). The inbox shows a `tool_call` from Agent A for `bash_tool`. The orchestrator detects this is not in the manifest for that skill and tells Agent A to retry without using `bash_tool`. The orchestrator can also cross-reference the `tool_attestation` for additional confirmation.

3. **Missing required skill:** The orchestrator assigned Agent A to run both `prd_structure_analyzer` and `prd_section_generator` (conditional). The inbox shows a `FINALIZE_TRACE` event from Agent A but no `span_start` for `prd_section_generator`, and the condition `prd_needs_section_generation` was logged as `true`. The orchestrator tells Agent A the conditional skill should have run and to retry.

4. **Invalid status patterns:** The inbox shows a `span_end` from Agent A with `status: "skipped"` for an `always` skill in the manifest. The orchestrator flags this for review — an `always` skill should not be skippable.

**Example orchestrator verification logic:**

```
Read orchestrator_cursor.json to get last_line_read.
Read new events: tail -n +<last_line_read + 1>
  orchestrator_inbox.jsonl

For each agent_id in assigned team:
  Filter new events by agent_id.

  For each span_start event:
     - Is this skill_name in the assigned task list? If NO →
       tell member: "You ran [skill_name] which was not
       assigned. Stop and retry with only: [assigned skills]."

  For each tool_call event:
     - Is this tool_name in the manifest for the active skill?
       If NO → tell member: "[tool_name] is not in the
       manifest for [skill_name]. Retry without this tool."

  For each tool_attestation event:
     - Cross-reference tools_called against manifest.
       Flag any unexpected tools. Flag any missing
       'always' tools.

  For each span_end event:
     - If status is "error": read error details. Decide:
       tell member to retry, or reassign.
     - If status is "skipped" on an "always" skill: flag for
       review. Tell member: "[skill_name] is marked 'always'
       in the manifest but you skipped it. Verify your
       precondition logic and retry if needed."

  For each condition_eval event:
     - Record the value. Cross-reference with dependent
       conditional skills at finalize time.

  Check heartbeats and last event timestamp for timeout
  detection (see below).

Update orchestrator_cursor.json with new last_line_read.
```

### Orchestrator Timeout Mechanism (Heartbeat-Aware)

The orchestrator detects stalled team members using a two-signal approach:

1. **No events AND no heartbeats for 90 seconds:** This is a genuine stall. The orchestrator (or its delegated monitor agent — see below) triggers an intervention.
2. **No events but heartbeats are present:** The team member is actively working (likely in a batch tool-call phase). No intervention — the heartbeat's `activity` field tells the orchestrator what's happening.
3. **Events are flowing normally:** No action needed.

**When a genuine stall is detected (90 seconds, no signal):**

1. **The orchestrator tells the team member:** "I haven't seen any activity from you in 90 seconds. Summarize what you are currently doing and return your status to me."

2. **The team member responds** with a summary of its current activity (what skill it's in, what tool call it's waiting on, what it's processing).

3. **The orchestrator evaluates the summary** against the skill manifest:
   - If the team member is on track (doing expected work that's just taking time), the orchestrator resets the timeout window and lets the member continue.
   - If the team member is off-track (doing work outside the manifest, stuck in a loop, working on the wrong input), the orchestrator tells the member **what went wrong and how to retry in the correct skill manifest pattern.** For example: "You're currently running `bash_tool` inside `prd_structure_analyzer`, but the manifest says `bash_tool` is only a `fallback` for when `view` fails. Retry using `view` first."

4. **Timeout escalation:** If the team member doesn't respond to the timeout prompt within another 90 seconds, or if two consecutive timeout interventions occur for the same skill, the orchestrator marks that team member's task as `stalled` and can choose to reassign the work to another agent.

**Timeout configuration** lives in `secrets.env`:

```
ORCHESTRATOR_EVENT_TIMEOUT_SECONDS=90
ORCHESTRATOR_TIMEOUT_ESCALATION_COUNT=2
```

### Why a Shared Inbox, Not Per-Agent Event Streams

In v3, each agent had its own `events.jsonl` that the orchestrator had to independently discover and poll. The shared inbox provides:

- **Centralized reads:** The orchestrator (or Monitor Agent) reads one file with a cursor, processing only new events since the last checkpoint. Read cost scales with new events, not total events.
- **Simplified orchestrator logic:** No need to discover agent directories or handle the case where an agent's event file doesn't exist yet. One cursor file tracks reading progress.
- **Interleaved timeline:** Events from all agents are in chronological order, giving the orchestrator a natural "global timeline" view of the pipeline.
- **Atomic consistency with ledgers:** The dual-write ensures the inbox and each agent's ledger stay in sync (see Step 2).

---

## Step 8: Use the Trace Ledger as the Persistence + Validation Mechanism

Before logging any span, the Eval Instrumentation skill reads the team member's ledger file to confirm:

- A trace exists
- `TRACE_ID` matches the "current trace"
- Parent span exists (if provided)

If the invariant fails (missing trace, mismatched `TRACE_ID`, broken parent chain), the behavior is a **hard stop**:

- **For all span types:** Reject the write (both the ledger append and the inbox push). Return an error to the calling skill: explain what invariant was violated and what the team member needs to do to fix it (e.g., call `RESUME_TRACE`, check the `parent_span_id`, restart the trace).
- The team member is responsible for correcting the issue. If the team member can't self-correct, the error propagates up — the inbox shows the problem, and the orchestrator intervenes with specific retry instructions.

There are no "best-effort" or "warning-and-continue" modes. Every span either passes validation and gets logged (to both ledger and inbox atomically), or it fails and the team member must correct the issue. This eliminates silent corruption in the trace data.

---

## Step 9: Solve Cross-Turn Persistence

The `/home/claude` filesystem resets between tasks. If a team member's skill tree spans multiple user messages, the trace context block (which lives in the model's context window) disappears.

**Solution:** Each team member's ledger file lives in `/mnt/user-data/outputs/` (which persists), and the `RESUME_TRACE` action rehydrates from it.

**Rehydration protocol (the `RESUME_TRACE` action):**

1. Read `/mnt/user-data/outputs/trace/agents/<agent_id>/current_trace.jsonl`
2. If it exists and has an open trace (no FINALIZE event logged):
   a. Extract the `trace_id` from the header line.
   b. **Walk the ledger to find the last open span:** Scan all `span_start` events and match them against `span_end` events. The most recent `span_start` with no corresponding `span_end` is the currently active span — use its `span_id` as the `parent_span_id`.
   c. If all spans are closed (every `span_start` has a `span_end`), use the root span as `parent_span_id` — the team member is between skills.
3. Reconstruct the trace context block from the ledger itself — the file is the source of truth, not the model's memory.
4. Continue logging.

If the file doesn't exist or the trace is already finalized, `RESUME_TRACE` fails cleanly: "No active trace found. Call `START_TRACE` to begin a new one."

**Why walking for open spans is correct:** The naive approach (v3) was to take the last line's `span_id`, but the last line could be a `span_end`, a `tool_call`, a `condition_eval`, or a `tool_attestation` — none of which necessarily represent the correct parent for the next piece of work. Walking for unmatched `span_start` events reconstructs the actual nesting state.

The model's "memory" of the trace context is a convenience cache that gets rebuilt from the file every turn.

---

## Step 10: Generate the Skill Manifest Dynamically at Session Start (Bootstrap Skill)

Instead of a static manifest file that gets stale, a dedicated **Skill Manifest Command** runs at the start of each session and generates the manifest by reading the actual skill tree.

### Bootstrap Exemption

The Skill Manifest Command is a **bootstrap skill**. It runs **untraced**.

**Rationale:** The manifest defines what skills exist and how they should behave. It must exist *before* any traced skill can run, because `FINALIZE_TRACE` validation depends on it. Tracing the manifest command itself would create a circular dependency — the command would need a manifest to validate against, but it's the thing generating the manifest.

The Skill Manifest Command's observable output *is* the manifest file itself (`skill_manifest.json`). If the command fails, there's no manifest, and the session cannot proceed. If the command succeeds, the file exists and is inspectable. No tracing infrastructure is needed to verify this — file existence is sufficient.

However, file existence alone does not verify *correctness* — the manifest could be generated with wrong necessity classifications, missing skills, or malformed JSON that passes schema validation but misrepresents the skill tree. To mitigate this, the Skill Manifest Command also produces a **manifest validation report** alongside the manifest:

**File:** `/mnt/user-data/outputs/trace/skill_manifest_report.json`

```json
{
  "generated_at": "2025-02-12T10:00:00Z",
  "manifest_checksum": "sha256:e3b0c44298fc1c149...",
  "skill_count": 7,
  "skills_discovered": [
    "prd_structure_analyzer",
    "prd_section_generator",
    "prd_formatting_fixer",
    "..."
  ],
  "tool_mappings_summary": {
    "always": 12,
    "conditional": 5,
    "fallback": 3
  },
  "ambiguities": [
    {
      "skill": "prd_formatting_fixer",
      "tool": "bash_tool",
      "reason": "Context says 'may use bash_tool for complex reformatting' — unclear if conditional or always",
      "defaulted_to": "conditional"
    }
  ],
  "warnings": [],
  "status": "generated_with_ambiguities"
}
```

The `manifest_checksum` is a SHA-256 hash of the `skill_manifest.json` file contents. This allows the orchestrator (or a human reviewer) to verify that the manifest hasn't been modified after generation. The `ambiguities` array surfaces every case where the command couldn't confidently classify a tool or skill reference, including what it defaulted to — so incorrect defaults can be caught before they produce false validation flags downstream.

The orchestrator should read this report before delegating tasks. If `status` is `"generated_with_ambiguities"`, the orchestrator can present the ambiguities to the human operator or proceed with the defaults and flag the ambiguous classifications in any subsequent validation summaries.

The bootstrap exemption applies **only** to the Skill Manifest Command. All other skills follow the standard tracing preamble.

### The Skill Manifest Schema

The manifest conforms to the following schema. The key feature is the three-way necessity enum (`always` / `conditional` / `fallback`) that models conditional logic — tools and skills that are referenced but not always used.

```json
{
  "$schema": "http://json-schema.org/draft-07/schema#",
  "title": "SkillManifest",
  "type": "object",
  "required": ["manifest_version", "generated_at",
                "generator", "skills"],
  "properties": {
    "manifest_version": {
      "type": "string",
      "description": "Schema version for the manifest itself"
    },
    "generated_at": {
      "type": "string",
      "format": "date-time"
    },
    "generator": {
      "type": "string",
      "description": "Name/path of the skill manifest command
                      that produced this"
    },
    "skills": {
      "type": "object",
      "additionalProperties": {
        "$ref": "#/definitions/SkillEntry"
      }
    }
  }
}
```

### SkillEntry Definition

```json
"SkillEntry": {
  "type": "object",
  "required": ["skill_path", "description", "tool_usage",
               "skill_invocations", "inputs", "outputs"],
  "properties": {
    "skill_path": {
      "type": "string",
      "description": "Filesystem path to the SKILL.md"
    },
    "description": {
      "type": "string",
      "description": "One-line purpose of this skill"
    },
    "context_files": {
      "type": "array",
      "items": { "$ref": "#/definitions/ContextFileRef" },
      "description": "Other .md or data files this skill reads"
    },
    "tool_usage": {
      "type": "array",
      "items": { "$ref": "#/definitions/ToolUsageEntry" }
    },
    "skill_invocations": {
      "type": "array",
      "items": { "$ref": "#/definitions/SkillInvocationEntry" }
    },
    "inputs": {
      "type": "array",
      "items": { "$ref": "#/definitions/IOField" }
    },
    "outputs": {
      "type": "array",
      "items": { "$ref": "#/definitions/IOField" }
    }
  }
}
```

### ToolUsageEntry Definition

```json
"ToolUsageEntry": {
  "type": "object",
  "required": ["tool_name", "necessity", "purpose"],
  "properties": {
    "tool_name": { "type": "string" },
    "necessity": {
      "type": "string",
      "enum": ["always", "conditional", "fallback"],
      "description": "always: used every run.
        conditional: used only when condition is met.
        fallback: used only when primary path fails."
    },
    "condition": {
      "type": "string",
      "description": "Human-readable condition under which
        this tool is used. Required when necessity
        is conditional."
    },
    "condition_key": {
      "type": "string",
      "description": "Machine-readable key that maps to a
        runtime boolean."
    },
    "purpose": {
      "type": "string",
      "description": "What the tool is doing in this
        skill's context"
    },
    "expected_count": {
      "type": "object",
      "properties": {
        "min": { "type": "integer" },
        "max": { "type": "integer",
                 "description": "null means unbounded" }
      }
    }
  }
}
```

### SkillInvocationEntry, ContextFileRef, and IOField Definitions

```json
"SkillInvocationEntry": {
  "type": "object",
  "required": ["skill_name", "necessity", "purpose"],
  "properties": {
    "skill_name": { "type": "string" },
    "necessity": {
      "type": "string",
      "enum": ["always", "conditional", "fallback"]
    },
    "condition": { "type": "string" },
    "condition_key": { "type": "string" },
    "purpose": { "type": "string" }
  }
},
"ContextFileRef": {
  "type": "object",
  "required": ["path", "purpose"],
  "properties": {
    "path": { "type": "string" },
    "purpose": { "type": "string" }
  }
},
"IOField": {
  "type": "object",
  "required": ["name", "necessity"],
  "properties": {
    "name": { "type": "string" },
    "type": { "type": "string" },
    "description": { "type": "string" },
    "necessity": {
      "type": "string",
      "enum": ["required", "conditional"]
    },
    "condition": {
      "type": "string",
      "description": "When necessity is conditional,
        describes when this field is present"
    }
  }
}
```

### How Conditional Logic Works

The `necessity` field on tools and skill invocations is the key:

- **`always`** — if this tool/skill wasn't invoked during the run, that's a real problem. Flag it in validation.
- **`conditional`** — check the `condition_key`. During execution, the skill logs a `condition_eval` event with that key and a boolean value. If the condition was true and the tool wasn't called, flag it. If the condition was false and the tool wasn't called, that's correct behavior. No false positives.
- **`fallback`** — only expected when a primary path failed. Absence is the happy path.

### Manifest Example

```json
{
  "prd_structure_analyzer": {
    "skill_path": "/mnt/skills/user/prd_pipeline/
                    structure_analyzer/SKILL.md",
    "description": "Analyzes draft PRD structure and
                    identifies gaps",
    "tool_usage": [
      {
        "tool_name": "view",
        "necessity": "always",
        "purpose": "Read the draft PRD file",
        "expected_count": { "min": 1, "max": 3 }
      },
      {
        "tool_name": "create_file",
        "necessity": "conditional",
        "condition": "Draft PRD is missing required sections",
        "condition_key": "prd_has_missing_sections",
        "purpose": "Generate placeholder sections",
        "expected_count": { "min": 1, "max": null }
      },
      {
        "tool_name": "bash_tool",
        "necessity": "fallback",
        "condition": "view tool fails to read the file",
        "condition_key": "view_tool_failed",
        "purpose": "Fallback file reading via cat or hexdump",
        "expected_count": { "min": 1, "max": 1 }
      }
    ],
    "skill_invocations": [
      {
        "skill_name": "prd_section_generator",
        "necessity": "conditional",
        "condition": "PRD is missing 2+ required sections",
        "condition_key": "prd_needs_section_generation",
        "purpose": "Generate content for missing sections"
      }
    ],
    "inputs": [
      {
        "name": "draft_prd_path",
        "type": "string",
        "description": "Path to the draft PRD file",
        "necessity": "required"
      }
    ],
    "outputs": [
      {
        "name": "structure_assessment",
        "type": "object",
        "description": "Analysis of PRD completeness",
        "necessity": "required"
      },
      {
        "name": "generated_sections",
        "type": "array",
        "description": "Sections that were generated",
        "necessity": "conditional",
        "condition": "When missing sections are detected"
      }
    ]
  }
}
```

### What the Skill Manifest Command Does

The command is a bootstrap skill that runs once at session start, **untraced**:

1. **Discover all skills.** Read the skill directory tree and find every `SKILL.md` file.
2. **Parse each `SKILL.md`.** For each skill, extract: the skill's stated purpose (from description/header), any tool names referenced in the instructions, any references to other skills (cross-reference against the discovered skill list), any `.md` context files referenced, and input/output expectations from the skill's instructions.
3. **Classify necessity.** For each tool and skill reference, read the surrounding context:
   - Unconditional language ("always", "first", "must") → `always`
   - Conditional language ("if", "when", "only when") → `conditional` (extract the condition and generate a `condition_key`)
   - Fallback language ("if X fails", "otherwise", "as backup") → `fallback`
4. **Write the manifest** to `/mnt/user-data/outputs/trace/skill_manifest.json`, conforming to the schema.
5. **Validate the output** against the schema (quick JSON Schema validation).
6. **Generate the validation report** to `/mnt/user-data/outputs/trace/skill_manifest_report.json`, including the manifest checksum, skill count, tool mapping summary, and any ambiguities.
7. **Report ambiguities.** When the command can't confidently classify a tool reference as `always` vs `conditional` from natural language alone, it includes the ambiguity in the report with its default classification, rather than guessing silently.

---

## Step 11: Export to LangSmith at FINALIZE_TRACE

When a team member completes all its assigned work, it first logs its top-level `span_end` (see Step 6, Mechanism 2), then calls `FINALIZE_TRACE` on its own ledger, which:

1. Reads the full ledger from `/mnt/user-data/outputs/trace/agents/<agent_id>/current_trace.jsonl`
2. Reads the manifest from `/mnt/user-data/outputs/trace/skill_manifest.json`
3. **Runs validation (with attestation cross-reference):**
   - For every `always` tool/skill in the manifest that this team member was assigned: was it invoked? If not, check the tool attestation. If the attestation includes the tool, flag as "logging hook dropped" (⚠️ warning). If the attestation also doesn't include the tool, flag as "tool never called" (❌ error). Was it `skipped`? If so, flag with `skip_reason` attached.
   - For every `conditional` tool/skill: was the `condition_key` logged? What was its value? Does the invocation/non-invocation/skip match? If not, flag. Cross-reference attestation for disambiguation.
   - For every `fallback` tool/skill: was the primary path failure logged? Does fallback invocation/non-invocation match? If not, flag.
   - For every span: do inputs/outputs match the expected IO fields from the manifest?
   - Were any tools invoked that aren't in the manifest at all? Flag as unexpected. Cross-reference attestation — if the attestation also lists the unexpected tool, it's confirmed.
   - Are there any `skipped` spans where the `condition_eval` doesn't justify the skip? Flag as suspicious.
   - Are there any skills missing their `tool_attestation` event? Flag as attestation compliance issue.
4. Attaches the `validation_summary` to the top-level trace as metadata.
5. Reads `secrets.env` for the LangSmith API key and `AGENT_ID`.
6. Converts each ledger line into a LangSmith `RunCreate` object (parent-child hierarchy maps directly via `parent_run_id`).
7. Sets top-level Run metadata:
   - `agent_id` — from the ledger header
   - `validation_summary` — the pass/fail breakdown from step 3, including attestation cross-reference results
   - `skill_count` — number of skill spans in the trace
   - `tool_count` — number of tool spans in the trace
   - `skipped_count` — number of skills that were invoked but skipped
   - `attestation_count` — number of skills that wrote tool attestations
   - `hook_drop_count` — number of tools attested but not logged (disambiguation wins)
   - `total_duration_ms` — wall-clock time for the full trace
8. Attaches the raw JSONL ledger file as an artifact on the top-level Run (name: `"trace_ledger.jsonl"`, `mime_type: "application/jsonl"`).
9. Posts the trace (Runs + attachments) to LangSmith via their SDK/API.
10. Archives the ledger: moves `current_trace.jsonl` to `trace/archive/<agent_id>/<trace_id>/trace.jsonl`.

If the LangSmith API key is missing or the API call fails, the trace still gets archived locally. You can always re-export later from the archive.

**What you see in LangSmith:** Each team member's trace appears as a separate top-level Run with that member's `agent_id`. Click into a trace → see the nested skill → tool hierarchy. Each span has its inputs, outputs, timing, and status. Skipped skills are clearly visible with their `skip_reason`. Tool attestation mismatches are surfaced in the validation summary — you can immediately see which tools were genuinely missing vs. which had their logging hooks dropped. You can filter by agent to compare how different team members' runs behave on the same input PRD. No manual diffing required.

---

## Step 12: Ledger Lifecycle, Invalidation, and Error Recovery

Each team member's ledger file is the source of truth for that member's tracing. Its lifecycle must be explicit, with clear rules for when it's created, when it's valid, when it's stale, and when it's destroyed.

### Ledger States

Each team member's ledger can be in exactly one of five states at any point:

| State | Meaning | File Exists? | Has FINALIZE event? |
|---|---|---|---|
| EMPTY | No active session. Clean slate. | No | N/A |
| ACTIVE | Session in progress. Spans being logged. | Yes | No |
| FINALIZED | Session complete. Awaiting archive. | Yes | Yes |
| ARCHIVED | Moved to `trace/archive/`. Active slot cleared. | No (moved) | Yes (in archive) |
| INVALID | Failed invariant check. Requires intervention. | Yes | Possibly corrupt |

### State Transitions

```
EMPTY ──START_TRACE──▶ ACTIVE
                         │
    ├──LOG_SPAN──▶ ACTIVE (append, stay in state)
                         │
    ├──RESUME_TRACE──▶ ACTIVE (rehydrate, stay)
                         │
    ├──FINALIZE_TRACE──▶ FINALIZED ──archive──▶ ARCHIVED
                         │                        ──clear──▶ EMPTY
                         │
    ├──INVALIDATE──▶ INVALID ──recover──▶ EMPTY
                         │        (stale ledger quarantined)
                         │
    └──SESSION_TIMEOUT──▶ INVALID
              (detected on next START_TRACE or RESUME)
```

### Normal Cleanup: What Happens at FINALIZE_TRACE

After the trace is exported to LangSmith (or export is skipped due to missing API key):

1. Copy `agents/<agent_id>/current_trace.jsonl` to `archive/<agent_id>/<trace_id>/trace.jsonl`
2. Delete `agents/<agent_id>/current_trace.jsonl`
3. State returns to EMPTY

Note: the orchestrator inbox (`orchestrator_inbox.jsonl`) is **not** archived per-agent. It is a shared, session-level file. It is archived or cleared by the orchestrator at the end of the full pipeline session, after all team members have finalized.

This is the only clean path from ACTIVE to EMPTY. The ledger is never silently wiped — it's always archived first.

### Invalidation Conditions

The ledger enters INVALID state when any of these conditions are detected. All invalidation is a **hard stop** — no best-effort logging, no warning-and-continue. The team member must correct the issue.

**1. Orphaned spans (start logged, no matching end)**

Detected by: `FINALIZE_TRACE` reads the ledger and finds `span_start` events with no corresponding `span_end`.

Cause: The caller forgot the end hook, the skill errored midway without the caller catching it, or a turn boundary interrupted execution.

Recovery: `FINALIZE_TRACE` automatically closes all orphaned spans with `status: "orphaned"` and `end_time` set to the finalize timestamp. The `validation_summary` flags each orphaned span explicitly: `"orphaned_spans": ["span-03", "span-07"]`. The trace is still exported — orphaned spans are a data quality issue, not a fatal error. You want to see them in LangSmith so you can debug why the hook was dropped.

**2. Duplicate span IDs**

Detected by: `LOG_SPAN` attempts to write a `span_id` that already exists in the ledger.

Cause: The caller hallucinated a `span_id` or reused one from a previous context window.

Recovery: `LOG_SPAN` rejects the write entirely (neither ledger nor inbox are written). Returns an error to the calling skill: "Duplicate span_id [span-03] already exists in the ledger. Generate a new unique span_id and retry."

**3. Broken parent chain (parent_span_id references a span that doesn't exist)**

Detected by: `LOG_SPAN` checks the ledger for the claimed parent before logging.

Cause: The model carried a stale or hallucinated `parent_span_id` across a context boundary.

Recovery: `LOG_SPAN` rejects the write. Returns an error: "parent_span_id [span-99] does not exist in the ledger. Call `RESUME_TRACE` to rehydrate your trace context from the ledger file, then retry with the correct parent."

**4. Stale ledger from a crashed/abandoned session**

Detected by: `START_TRACE` or `RESUME_TRACE` finds an existing `agents/<agent_id>/current_trace.jsonl` that has no FINALIZE event, and the last event's timestamp is older than a configurable staleness threshold (default: 4 hours).

Cause: A previous session crashed, the user closed the tab, or the conversation was abandoned.

Recovery: The stale ledger is moved to `trace/quarantine/<trace_id>_stale.jsonl` (not archive — it's incomplete). A warning is logged to the console. State returns to EMPTY, and `START_TRACE` proceeds normally. You can review quarantined traces later to understand what happened.

**5. TRACE_ID mismatch**

Detected by: `LOG_SPAN` reads the ledger header and the provided `trace_id` doesn't match.

Cause: The model drifted and is carrying a trace context block from a different session.

Recovery: `LOG_SPAN` refuses to write. Returns an error to the calling skill: "Trace ID mismatch: expected [ledger_trace_id], got [provided_trace_id]. Call `RESUME_TRACE` to rehydrate from the ledger." This forces the model back through the `RESUME_TRACE` path, which rebuilds the trace context block from the file.

**6. Corrupted ledger (malformed JSON lines, truncated file)**

Detected by: Any action that reads the ledger fails to parse one or more lines.

Cause: Interrupted file write, filesystem error, or the model wrote non-JSON content.

Recovery: Move the corrupted ledger to `trace/quarantine/<trace_id>_corrupt.jsonl`. Start fresh with a new trace. The quarantined file can be manually inspected and partially recovered (valid JSONL lines up to the corruption point can be extracted).

### Orchestrator-Driven Recovery

When the orchestrator detects an invalid ledger state for a team member (via the inbox going silent with no heartbeats, an error event in the inbox, a Monitor Agent report, or by directly reading the team member's ledger at a checkpoint), it intervenes:

1. **Tells the team member what's wrong:** "Your ledger is in INVALID state because [specific reason — e.g., TRACE_ID mismatch, broken parent chain, corruption detected]."
2. **Tells the team member how to fix it:** "Call `RESUME_TRACE` to rehydrate your trace context from the ledger" or "Your ledger is corrupted. Call `START_TRACE` to begin a fresh trace, then re-run [skill_name] from the beginning."
3. **Specifies the correct manifest pattern:** "Per the skill manifest, [skill_name] should use `view` (always), then `create_file` (conditional on `prd_has_missing_sections`). Follow this pattern on retry."

The team member is responsible for executing the recovery. The orchestrator never modifies the team member's ledger directly.

### Quarantine Directory

```
/mnt/user-data/outputs/trace/
├── quarantine/
│   ├── trace-abc-123_stale.jsonl
│   ├── trace-def-456_corrupt.jsonl
│   └── ...
```

Quarantined files are never automatically deleted. They're your forensic evidence for debugging systemic issues (e.g., "why do 30% of Agent B's traces end up stale?").

### Timeout Configuration

The staleness threshold and other recovery parameters live in `secrets.env`:

```
LANGSMITH_API_KEY=lsv2_pt_xxxxxxxxxxxxxxxxxxxx
LANGSMITH_PROJECT=prd-pipeline-evals
LANGSMITH_ENDPOINT=https://api.smith.langchain.com
AGENT_ID=jane-product
TRACE_STALE_THRESHOLD_HOURS=4
ORCHESTRATOR_EVENT_TIMEOUT_SECONDS=90
ORCHESTRATOR_TIMEOUT_ESCALATION_COUNT=2
```

---

## Step 13: Use the Ledger as Your Debugging + Eval Substrate

With all of the above in place, you can now:

- **Compare expected vs actual tool usage** — the manifest says what should happen, each team member's ledger says what did happen, the tool attestation disambiguates logging drops from real omissions, and the validation summary highlights the diff.
- **Measure error rates and timing** — aggregate across archived traces to see which skills fail most often, which are slowest, broken down by team member.
- **Detect unauthorized behavior** — the orchestrator's inbox cross-referencing catches team members running skills or tools outside their manifest.
- **Detect missing steps** — a span that should have been logged but wasn't (protocol violation by the model).
- **Track skip patterns** — across many traces, see which skills are most frequently skipped and why. If a skill is marked `always` but gets skipped 80% of the time, either the skill's precondition logic is wrong or it should be reclassified as `conditional`.
- **Measure hook reliability** — compare tool attestation data against tool span data to quantify how often batch logging hooks are dropped, per skill. Target the worst offenders for `SKILL.md` prompt improvements.
- **Run automated grading on outputs** — format adherence, completeness, constraint satisfaction, using the output summaries and hashes in each span.
- **Regression testing** — run the same draft PRD through the pipeline twice, compare the archived traces across team members. Same inputs should produce same output hashes.
- **Iterate on skill prompts with real evidence** — when a skill produces bad output, you have the exact inputs, the exact tool calls, and the exact outputs to diagnose why.
- **Monitor orchestrator effectiveness** — review inbox archives to see how the orchestrator's verification, heartbeat monitoring, and timeout interventions played out. Did it catch violations early? Did its retry instructions lead to successful re-execution?
- **Per-agent diagnostics** — since each team member has their own ledger archive, you can identify which agents have the highest hook-drop rates, the most timeouts, or the most manifest violations, and target improvements. Attestation data makes these diagnostics precise.

---

# Session Lifecycle: End-to-End Flow

## Turn 1 — Session Initialization

```
├─ 1. Skill Manifest Command runs (BOOTSTRAP — UNTRACED)
│    → Reads all SKILL.md files
│    → Generates skill_manifest.json
│    → Generates skill_manifest_report.json (checksum,
│      ambiguities, stats)
│    → No tracing infrastructure involved
│
├─ 2. Orchestrator delegates tasks to team member agents
│    → Each agent receives: task description +
│      assigned skill list
│    → If 3+ concurrent agents: orchestrator also
│      delegates inbox monitoring to a Monitor Agent
│      with the skill manifest + assignment list
│
├─ 3. Each team member: START_TRACE (owns their own lifecycle)
│    → Reads secrets.env, validates LangSmith API key
│    → Resolves their own AGENT_ID
│    → Generates their own TRACE_ID + root span_id
│    → Creates agents/<agent_id>/current_trace.jsonl
│    → Writes header line
│    → Pushes START event to orchestrator_inbox.jsonl
│    → Creates their own trace context block
│
├─ 4. Each team member executes assigned skills
│    → Caller generates child span_id before invocation
│    → Each skill: preamble (uses caller-provided span_id)
│      → span_start → do work (or skip)
│      → write tool_attestation → return to caller
│    → Caller: logs span_end using same span_id
│    → Tool calls logged at batch checkpoints
│    → All writes: atomic dual-write to ledger + inbox
│    → Heartbeats emitted ~every 60s to inbox only
│
├─ 5. Orchestrator: Verify via shared inbox
│    → Reads orchestrator_inbox.jsonl directly (≤2 agents)
│      OR receives reports from Monitor Agent (3+ agents)
│    → Filters events by agent_id
│    → Cross-references events + attestations against
│      skill manifest
│    → Detects violations → tells member to retry + why
│    → Detects timeouts (no events AND no heartbeats
│      for 90s) → asks member to summarize + guides
```

## Turn 2+ — Continuation (if needed)

```
├─ 6. Each team member: RESUME_TRACE (if needed)
│    → Reads their own current_trace.jsonl
│    → Walks ledger for last OPEN span (span_start
│      with no matching span_end)
│    → Reconstructs trace context block from file
│    → Continues logging
│
├─ 7. More skills execute
│    → Same hook + attestation + heartbeat pattern
│      as Turn 1
│
├─ 8. Orchestrator: Continue verification
│    → Same inbox + timeout pattern as Turn 1
```

## Final Turn — Wrap-Up

```
├─ 9. Each team member: Close root span + FINALIZE_TRACE
│    → Logs span_end for root span (explicit step)
│    → Calls FINALIZE_TRACE
│    → Reads their full ledger + manifest
│    → Runs validation (with attestation cross-reference)
│    → Builds validation_summary (including hook_drop_count)
│    → Reads secrets.env (API key + agent_id)
│    → Converts ledger to LangSmith RunCreate objects
│    → Sets top-level Run metadata
│    → Attaches trace_ledger.jsonl
│    → Posts trace + attachments to LangSmith
│    → Archives ledger to trace/archive/
│    → Clears active directory
│
├─ 10. Orchestrator: Final verification
│    → Confirms all team members have finalized
│      (via FINALIZE events in inbox)
│    → If Monitor Agent was used: Monitor Agent finalizes
│      its own trace (capturing its verification work)
│    → Reviews validation_summaries across all members
│    → Reports overall pipeline status
│    → Archives or clears orchestrator_inbox.jsonl
│    → Clears orchestrator_cursor.json
```

---

# File System Layout

```
/mnt/user-data/outputs/trace/
├── config/
│   └── secrets.env               # LANGSMITH_API_KEY, PROJECT,
│                                  # ENDPOINT, AGENT_ID,
│                                  # TRACE_STALE_THRESHOLD_HOURS,
│                                  # ORCHESTRATOR_EVENT_TIMEOUT_SECONDS (90),
│                                  # ORCHESTRATOR_TIMEOUT_ESCALATION_COUNT
├── orchestrator_inbox.jsonl       # Shared inbox — all agent events
│                                  # + heartbeats pushed here
├── orchestrator_cursor.json       # Cursor for inbox reading
│                                  # (owned by orchestrator or Monitor Agent)
├── agents/
│   ├── agent-a/
│   │   └── current_trace.jsonl   # Agent A's live ledger
│   ├── agent-b/
│   │   └── current_trace.jsonl   # Agent B's live ledger
│   └── agent-c/
│       └── current_trace.jsonl   # Agent C's live ledger
├── monitor-agent/
│   └── current_trace.jsonl       # Monitor Agent's live ledger
│                                  # (traces its own verification work)
├── archive/
│   ├── agent-a/
│   │   ├── trace-abc-123/
│   │   │   └── trace.jsonl       # Completed trace
│   │   └── trace-abc-456/
│   │       └── trace.jsonl
│   ├── agent-b/
│   │   └── trace-def-789/
│   │       └── trace.jsonl
│   └── ...
├── quarantine/
│   ├── trace-ghi-789_stale.jsonl
│   ├── trace-jkl-012_corrupt.jsonl
│   └── ...
└── skill_manifest.json           # Generated at session start
                                  # (by bootstrap skill, untraced)
└── skill_manifest_report.json    # Checksum, ambiguities, stats
                                  # (by bootstrap skill, untraced)
```

---

# Known Risks and Mitigations

| Risk | Impact | Mitigation |
|---|---|---|
| Skill start hook skipped (~5-10% in complex chains) | Missing `span_start` in trace | Preamble-as-first-instruction pattern. FINALIZE detects skill output without matching `span_start`. |
| Skill end hook missed by caller (~2-5%) | Orphaned span (start with no end) | Caller-owned end hooks with caller-generated `span_id`. FINALIZE auto-closes orphaned spans with `status: "orphaned"`. |
| Tool call batch logging forgotten (~10-15%) | Missing tool spans in trace | Post-hoc checkpoint pattern reduces frequency. **Tool attestation** provides secondary signal — FINALIZE cross-references attestation against manifest to disambiguate "hook dropped" vs "tool never called." |
| Model passes wrong `parent_span_id` | Incorrect nesting in LangSmith | Ledger invariant check rejects the write. Hard stop forces team member to rehydrate via `RESUME_TRACE` (which walks for open spans). |
| Duplicate span IDs from hallucination | Ambiguous trace data | `LOG_SPAN` rejects the write entirely (neither ledger nor inbox). Team member must generate a new unique span_id. |
| Span_id mismatch between child and caller | Orphaned start, mismatched end | **Caller generates span_id and passes it to child.** Both parties use the same ID. No communication gap. |
| `TRACE_ID` mismatch (context window drift) | Logging to wrong trace | `LOG_SPAN` refuses write, forces `RESUME_TRACE` rehydration from ledger file. |
| `RESUME_TRACE` picks wrong parent span | Incorrect nesting after turn boundary | **Walks ledger for last open span** (unmatched `span_start`) instead of naively using last line's `span_id`. |
| Stale ledger from crashed/abandoned session | Blocks next `START_TRACE` | Staleness threshold detection. Stale ledger quarantined, fresh trace started. |
| Corrupted ledger (truncated write, bad JSON) | Unparseable trace data | Corruption detected on read. Ledger quarantined. Valid lines recoverable manually. |
| Ledger and inbox desync | Orchestrator sees different picture than ledger | **Atomic dual-write** via single bash operation. Both writes succeed or both fail. |
| LangSmith API key missing or invalid | Export fails | Traces still archive locally. Warning at `START_TRACE`. Re-export from archive anytime. |
| Schema version mismatch after format iteration | Corrupt or unparseable traces | Schema version in header. Instrumentation skill halts on unrecognized version. Export logic handles multiple versions. |
| Manifest command misclassifies tool necessity | False positive/negative validation alerts | Ambiguity report flags uncertain classifications for human review. |
| Manifest command tracing circular dependency | Can't trace the thing that generates the manifest | **Bootstrap exemption.** Manifest command runs untraced. Its output (the manifest file) is its own observable artifact. |
| Ledger file grows very large on complex runs | Slow reads, large archive files | Input/output logging rules cap what gets stored: summaries + hashes, never full tool outputs. |
| Tool call timestamps are approximate (post-hoc) | `duration_ms` values are estimates | Acceptable tradeoff — eval cares about which tools ran with what I/O, not sub-second timing. |
| Skill exits early with no work to do | Ambiguous trace — looks like success or absence | `skipped` status with `skip_reason`. Manifest validation checks condition evals justify the skip. |
| Top-level span always orphaned | Root span never properly closed | **Team member explicitly logs root `span_end` before calling `FINALIZE_TRACE`.** Explicit lifecycle step. |
| Team member runs unauthorized skill | Work outside the assigned manifest | Orchestrator cross-references inbox events against manifest. Tells member to stop and retry with assigned skills only. |
| Team member runs unauthorized tool | Tool usage outside the manifest for active skill | Orchestrator detects via inbox events + tool attestation. Tells member to retry without the unauthorized tool. |
| Team member goes silent (no ledger updates) | Stalled work, no visibility | **Heartbeat events** (~60s interval) distinguish active-but-quiet from stalled. Timeout triggers only when both events and heartbeats are absent for 90s. |
| Orchestrator loses track of team member progress | Verification decisions based on stale state | **Shared inbox** provides single-file, chronological feed of all agent activity. Heartbeats fill gaps between span events. |
| Orchestrator stuck in intervention, can't monitor others | Supervision gap during timeout conversations with one agent | **Monitor Agent** handles continuous inbox monitoring for 3+ agent pipelines. Orchestrator focuses on corrections. |
| Three-way conflict between manifest, spans, and attestation | No programmatic ground truth | Flagged as `three_way_conflict` in validation_summary. Explicit escalation to human review — system does not guess. |
| Manifest generated with incorrect classifications | All downstream validation produces false flags | **Manifest validation report** with checksum, ambiguity list, and defaults. Orchestrator reviews before delegating. |
| Tool attestation missing for a skill | Can't disambiguate hook-drop vs real omission | FINALIZE flags missing attestation. Skill's `SKILL.md` can be updated to reinforce attestation compliance. |
| Inbox write contention from multiple agents | Interleaved or truncated lines | JSONL format (one line per event) + `echo '...' >>` append is atomic for single lines under the OS buffer size. |
| Inbox grows unbounded during session | Slow reads on large file | **Cursor-based reading** — reader tracks `last_line_read`, uses `tail -n +N` to read only new events. Read cost scales with new events, not file size. |
| Cursor file stale or from wrong reader | Reader re-processes old events or misses new ones | `reader` field in cursor identifies owner. Stale cursor from a different reader is detected and reset to line 1. Re-processing is idempotent (verification logic is stateless per-event). |
