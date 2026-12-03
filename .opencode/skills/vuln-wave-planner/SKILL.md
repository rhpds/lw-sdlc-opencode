---
name: vuln-wave-planner
description: "Use when the user wants to prioritize CVE remediation across multiple dependencies, understand which vulnerabilities to fix first, group CVEs by blast radius for phased remediation, get a full vulnerability landscape before planning work, or understand remediation scope across the whole project. WHENEVER the user asks about remediation planning, CVE prioritization, remediation order, or blast-radius comparison across all vulnerabilities. Examples: plan our CVE remediation order, which vulnerabilities are most critical, show me blast radius for all vulnerable deps, group our CVEs by severity and impact, what should we fix this sprint, how much work is our security backlog. Do not use when the user wants to analyze or fix a single specific CVE."
---

# vuln-wave-planner

> **Version 0.1.0** · Pattern: Sequential Workflow · Type: Data Fetching & Analysis

Surfaces structured remediation data for agent-driven wave ordering. The agent decides grouping and sequence — this skill does not encode a fixed wave plan. Wave ordering is a reasoning task, not a computation.

---

## Pipeline

### Step 1 — Hydrate advisories

```bash
rgctl -f json vuln fetch
```

Queries `api.osv.dev` for every locked dependency. Results cached to `.rgctl/osv/`. Skip if `.rgctl/osv/` is already populated and up to date.

### Step 2 — Batch reachability scan

```bash
rgctl -f json vuln scan --osv .rgctl/osv/ --with-dep-stubs --strict-reachability
```

`--with-dep-stubs` stitches transitive call edges from first-party code into dependency bytecode. Required for accurate reachability on JVM and polyglot projects. Builds `.rgctl/dep_stubs.bin` on first run — allow extra time.

Advisories are evaluated in parallel internally. The output contains aggregated `counts` and per-advisory `exploitability` verdicts.

### Step 3 — Blast radius per affected dependency

For each dep with `deps_verdict: "affected_candidate"` in the scan output:

```bash
rgctl -f json blast-radius <dep_boundary_symbol> --depth 2 --summary
```

If the boundary symbol is not obvious:

```bash
rgctl find "<artifact-name>*" --type class
```

### Step 4 — Compile and surface to agent

Build a table per dependency:

| Field | Source |
|---|---|
| Coordinate | matched dep from scan output |
| Advisory IDs | all `osv_id` values for this dep |
| Worst exploitability | worst verdict across all advisories for this dep |
| Blast radius score | blast-radius output |
| Call site count | `paths[]` length from scan |
| Is direct dep | `matched[].is_direct` from deps check |

Present this table to the agent. The agent proposes wave ordering based on:
- Blast radius — fix low-blast-radius leaf deps first
- Shared advisory overlap — deps sharing a vulnerable call site move together
- Direct vs. transitive — direct deps are simpler to bump
- Exploitability severity — prioritize `exploitable` over `under_investigation`

The agent communicates the proposed order and rationale to the user before any work begins.

---

## Gotchas

1. **`vuln scan` output is aggregated — per-advisory detail requires `vuln analyze`.** Use this skill for triage and planning; use `cve-impact` or `vuln-remediate` for call-site-level detail on specific advisories.
2. **`--with-dep-stubs` builds `.rgctl/dep_stubs.bin` — allow extra time on first run.** Subsequent runs reuse the cache.
3. **`blast-radius` needs a symbol, not a dep coordinate.** Run `rgctl find "<artifact-name>*" --type class` to locate candidates when the entry symbol is not obvious.
4. **`vuln scan` always passes `--strict-reachability`.** Inconclusive reachable sinks are counted as `exploitable`. A `not_exploitable` verdict is unchanged.
5. **Dependencies shared across multiple CVEs should be treated as a single change unit.** Fixing one advisory in `jackson-databind` usually means bumping to the version that resolves all known advisories for that artifact — collect all advisory IDs per dep before recommending a target version.
