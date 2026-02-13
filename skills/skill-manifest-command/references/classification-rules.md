> Detailed reference for skill-manifest-command. See [SKILL.md](../SKILL.md) for overview.

# Steps 2-4: Parsing, Classification, and Expected Counts

## Step 2: Read and Parse Each SKILL.md

For each skill in the discovery list, read the full contents of its `SKILL.md` and extract the following fields.

### 2a. Description / Purpose

Look for the skill's stated purpose. Check these locations in order:
1. A top-level markdown heading followed by a "Purpose" or "Description" section.
2. The first paragraph after the top-level heading, if no explicit section exists.
3. Any line beginning with "This skill..." or "Purpose:" or "Description:".

Extract a **one-line summary** (max ~120 characters). If the purpose spans multiple sentences, take the first sentence.

### 2b. Tool References

Identify all tool names referenced in the SKILL.md instructions. Common tool names include: `view`, `bash_tool`, `create_file`, `edit_file`, `Read`, `Write`, `Edit`, `Bash`, `Glob`, `Grep`, `WebFetch`, `WebSearch`.

**How to identify tool references:**
- Look for tool names appearing in code blocks, backtick-quoted text, or instructional sentences (e.g., "Use `view` to read the file", "Call bash_tool to execute...").
- Match against known Claude tool names: `view`, `bash_tool`, `create_file`, `edit_file`, `Read`, `Write`, `Edit`, `Bash`, `Glob`, `Grep`, `WebFetch`, `WebSearch`, `NotebookEdit`.
- Also capture any tool name that appears in a pattern like "use [tool_name]", "call [tool_name]", "invoke [tool_name]", "via [tool_name]", or "[tool_name] tool".
- Record the **surrounding sentence or clause** for each reference -- this context is needed for necessity classification in Step 3.

### 2c. Skill Invocation References

Identify references to other skills within the SKILL.md. A skill reference is:
- A name matching another skill in the discovery list (from Step 1).
- A path reference to another `SKILL.md`.
- Phrasing like "invoke [skill_name]", "call [skill_name] skill", "run the [skill_name]", "delegate to [skill_name]".

For each skill reference, record:
- The referenced skill name.
- The surrounding sentence or clause (for necessity classification).
- The purpose of the invocation (what the parent skill expects from the child).

### 2d. Context File References

Identify references to `.md` files, `.json` files, or other data files that the skill reads as context. Look for:
- File paths in backtick-quoted text or code blocks.
- Phrasing like "read [filename]", "refer to [filename]", "consult [filename]".
- References to architecture docs, schemas, templates, or config files.

For each context file, record:
- `path`: the file path as referenced.
- `purpose`: what information the file provides to the skill.

### 2e. Input/Output Expectations

Identify the skill's expected inputs and outputs.

**Inputs -- look for:**
- Sections titled "Inputs", "Parameters", "Required Input", or similar.
- Tables or lists defining input fields.
- Phrasing like "receives [X] as input", "takes [X]", "expects [X]".
- The trace context block fields (trace_id, agent_id, etc.) should be noted if the skill uses the standard preamble, but these are standard infrastructure inputs, not skill-specific inputs.

**Outputs -- look for:**
- Sections titled "Outputs", "Returns", "Produces", or similar.
- Tables or lists defining output fields.
- Phrasing like "produces [X]", "writes [X]", "returns [X]", "outputs [X]".
- File outputs (paths the skill writes to).

For each input/output field, record:
- `name`: the field name.
- `type`: the data type (string, object, array, etc.), if stated or inferable.
- `description`: what the field represents.
- `necessity`: `"required"` or `"conditional"`.
- `condition`: if conditional, when the field is present.

---

## Step 3: Classify Necessity

For every tool reference and skill invocation reference extracted in Step 2, classify its **necessity** as `always`, `conditional`, or `fallback` by analyzing the surrounding natural language context.

### `always` -- Unconditional Usage

The tool or skill is used on every execution of the parent skill. Assign `always` when the surrounding context contains:

- **Imperative unconditional language:** "always", "must", "shall", "will always", "every time"
- **Sequential unconditional language:** "first", "begin by", "start by", "then" (when part of a fixed sequence with no branching)
- **Structural dependency language:** "read the file" (no condition), "write the output" (no condition), "log the span" (no condition)
- **Absence of any conditional qualifier:** If the instruction says "Use `view` to read the draft PRD" with no "if" or "when" qualifier, classify as `always`.

