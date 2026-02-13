---
name: skill-manifest-command
description: Use when an agent team is started and the skill manifest needs to be generated before any traced skill can execute. Bootstrap skill that runs untraced at agent team initialization.
---

# Skill Manifest Command

## Overview

Generate a comprehensive skill manifest by discovering, parsing, and classifying all skills in the skill directory tree. This manifest is the authoritative reference used by the tracing system to validate skill execution, tool usage, and pipeline correctness.

**This is a BOOTSTRAP skill. It runs UNTRACED at session start. Do NOT include or execute the standard tracing preamble. There is no trace context, no ledger write, no span logging. The observable output is the manifest file itself.**

## When This Skill Runs

- Once, at the very start of each session, before any traced skill executes.
- Before the orchestrator delegates any tasks to team member agents.
- The manifest MUST exist before any `FINALIZE_TRACE` can run, because validation depends on it.

## Inputs

| Field | Type | Required | Description |
|---|---|---|---|
| `skill_root_dir` | string | Yes | Root directory containing skill subdirectories, each with a `SKILL.md`. Typically the `skills/` directory in the project. |
| `output_dir` | string | Yes | Directory where `skill_manifest.json` and `skill_manifest_report.json` will be written. Typically `trace/`. |
| `schema_dir` | string | No | Directory containing JSON schema files for validation. Defaults to this skill's `assets/` directory. |

## Outputs

| File | Path | Description |
|---|---|---|
| Skill Manifest | `{output_dir}/skill_manifest.json` | The generated manifest conforming to the `SkillManifest` schema. |
| Manifest Report | `{output_dir}/skill_manifest_report.json` | Validation report with checksum, stats, ambiguities, and warnings. |

---

## Execution Steps

Follow these steps in order. Do not skip any step.

### Step 1: Discover All Skills

Scan `skill_root_dir` recursively for all `SKILL.md` files. Derive skill name from parent directory name. Build discovery list with skill_name and skill_path. Include self (with bootstrap exemption note). Handle edge case: no skills found yields empty manifest with warning.

### Step 2: Read and Parse Each SKILL.md

For each skill, extract: description/purpose (one-line summary), tool references (against known tool names), skill invocation references, context file references, and input/output expectations.

**Full parsing rules:** [references/classification-rules.md](references/classification-rules.md) — *Team lead MUST read*

### Step 3: Classify Necessity

For every tool and skill reference, classify as `always`, `conditional`, or `fallback` based on surrounding natural language context. Record ambiguities.

**Full classification rules and examples:** [references/classification-rules.md](references/classification-rules.md) — *Team lead MUST read*

### Step 4: Determine Expected Counts

Estimate min/max invocations per skill run for each tool usage entry. Singular references = `{"min": 1, "max": 1}`. Iterative references = `{"min": 1, "max": null}`. Omit when no count can be inferred.

### Step 5: Assemble the Manifest

Build `skill_manifest.json` conforming to `assets/skill_manifest.schema.json`:

```json
{
  "manifest_version": "1.0",
  "generated_at": "<ISO 8601 timestamp>",
  "generator": "skills/skill-manifest-command/SKILL.md",
  "skills": {
    "<skill_name>": {
      "skill_path": "<path>",
      "description": "<one-line>",
      "context_files": [],
      "tool_usage": [{ "tool_name": "...", "necessity": "always|conditional|fallback", "purpose": "..." }],
      "skill_invocations": [{ "skill_name": "...", "necessity": "...", "purpose": "..." }],
      "inputs": [{ "name": "...", "type": "...", "description": "...", "necessity": "required|conditional" }],
      "outputs": [{ "name": "...", "type": "...", "description": "...", "necessity": "required|conditional" }]
    }
  }
}
```

Omit `condition`/`condition_key` when necessity is `always`. Omit `expected_count` when no count can be inferred. Include `context_files` even if empty.

### Step 6: Validate Against Schema

Read `{schema_dir}/skill_manifest.schema.json`. Validate the assembled manifest. Fix structural issues before writing.

### Step 7: Write the Manifest

Write to `{output_dir}/skill_manifest.json` (pretty-printed, 2-space indent).

### Step 8: Generate the Report

Compute SHA-256 checksum of manifest. Assemble report per `assets/manifest_report.schema.json`:

```json
{
  "generated_at": "<ISO 8601>",
  "manifest_checksum": "sha256:<hex>",
  "skill_count": <N>,
  "skills_discovered": ["..."],
  "tool_mappings_summary": { "always": <N>, "conditional": <N>, "fallback": <N> },
  "ambiguities": [],
  "warnings": [],
  "status": "clean|generated_with_ambiguities"
}
```

### Step 9: Validate Report Against Schema

Read `{schema_dir}/manifest_report.schema.json`. Validate and fix before writing.

### Step 10: Write the Report

Write to `{output_dir}/skill_manifest_report.json` (pretty-printed, 2-space indent).

---

## Edge Cases

Key edge cases to handle. **Full details:** [references/edge-cases.md](references/edge-cases.md) — *Team lead MUST read*

- **Self-reference:** This skill appears in its own manifest output (bootstrap exemption)
- **Preamble skills:** Infrastructure tool/skill references from tracing preamble are included but noted as infrastructure
- **Nested directories:** Skill name = immediate parent directory. Qualify with path if collisions occur
- **Unknown skill references:** Include with warning
- **Malformed SKILL.md:** Include with empty fields + warning

---

## Complete Example

**Full worked example with two skills:** [references/complete-example.md](references/complete-example.md) — *Team lead MUST read*

See also: [references/sample-manifest.json](references/sample-manifest.json) and [references/sample-manifest-report.json](references/sample-manifest-report.json) — *Team lead MUST read*

---

## Summary Checklist

Before finishing, verify:

- [ ] All SKILL.md files in the skill tree have been discovered.
- [ ] Each skill has a SkillEntry in the manifest with all required fields.
- [ ] Every tool and skill reference has been classified as always/conditional/fallback.
- [ ] Ambiguous classifications are recorded in the report's ambiguities array.
- [ ] The manifest validates against `assets/skill_manifest.schema.json`.
- [ ] The report validates against `assets/manifest_report.schema.json`.
- [ ] The manifest checksum in the report matches the actual SHA-256 of the manifest file.
- [ ] The report status is `"clean"` or `"generated_with_ambiguities"` as appropriate.
- [ ] Both files are written as pretty-printed, valid JSON.
