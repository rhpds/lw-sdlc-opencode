# GitHub Issue Body Template

Use this template in Phase 3 when calling `gh issue create --body-file issue_body.md`.
Replace all `{placeholder}` values with actual data from the analysis output.

---

## remIQ CVE Remediation Plan

**Advisory:** {OSV_ID}
**Repository:** {REPO_URL}
**Analysis date:** {DATE}
**Session:** {SESSION_ID}

---

## Verdict

| Field | Value |
|---|---|
| Exploitability | `{exploitability}` |
| Justification | `{justification}` |
| Affected dependency | `{coordinate}` at `{version}` |
| Call site count | {call_site_count} |
| Phases reached | {phases_reached} |

{If exploitability is not_affected or not_exploitable:}
> No remediation required. Verdict confirmed by rgctl reachability analysis.

---

## Affected call sites

{For each entry in call_sites[] from cve-impact output — omit section if empty:}

| File | Line | Sink |
|---|---|---|
| `{file}` | {line} | `{sink_symbol}` |

---

## Remediation wave plan

{Output from vuln-wave-planner, one row per affected dependency:}

| Dependency | Exploitability | Blast radius | Direct dep | Fix type |
|---|---|---|---|---|
| `{coordinate}` | `{verdict}` | {score} | {yes/no} | {version bump / code change} |

Ordering rationale: low blast-radius leaf dependencies first; backbone dependencies last.

---

## OpenSpec patch plan

{Summary of tasks from openspec-sec-patch — one entry per call site or dep upgrade:}

**Tasks:**

{numbered list, e.g.:}
1. `src/main/java/com/example/Foo.java:42` — replace `ObjectInputStream.readObject` with type-filtered deserializer
2. Bump `org.apache.commons:commons-collections:3.2.1` → `3.2.2`

---

## Verification commands

After the fix is applied:

```bash
rgctl update
rgctl -f json vuln analyze --osv <advisory-file> --strict-reachability   # expect: not_exploitable
rgctl -f json review paths --synthetic-head worktree --max-symbols 25
```

---

## Ready to execute?

[Approve plan and execute change]({AGENT_URL}/approve?session={SESSION_ID})

> Clicking this link triggers the agent to open a pull request implementing the plan above.
> The PR will include tests. No code will be merged automatically — the PR requires human review.
