# Orchestrator Guide

> **The orchestrator is a verifier and supervisor. It never runs skills itself.
> It delegates work, reads the shared inbox, detects violations, and issues
> corrections.**

---

## Role: Verifier, Not Executor

The orchestrator (top-level pipeline coordinator) is responsible for:

- **Delegating tasks** to team member agents.
- **Verifying team member behavior** by reading the shared orchestrator inbox
  and cross-referencing events against the skill manifest.
- **Detecting violations** -- a team member ran a skill or tool not in their
  manifest, a ledger is in an invalid state, a team member has not emitted a
  heartbeat or event within the timeout window.
- **Issuing corrections** -- when a violation is detected, the orchestrator
  tells the team member what went wrong and how to retry in the correct
  skill manifest pattern.
- **Monitoring progress** -- using inbox events to track which team members
  have started, are in progress, have completed, or have errored/skipped.

The orchestrator **does NOT**:

- Run skills or call tools (`view`, `bash_tool`, `create_file`, etc.) for
  pipeline work.
- Own any team member's `START_TRACE` or `FINALIZE_TRACE`.
- Directly modify any team member's ledger.

The orchestrator **does** use read tools (e.g., `view`) for its supervisory role
-- specifically, reading the shared orchestrator inbox file. This is explicitly
permitted: the restriction applies to pipeline work products, not verification.

---

## Inbox Verification Logic

The orchestrator reads the shared inbox at natural checkpoints and cross-references
events against the skill manifest.

### Cursor-Based Reading

The inbox is append-only and grows throughout the session. To avoid re-reading the
entire file, the reader maintains a cursor:

**Cursor file:** `/mnt/user-data/outputs/trace/orchestrator_cursor.json`

```json
{
  "last_line_read": 247,
  "last_timestamp": "2025-02-12T10:03:15Z",
  "reader": "orchestrator"
}
```

**Reading protocol:**

1. Read `orchestrator_cursor.json` to get `last_line_read`.
2. Read new events: `tail -n +<last_line_read + 1> orchestrator_inbox.jsonl`
3. Process new lines -- filter by `agent_id`, cross-reference against manifest.
4. Update `orchestrator_cursor.json` with new line count and timestamp.
5. If the cursor file does not exist (first read), start from line 1.

**Cursor ownership:** Exactly one entity reads the inbox at any time. For
pipelines with 2 or fewer concurrent agents, the orchestrator reads directly.
For 3+ agents, the Monitor Agent reads and the orchestrator receives reports.
The `reader` field identifies the owner; a stale cursor from a different reader
is detected and reset.

### Event Filtering by agent_id

Events in the inbox are tagged with `agent_id`. For each verification checkpoint,
filter events by agent to assess each team member independently:

```
For each agent_id in assigned team:
  Filter new events by agent_id.
  Apply verification checks (see below).
```

---

## Manifest-Based Verification Patterns

### 1. Unauthorized Skill Invocation

The orchestrator assigned Agent A to run `prd_structure_analyzer`. The inbox shows
a `span_start` from Agent A for `prd_formatting_fixer` -- a skill not in Agent A's
assignment.

**Action:** Flag and tell Agent A: "You ran `prd_formatting_fixer` which was not
assigned. Stop and retry with only your assigned skills: `[assigned skills list]`."

### 2. Unauthorized Tool Usage

The manifest says `prd_structure_analyzer` uses `view` (always) and `create_file`
(conditional). The inbox shows a `tool_call` from Agent A for `bash_tool`.

**Action:** Detect the tool is not in the manifest for that skill. Cross-reference
the `tool_attestation` for confirmation. Tell Agent A: "`bash_tool` is not in the
manifest for `prd_structure_analyzer`. Retry without this tool."

### 3. Missing Required Skill

The orchestrator assigned Agent A to run both `prd_structure_analyzer` and
`prd_section_generator` (conditional). The inbox shows a `FINALIZE_TRACE` event
from Agent A but no `span_start` for `prd_section_generator`, and the condition
`prd_needs_section_generation` was logged as `true`.

