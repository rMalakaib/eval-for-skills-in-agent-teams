> Detailed reference for skill-manifest-command. See [SKILL.md](../SKILL.md) for overview.

# Complete Example

Given a skill tree with two skills:

**skills/prd_structure_analyzer/SKILL.md** (excerpts):
```
# PRD Structure Analyzer
## Purpose
Analyzes a draft PRD to identify structural gaps and missing sections.

## Instructions
First, use `view` to read the uploaded PRD draft at the provided path.
If the PRD is missing 2+ required sections, invoke the `prd_section_generator` skill.
When gaps are detected, use `create_file` to write a gap analysis report.
If `view` fails to read the file, use `bash_tool` with cat as a fallback.
```

**skills/prd_section_generator/SKILL.md** (excerpts):
```
# PRD Section Generator
## Purpose
Generates content for missing PRD sections based on gap analysis.

## Instructions
Read the gap analysis report using `view`.
Use `create_file` to write each generated section.
```

**Generated skill_manifest.json:**

```json
{
  "manifest_version": "1.0",
  "generated_at": "2025-02-12T10:00:00Z",
  "generator": "skills/skill-manifest-command/SKILL.md",
  "skills": {
    "prd_structure_analyzer": {
      "skill_path": "skills/prd_structure_analyzer/SKILL.md",
      "description": "Analyzes a draft PRD to identify structural gaps and missing sections.",
      "context_files": [],
      "tool_usage": [
        {
          "tool_name": "view",
          "necessity": "always",
          "purpose": "Read the uploaded PRD draft at the provided path",
          "expected_count": { "min": 1, "max": 1 }
        },
        {
          "tool_name": "create_file",
          "necessity": "conditional",
          "condition": "Gaps are detected in the PRD",
          "condition_key": "prd_has_gaps",
          "purpose": "Write a gap analysis report",
          "expected_count": { "min": 1, "max": 1 }
        },
        {
          "tool_name": "bash_tool",
          "necessity": "fallback",
          "condition": "view tool fails to read the file",
          "condition_key": "view_tool_failed",
          "purpose": "Fallback file reading via cat",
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
          "description": "Path to the uploaded PRD draft file",
          "necessity": "required"
        }
      ],
      "outputs": [
        {
          "name": "structure_assessment",
          "type": "object",
          "description": "Analysis of PRD structural completeness",
          "necessity": "required"
        },
        {
          "name": "gap_analysis_report",
          "type": "string",
          "description": "Path to the gap analysis report file",
          "necessity": "conditional",
          "condition": "When gaps are detected"
        }
      ]
    },
    "prd_section_generator": {
      "skill_path": "skills/prd_section_generator/SKILL.md",
      "description": "Generates content for missing PRD sections based on gap analysis.",
      "context_files": [],
      "tool_usage": [
        {
          "tool_name": "view",
          "necessity": "always",
          "purpose": "Read the gap analysis report",
          "expected_count": { "min": 1, "max": 1 }
        },
        {
          "tool_name": "create_file",
          "necessity": "always",
          "purpose": "Write each generated section",
          "expected_count": { "min": 1, "max": null }
        }
      ],
      "skill_invocations": [],
      "inputs": [
        {
          "name": "gap_analysis_path",
          "type": "string",
          "description": "Path to the gap analysis report",
          "necessity": "required"
        }
      ],
      "outputs": [
        {
          "name": "generated_sections",
          "type": "array",
          "description": "List of generated section file paths",
          "necessity": "required"
        }
      ]
    }
  }
}
```

**Generated skill_manifest_report.json:**

```json
{
  "generated_at": "2025-02-12T10:00:01Z",
  "manifest_checksum": "sha256:a1b2c3d4e5f6...",
  "skill_count": 2,
  "skills_discovered": [
    "prd_structure_analyzer",
    "prd_section_generator"
  ],
  "tool_mappings_summary": {
    "always": 3,
    "conditional": 1,
    "fallback": 1
  },
  "ambiguities": [],
  "warnings": [],
  "status": "clean"
}
```