**Examples of `always` language:**
- "First, use `view` to read the uploaded PRD draft." --> `always`
- "You must always log a span_start before beginning work." --> `always`
- "Write the assessment to the output file using `create_file`." --> `always`
- "Read the trace ledger file at ledger_path." --> `always`

### `conditional` -- Used When a Condition Is Met

The tool or skill is used only when a specific runtime condition is true. Assign `conditional` when the surrounding context contains:

- **Explicit conditional language:** "if", "when", "only when", "only if", "in case", "provided that", "assuming"
- **Conditional branching:** "if [condition], then use [tool]", "when [condition] is true, invoke [skill]"
- **Quantified conditions:** "if more than N", "when the count exceeds", "if any [items] are missing"

When classifying as `conditional`:
1. Extract the **condition** as a human-readable string (e.g., "Draft PRD is missing required sections").
2. Generate a **condition_key** as a snake_case machine-readable boolean key (e.g., `prd_has_missing_sections`). The key should be:
   - Descriptive of the condition being evaluated.
   - Unique within the skill.
   - Prefixed with the relevant domain noun when possible.

**Examples of `conditional` language:**
- "If the PRD is missing 2+ required sections, invoke `prd_section_generator`." --> `conditional`, condition: "PRD is missing 2+ required sections", condition_key: `prd_needs_section_generation`
- "When gaps are detected, use `create_file` to generate placeholder sections." --> `conditional`, condition: "Gaps are detected in the PRD", condition_key: `prd_has_gaps`
- "Only if validation fails, re-read the ledger using `view`." --> `conditional`, condition: "Validation fails", condition_key: `validation_failed`

### `fallback` -- Used When the Primary Path Fails

The tool or skill is a backup mechanism, used only when another approach has already failed. Assign `fallback` when the surrounding context contains:

- **Failure-triggered language:** "if [X] fails", "on failure", "as a fallback", "as a backup", "otherwise"
- **Recovery language:** "if the above doesn't work", "in case of error", "if [tool] is unavailable"
- **Alternative path language:** "alternatively, if [primary] fails, use [fallback]"

When classifying as `fallback`:
1. Extract the **condition** describing what failure triggers the fallback (e.g., "view tool fails to read the file").
2. Generate a **condition_key** (e.g., `view_tool_failed`).

**Examples of `fallback` language:**
- "If the `view` tool fails to read the file, use `bash_tool` with `cat` as a fallback." --> `fallback`, condition: "view tool fails to read the file", condition_key: `view_tool_failed`
- "As a backup, if `create_file` errors, use `bash_tool` with echo redirection." --> `fallback`, condition: "create_file tool errors", condition_key: `create_file_failed`

### Handling Ambiguity

When the natural language does not clearly fit any single category, follow these rules:

1. **"may use" / "can use" / "might use"**: Default to `conditional`. Record an ambiguity entry.
   - Reason: "may/can/might" implies optionality but does not specify a clear condition.
2. **"use [tool] to [action]" with no qualifier**: Default to `always`. No ambiguity (absence of condition implies unconditional).
3. **"use [tool] for [specific scenario]"**: Default to `conditional`. Record an ambiguity entry if the scenario is vague.
4. **Mixed signals** (e.g., "always use X, but only when Y"): Default to `conditional` (the condition restricts the "always"). Record an ambiguity entry.
5. **Unclear whether conditional or fallback**: If the trigger involves a *failure* of another tool or process, classify as `fallback`. Otherwise, classify as `conditional`. Record an ambiguity if genuinely unclear.

**For every ambiguous classification**, add an entry to the ambiguities array:
```json
{
  "skill": "<skill_name>",
  "tool": "<tool_or_skill_name>",
  "reason": "<why classification was ambiguous>",
  "defaulted_to": "<always|conditional|fallback>"
}
```

---

## Step 4: Determine Expected Counts

For each tool usage entry, estimate the `expected_count` (min and max invocations per skill run):

- If the SKILL.md says "read the file" (singular), estimate `{"min": 1, "max": 1}`.
- If the SKILL.md says "read each section" or implies iteration, estimate `{"min": 1, "max": null}` (null means unbounded).
- If the tool is conditional or fallback, `min` is typically `0` for the conditional path (but set `min` to the expected count *when the condition is met* -- the necessity field already captures whether the tool runs at all).
  - For `conditional` tools: set min/max for when the condition IS true.
  - For `fallback` tools: set min/max for when the fallback IS triggered.
- If no count can be inferred, omit `expected_count` from the entry.
