> Detailed reference for skill-manifest-command. See [SKILL.md](../SKILL.md) for overview.

# Edge Cases and Special Handling

## The Skill Manifest Command Itself

This skill (skill-manifest-command) should appear in its own manifest output. When parsing itself:
- Description: "Generate a comprehensive skill manifest by discovering, parsing, and classifying all skills in the skill directory tree."
- Tool usage: Include tools this skill uses (file listing/glob, file reading, file writing, hash computation via bash).
- Note the bootstrap exemption in the description or as a context detail.
- It does NOT have the standard tracing preamble and should not be expected to log spans.

## Skills with the Standard Tracing Preamble

Most skills will contain the "REQUIRED PREAMBLE" block. The preamble references the Eval Instrumentation skill (for LOG_SPAN, START_TRACE, etc.) and uses tools like `view` (to read the ledger). When parsing:
- The preamble's tool and skill references are **infrastructure** -- they support tracing, not the skill's primary work.
- Still include them in `tool_usage` and `skill_invocations` but note their purpose relates to tracing infrastructure.
- The Eval Instrumentation skill invocation from the preamble should have `necessity: "always"` (it runs every time as part of the preamble).

## Deeply Nested Skill Directories

If skills are organized in subdirectories (e.g., `skills/prd_pipeline/analysis/structure_analyzer/SKILL.md`), the skill name is the immediate parent directory (`structure_analyzer`). If this causes name collisions, qualify with the path as noted in Step 5.

## Skills Referencing Non-Existent Skills

If a SKILL.md references a skill name that does not appear in the discovery list:
- Include the reference in `skill_invocations` with the name as written.
- Add a warning: `"Skill '<parent>' references unknown skill '<ref>' -- not found in discovery."`
- Classification still applies based on the language used.

## Malformed SKILL.md Files

If a SKILL.md file cannot be parsed (empty file, no recognizable structure):
- Include the skill in the manifest with `description: "Unable to parse -- SKILL.md has no recognizable structure."`.
- Set `tool_usage`, `skill_invocations`, `inputs`, and `outputs` to empty arrays.
- Add a warning: `"Skill '<name>' SKILL.md could not be parsed -- included with empty fields."`
