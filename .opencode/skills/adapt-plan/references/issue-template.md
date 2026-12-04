# Lightwell adapt-plan issue body (remIQ deep-look)

`MODE=plan` fills this shape after cloning the Renovate MR head, fetching OSV
from TPA (when available), and running rgctl classify / blast / taint analysis.
**Never edit `pom.xml`.** Apply only changes `src/main`, `src/test`, `REMEDIATION.md`.

---

## remIQ / Lightwell Adapt Plan

**Trigger:** Lightwell remediated dependency validation failure (deep-look)  
**Repository:** `{project_path}`  
**Merge request:** !{mr_iid}  
**PipelineRun:** `{pipeline_run}`  
**Dependency:** `{group}:{artifact}:{version}`  
**Advisory / CVE:** `{osv_id}` / `{cve_id}`  
**OSV source:** `{tpa-advisory | synthesized | unavailable}`  
**Analysis date:** `{generated_at}`  
**Marker:** `{marker}`

---

## Verdict

| Field | Value |
|---|---|
| Exploitability | `{exploitability}` |
| Justification | `{justification}` |
| Affected dependency | `{coordinate}` |
| Failing checks | `{failing_checks}` |
| Exact failing tests | `{failing_test_count}` |
| Phases reached | `{phases}` |

> CI failed after the Renovate bump. remIQ deep-look runs before any code change.

---

## Exact test failures

For each entry in `test_failures[]`:

### `{classname}#{name}` ({type})

```text
{message}

{stacktrace}
```

---

## Affected call sites

| File | Line | Sink / note |
|---|---|---|
| `{file}` | {line} | `{sink}` |

---

## Taint / reachability paths

Numbered paths from `rgctl vuln analyze --with-cfg --with-taint` (or note if unavailable).

---

## Remediation wave plan

| Dependency | Exploitability | Blast radius | Direct dep | Fix type |
|---|---|---|---|---|
| `{coordinate}` | `{verdict}` | {score} | yes | code adapt (pom owned by Renovate) |

---

## Affected communities (TPA SBOM)

| App (SBOM community) | Sample PURL |
|---|---|
| `{app}` | `{purl}` |

---

## OpenSpec patch plan

**Tasks:**

1. Confirm remIQ verdict / taint paths (never edit `pom.xml`)
2. Adapt `src/main/` call sites
3. Augment / add `src/test/` coverage for the patched path
4. `REMEDIATION.md` + `mvn verify` green
5. Push onto Renovate MR !{mr_iid} (one MR)

Human review gate: approve **only on this issue**.

---

## Verification commands

```bash
rgctl discover .
rgctl update
rgctl -f json vuln analyze --osv .rgctl/osv/<advisory>.json --strict-reachability
rgctl -f json review paths --synthetic-head worktree --max-symbols 25
mvn -B verify
```

---

## Ready to execute?

- `/approve-plan` — implement on the linked Renovate MR
- `/tweak-plan <instructions>` — revise, then implement on that same MR
