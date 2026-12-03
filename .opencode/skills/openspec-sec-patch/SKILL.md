---
name: openspec-sec-patch
description: "Use when the user wants to generate a patch proposal from vulnerability remediation output, create an OpenSpec change for a CVE fix, turn taint-path analysis into reviewable tasks, or verify that applied patches moved exploitability to not-exploitable. WHENEVER the user asks to draft a patch proposal, create a change for a security fix, generate tasks from remediation analysis, or confirm a fix worked. Examples: create an openspec change for this CVE fix, generate patch tasks from the taint output, verify our patch made the CVE not-exploitable, turn the slice results into tasks for openspec-apply-change, make a change proposal for this advisory. Do not use when the user is still in the analysis phase and has not yet identified the call sites to patch."
---

# openspec-sec-patch

> **Version 0.1.0** · Pattern: Sequential Workflow · Type: Code Scaffolding & Templates

Wraps remediation skill output into an OpenSpec change proposal with per-taint-path tasks, then verifies that applied patches move the exploitability verdict to `not_exploitable`. Requires human review and sign-off before the patch is applied.

---

## When to use

Use after `vuln-remediate`, `vuln-remediate-sqli`, or `vuln-remediate-dep` has identified the call sites or upgrade target. The input is the structured output from one of those skills. Do not use this skill while analysis is still in progress.

---

## Pipeline

### Step 1 — Generate OpenSpec change proposal

Create a change proposal. Structure tasks as follows:

For each **code-change call site** (from `vuln-remediate` or `vuln-remediate-sqli`):
```
Task: Fix <sink_symbol> at <file>:<line>
  Specific change: [from slice output — what must change and why]
  Verification: rgctl vuln analyze confirms not_exploitable for <osv_id>
```

For each **dependency upgrade** (from `vuln-remediate-dep`):
```
Task: Bump <coordinate> to <fixed_version>
  Build file location: [from deps check provenance]
  Transitive override needed: [yes/no based on is_direct]
  Verification: rgctl deps check confirms version out of vulnerable range
```

Include in the proposal header:
- Advisory ID and exploitability verdict before the patch
- Expected verdict after the patch (`not_exploitable`)
- Verification commands (Steps 3–5 below)

Use `openspec-apply-change` to implement the generated tasks.

### Step 2 — Human review gate

Stop here. Present the proposal to the user for review and confirmation. Do not proceed to Step 3 until the user confirms the patch has been applied.

### Step 3 — Refresh graph

After the user confirms the patch is applied:

```bash
rgctl update
```

### Step 4 — Verify exploitability moved

```bash
rgctl -f json vuln analyze --osv $OSV --strict-reachability
```

Expected: `exploitability` is now `not_exploitable`.

Check the justification:
- `vulnerable_code_not_in_execute_path` — the call site was removed
- `inline_mitigations_already_exist` — a check or filter was added

If still `exploitable` or `under_investigation`, surface the remaining `call_sites[]` to the user and return to Step 1 for a follow-up change.

### Step 5 — Call-path regression check

```bash
rgctl -f json review paths --synthetic-head worktree --max-symbols 25
```

Confirms the patch did not introduce new call paths to the same or related sinks. This is a regression guard — not a full re-scan.

---

## Gotchas

1. **Do not skip the human review gate.** The patch must be reviewed before `rgctl update` and verification run. This skill structures work and verifies it — it does not auto-apply fixes.
2. **`rgctl update` must run before re-running `vuln analyze`.** Without refreshing the graph, the analysis reflects pre-patch state and the verdict will appear unchanged.
3. **Verify the justification matches the fix approach.** `vulnerable_code_not_in_execute_path` means removal; `inline_mitigations_already_exist` means a mitigation was added in place. A mismatch may indicate the patch landed in the wrong location.
4. **`review paths --synthetic-head worktree` checks for new paths, not existing ones.** It is a regression guard. Run `vuln analyze` for the full verdict on the original advisory.
5. **If a task covers multiple call sites, verify each one.** An aggregate `not_exploitable` verdict may mask a live call site if the advisory has partial symbol coverage — check `call_sites[]` is empty after the fix.
