# Skill Preamble Template

> **Copy-paste this entire preamble block at the TOP of every SKILL.md file.**
> It must be the first set of instructions the model encounters.
> Do not paraphrase, abbreviate, or reorder. The binary branching logic
> and exact wording are load-bearing for hook reliability.

> **YAML Frontmatter Required:** Every SKILL.md must begin with YAML frontmatter
> before this preamble:
> ```yaml
> ---
> name: skill-name-with-hyphens
> description: Use when [specific triggering conditions]. Only letters, numbers,
>   hyphens in name. Description starts with "Use when..." and describes ONLY
>   when to invoke — NOT what the skill does.
> ---
> ```
> See the writing-skills specification for full frontmatter rules.

---

## REQUIRED PREAMBLE -- DO NOT SKIP

Before doing ANY work, you MUST:

1. Check if a trace context block was provided as input
   (trace_id, agent_id, parent_span_id, span_id,
   ledger_path, inbox_path).

   BRANCH A -- Trace context IS present AND parseable:
     a. Confirm ALL six fields are present and non-null.
        If any field is null or missing, treat as BRANCH B.
     b. Use the provided span_id. Do NOT generate your own.
     c. Read the trace ledger file at ledger_path to
        confirm the trace is ACTIVE and trace_id matches.
     d. Log span_start to the ledger using the PROVIDED
        span_id (via Eval Instrumentation LOG_SPAN).

   BRANCH B -- No trace context, OR trace context is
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

---

## TOOL CALL LOGGING

After completing a logical group of tool calls (e.g., after
reading all input files, after completing a set of edits,
after generating output), log them as a batch:

For each tool call you made since the last checkpoint:
- Log a span with type "tool_call"
- Set start_time and end_time based on when the call occurred
- Include the tool name, input params, and output summary
- Set parent_span_id to this skill's span_id

Do NOT attempt to log tool calls before they happen.
Do NOT wrap each individual tool call in a pre/post log.
Use the batch checkpoint pattern at natural breakpoints
in your work.

---

## HEARTBEAT

While doing active work, emit a heartbeat event to the
orchestrator inbox approximately every 60 seconds:
- Include your current activity as a brief description
- Include the span_id of the skill you're currently in
- Use the Eval Instrumentation LOG_SPAN action with
  event_type "heartbeat"

Heartbeats do NOT go to your ledger -- only to the
orchestrator inbox. They signal to the orchestrator that
you are actively working, even during long tool-call
phases where no span events are being written.

---

## TOOL ATTESTATION

As your FINAL act before returning to the caller, write a
tool_attestation event listing ALL tools you actually called
during this skill's execution:

```json
{
  "event": "tool_attestation",
  "span_id": "<this skill's span_id>",
  "trace_id": "<trace_id>",
  "agent_id": "<agent_id>",
  "skill_name": "<this skill's name>",
  "tools_called": ["<tool1>", "<tool2>", "..."],
  "tools_not_called": ["<tool3>"],
  "timestamp": "<current ISO timestamp>"
}
```

This is a single write at the natural transition point of
skill completion. You do NOT need to remember individual
tool calls in order -- just the set of tool names you used.
The attestation provides a high-reliability summary that
FINALIZE_TRACE uses to cross-reference against the manifest
and batch tool-call logs.

---

## EARLY EXIT / SKIP PROTOCOL

If, after evaluating your preconditions, you determine
that you have no work to do:

1. Log a condition_eval event for the relevant condition:
   ```json
   {
     "event": "condition_eval",
     "span_id": "<this skill's span_id>",
     "condition_key": "<the_condition>",
     "value": false,
     "reasoning": "<why no work is needed>"
   }
   ```

2. Set your output to include a skip_reason field
   explaining why.

3. Write your tool_attestation (even if no tools were
   called -- tools_called will be an empty list).

4. Return to the caller with a structured response:
   ```json
   {
     "action": "skipped",
     "skip_reason": "<human-readable explanation>"
   }
   ```

5. Do NOT log your own span_end -- the caller owns that
   (see Caller Invocation Pattern).

---

> **End of preamble.** Everything below this line is the skill's actual work.