**Action:** Tell Agent A: "The conditional skill `prd_section_generator` should
have run because `prd_needs_section_generation` was true. Retry."

### 4. Invalid Status Patterns

The inbox shows a `span_end` from Agent A with `status: "skipped"` for an `always`
skill in the manifest.

**Action:** Flag for review. Tell Agent A: "`[skill_name]` is marked `always` in
the manifest but you skipped it. Verify your precondition logic and retry if
needed."

### Verification Pseudocode

```
Read orchestrator_cursor.json to get last_line_read.
Read new events: tail -n +<last_line_read + 1>
  orchestrator_inbox.jsonl

For each agent_id in assigned team:
  Filter new events by agent_id.

  For each span_start event:
     - Is this skill_name in the assigned task list? If NO -->
       tell member: "You ran [skill_name] which was not
       assigned. Stop and retry with only: [assigned skills]."

  For each tool_call event:
     - Is this tool_name in the manifest for the active skill?
       If NO --> tell member: "[tool_name] is not in the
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

---

## Timeout Mechanism (Heartbeat-Aware)

The orchestrator detects stalled team members using a two-signal approach:

### Signal Assessment

| Events flowing | Heartbeats present | Interpretation | Action |
|---|---|---|---|
| Yes | Yes or No | Normal operation | None |
| No | Yes | Active batch phase | None -- heartbeat `activity` shows status |
| No | No (for 90s) | Genuine stall | Trigger intervention |

### Intervention Protocol

When a genuine stall is detected (no events AND no heartbeats for 90 seconds):

1. **Tell the team member:** "I have not seen any activity from you in 90 seconds.
   Summarize what you are currently doing and return your status to me."

2. **Evaluate the response** against the skill manifest:
   - On track (doing expected work that is taking time): reset timeout, let
     member continue.
   - Off track (work outside manifest, stuck in loop, wrong input): tell member
     what went wrong and how to retry in the correct pattern.

3. **Timeout escalation:** If the team member does not respond within another
   90 seconds, or if two consecutive timeout interventions occur for the same
   skill, mark the task as `stalled`. The orchestrator can reassign to another
   agent.

### Configuration

Timeout parameters live in `secrets.env`:

```
ORCHESTRATOR_EVENT_TIMEOUT_SECONDS=90
ORCHESTRATOR_TIMEOUT_ESCALATION_COUNT=2
```

---

## Monitor Agent Delegation

### When to Use

| Concurrent team members | Inbox monitoring |
|---|---|
| 2 or fewer | Orchestrator reads inbox directly |
| 3 or more | Delegate to a Monitor Agent |

### What the Monitor Agent Does

The Monitor Agent is a team member agent whose sole task is reading the
orchestrator inbox and reporting verification results:

- Receives the skill manifest and assignment list as task context.
- Continuously reads `orchestrator_inbox.jsonl` using the cursor.
- Applies the same verification logic the orchestrator would (unauthorized
  skills, unauthorized tools, attestation mismatches, timeout detection).
- Reports findings to the orchestrator as structured summaries.

### What the Monitor Agent Does NOT Do

- Issue corrections or retry instructions to team members (orchestrator only).
- Modify any ledger or the inbox.
- Make decisions about reassigning work (orchestrator only).
- Intervene with team members directly.

The Monitor Agent is a **read-only verifier** that extends the orchestrator's
attention span across concurrent agents. Team members only receive instructions
from the orchestrator, preserving the single-authority model.

### The Monitor Agent is Traced

Unlike the Skill Manifest Command (bootstrap exemption), the Monitor Agent runs
a standard trace with `START_TRACE` / `FINALIZE_TRACE`. Its trace captures:
- What inbox events it read
- What verification checks it performed
- What findings it reported

This makes the verification process itself auditable.
