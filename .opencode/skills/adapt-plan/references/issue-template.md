# Lightwell adapt-plan issue body (remIQ deep-look)

`MODE=plan` fills this shape after deep-look on **main** (vulnerable baseline),
fetching OSV from TPA (when available), running rgctl classify / blast / taint,
then a second **stock** analysis on the Renovate MR head for the already-fixed
report. **Never edit `pom.xml`.** Apply only changes `src/main`, `src/test`,
`REMEDIATION.md`.

---

## remIQ / Lightwell Adapt Plan

**Trigger:** Lightwell remediated dependency validation failure (deep-look)  
**Repository:** `{project_path}`  
**Merge request:** !{mr_iid}  
**PipelineRun:** `{pipeline_run}`  
**Deep-look baseline:** `main` (plan body); MR head used only for the already-fixed report  
**Dependency:** `{group}:{artifact}:{version}` (previous / main `{previous}`)  
**Advisory / CVE:** `{osv_id}` / `{cve_id}`  
**OSV source:** `{tpa-advisory | synthesized | unavailable}`  
**Analysis date:** `{generated_at}`  
**Marker:** `{marker}`

---

## Verdict

| Field | Value |
|---|---|
| Exploitability (main) | `{exploitability}` |
| Justification | `{justification}` |
| Affected dependency | `{coordinate}` |
| Failing checks | `{failing_checks}` |
| Exact failing tests | `{failing_test_count}` |
| Phases reached | `{phases}` |
| Threat model | [threat-model.json](…) (`rgctl vuln threat-model` on main) |

> CI failed after the Renovate bump. remIQ deep-look for this plan runs on **main**.

---

## What the Renovate MR already fixed

| | Version | Exploitability (that tree) |
|---|---|---|
| main (plan baseline) | `{main_version}` | `{main_exploitability}` |
| MR head | `{mr_version}` | `{mr_exploitability}` |

**Already addressed by the MR** — usually the pom bump + stock `not_affected`.

**Still open** — first-party adapt / red CI until `/approve-plan`.

---

## Exact test failures

<details>
<summary>{n} failing test(s) — expand for surefire/failsafe details</summary>

### `{classname}#{name}` ({type})

```text
{message}

{stacktrace}
```

</details>

---

## Affected call sites

| File | Line | Sink / note |
|---|---|---|
| `{file}` | {line} | `{sink}` |

---

## Taint / reachability paths

(From **main** deep-look — Mermaid + hop counts.)

---

## Attack boundaries

(`blast-radius --classify-boundary` on first-party callers.)

---

## OpenVEX

Machine-readable exploitability attestation from remIQ / `rgctl vuln analyze` on
**main** (OpenVEX 0.2). Attached as `openvex.json` and embedded below.

| Status | Vulnerability | Product | Notes |
|---|---|---|---|
| `{status}` | `{CVE/GHSA}` | `pkg:maven/…` | `{justification or status_notes}` |

<details>
<summary>openvex.json</summary>

```json
{openvex_document}
```

</details>

---

## Remediation wave plan

| Dependency | Exploitability | Blast radius | Direct dep | Fix type |
|---|---|---|---|---|
| `{coordinate}` | `{exploitability}` | `{blast}` | yes | code adapt (pom owned by Renovate) |

---

## Affected communities (TPA SBOM)

| App (SBOM community) | Sample PURL |
|---|---|
| `{app}` | `{purl}` |

---

## OpenSpec patch plan

Class-level change table derived from main deep-look + tasks (never bump pom).

Human gate: `/approve-plan` or `/tweak-plan …` **on this issue** only.
