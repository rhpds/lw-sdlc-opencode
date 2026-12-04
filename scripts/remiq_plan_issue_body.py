#!/usr/bin/env python3
"""Build remIQ-shaped adapt-plan issue body from failure bundle + analysis artifacts."""
from __future__ import annotations

import argparse
import datetime as dt
import json
import os
import pathlib
import re


def _load(path: str) -> dict:
    p = pathlib.Path(path)
    if not p.is_file():
        return {}
    try:
        return json.loads(p.read_text(encoding="utf-8"))
    except Exception:  # noqa: BLE001
        return {}


def fmt_failure(tf: dict) -> str:
    cls = tf.get("classname") or "(unknown class)"
    name = tf.get("name") or "(unknown test)"
    kind = tf.get("type") or "failure"
    msg = (tf.get("message") or "").strip() or "(no message)"
    stack = (tf.get("stacktrace") or "").strip() or "(no stacktrace)"
    return f"### `{cls}#{name}` ({kind})\n\n```text\n{msg}\n\n{stack}\n```\n"


def extract_call_sites(analyze: dict, test_failures: list) -> list[str]:
    sites: list[str] = []
    for key in ("call_sites", "sink_callers", "paths"):
        for item in analyze.get(key) or []:
            if isinstance(item, dict):
                file = item.get("file") or item.get("path") or ""
                line = item.get("line") or item.get("start_line") or ""
                sink = item.get("sink") or item.get("symbol") or item.get("name") or ""
                sites.append(f"| `{file}` | {line} | `{sink}` |")
            elif isinstance(item, str):
                sites.append(f"| `{item[:180]}` |  |  |")
            if len(sites) >= 12:
                return sites
    for tf in test_failures:
        for line in (tf.get("stacktrace") or "").splitlines():
            line = line.strip()
            if ".java:" in line and ("src/main" in line or "src/test" in line or "com.acme" in line):
                sites.append(f"| `{line[:180]}` |  | stack frame |")
            if len(sites) >= 12:
                return sites
    return sites


def extract_taint_paths(analyze: dict) -> str:
    paths = analyze.get("paths") or analyze.get("taint_paths") or []
    if not paths:
        return "_No taint/reachability paths returned by `rgctl vuln analyze` (advisory may lack sink symbols, or OSV was unavailable)._\n"
    rows = []
    for i, p in enumerate(paths[:8], 1):
        if isinstance(p, dict):
            rows.append(
                f"{i}. `{p.get('source') or p.get('from') or '?'}` → "
                f"`{p.get('sink') or p.get('to') or '?'}` "
                f"({p.get('file') or p.get('path') or ''}:{p.get('line') or ''})"
            )
        else:
            rows.append(f"{i}. `{str(p)[:240]}`")
    return "\n".join(rows) + "\n"


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--bundle", required=True)
    ap.add_argument("--meta", default="")
    ap.add_argument("--analyze", default="")
    ap.add_argument("--triage", default="")
    ap.add_argument("--deps", default="")
    ap.add_argument("--blast", default="")
    ap.add_argument("--out", required=True)
    args = ap.parse_args()

    b = _load(args.bundle)
    meta = _load(args.meta) if args.meta else {}
    analyze = _load(args.analyze) if args.analyze else {}
    triage = _load(args.triage) if args.triage else {}
    deps = _load(args.deps) if args.deps else {}
    blast = _load(args.blast) if args.blast else {}

    path = b.get("project_path") or ""
    mr = b.get("mr_iid")
    run = b.get("pipeline_run") or ""
    marker = b.get("marker") or f"lightwell-adapt:{path}:{mr}:{run}"
    when = b.get("generated_at") or dt.datetime.utcnow().isoformat() + "Z"
    dep = b.get("dependency") or {}
    group = dep.get("group") or ""
    artifact = dep.get("artifact") or ""
    version = dep.get("version") or ""
    previous = dep.get("previous") or ""
    coord = f"{group}:{artifact}:{version}" if artifact else "(unknown)"

    failing = b.get("failing") or []
    results = b.get("results") or {}
    test_failures = b.get("test_failures") or []
    fail_checks = ", ".join(f"{x.get('check')} ({x.get('status')})" for x in failing) or "(see results)"

    cve = meta.get("cve_id") or b.get("cve_id") or ""
    osv_id = meta.get("advisory_id") or triage.get("osv_id") or analyze.get("osv_id") or cve or "(none)"
    exploitability = (
        analyze.get("exploitability")
        or (analyze.get("openvex") or {}).get("exploitability")
        or deps.get("verdict")
        or "under_investigation"
    )
    justification = ""
    for stmt in ((analyze.get("openvex") or {}).get("statements") or []):
        if isinstance(stmt, dict) and stmt.get("justification"):
            justification = stmt["justification"]
            break
    if not justification:
        justification = (
            (results.get("regression") or {}).get("details")
            or (results.get("integration_tests") or {}).get("details")
            or "CI failed after Lightwell dependency bump; remIQ deep-look pending human gate."
        )

    sites = extract_call_sites(analyze, test_failures)
    sites_md = (
        "| File | Line | Sink / note |\n|---|---|---|\n" + "\n".join(sites)
        if sites
        else "_No call sites resolved yet. Apply will refine with `rgctl find` / `callers`._"
    )

    communities = meta.get("communities") or []
    if communities:
        comm_md = "| App (SBOM community) | Sample PURL |\n|---|---|\n" + "\n".join(
            f"| `{c.get('app')}` | `{(c.get('purls') or ['—'])[0]}` |" for c in communities
        )
    else:
        comm_md = (
            "_No TPA SBOM community hits for this coordinate "
            f"(`{group}:{artifact}`). Publish SBOMs via `build-push-to-main` or check TPA._"
        )

    blast_score = blast.get("summary") or blast.get("score") or blast.get("blast_radius") or ""
    if isinstance(blast_score, dict):
        blast_score = json.dumps(blast_score)
    wave_md = (
        f"| `{coord}` | `{exploitability}` | {blast_score or 'n/a'} | "
        f"{'yes' if artifact else 'n/a'} | code adapt (pom owned by Renovate) |"
    )

    failures_md = "\n".join(fmt_failure(tf) for tf in test_failures) or (
        "_No surefire/failsafe failure details were attached to the bundle._\n"
    )

    tasks = [
        "1. Confirm remIQ verdict / taint paths above against the bumped dependency "
        f"(`{coord}`) using `rgctl` — **never edit `pom.xml`**.",
        "2. Adapt application code under `src/main/` for each reachable call site "
        "(boundary checks / safer APIs as required by the advisory behaviour).",
        "3. Augment or add tests under `src/test/` that exercise the patched path "
        "(assert the unsafe behaviour is mitigated).",
        "4. Document the approach in `REMEDIATION.md`.",
        "5. Run `mvn verify` until green, then push onto Renovate MR "
        f"!{mr} (one MR — do **not** open a second MR).",
    ]
    # Prefer concrete file:line tasks when analyze gave call sites
    concrete = []
    for item in (analyze.get("call_sites") or [])[:5]:
        if isinstance(item, dict) and (item.get("file") or item.get("path")):
            concrete.append(
                f"- `{item.get('file') or item.get('path')}:{item.get('line') or '?'}` — "
                f"mitigate `{item.get('sink') or item.get('symbol') or 'sink'}`"
            )
    if concrete:
        tasks.insert(2, "3. Priority call sites from analysis:\n" + "\n".join(concrete))
        # renumber trailing roughly
        tasks[3] = "4. Document the approach in `REMEDIATION.md`."
        tasks[4] = (
            "5. Run `mvn verify` until green, then push onto Renovate MR "
            f"!{mr} (one MR — do **not** open a second MR)."
        )

    osv_note = meta.get("source") or "unavailable"
    osv_path = meta.get("osv_path") or ""

    body = f"""## remIQ / Lightwell Adapt Plan

**Trigger:** Lightwell remediated dependency validation failure (deep-look)  
**Repository:** `{path}`  
**Merge request:** !{mr}  
**PipelineRun:** `{run}`  
**Dependency:** `{coord}` (previous `{previous or '—'}`)  
**Advisory / CVE:** `{osv_id}` / `{cve or '—'}`  
**OSV source:** `{osv_note}`{f' (`{osv_path}`)' if osv_path else ''}  
**Analysis date:** {when}  
**Marker:** `{marker}`

---

## Verdict

| Field | Value |
|---|---|
| Exploitability | `{exploitability}` |
| Justification | {justification} |
| Affected dependency | `{coord}` |
| Failing checks | {fail_checks} |
| Exact failing tests | {len(test_failures)} |
| Phases reached | `{analyze.get('phases') or triage.get('phases') or 'n/a'}` |

> CI failed after the Renovate bump. remIQ ran a deep-look (OSV + reachability / blast / communities) before any code change. **pom.xml stays Renovate-owned.**

---

## Exact test failures

{failures_md}

---

## Affected call sites

{sites_md}

---

## Taint / reachability paths

{extract_taint_paths(analyze)}

---

## Remediation wave plan

| Dependency | Exploitability | Blast radius | Direct dep | Fix type |
|---|---|---|---|---|
{wave_md}

Ordering rationale: adapt first-party call sites for this bumped coordinate; do not change the pom (already on the Renovate MR).

---

## Affected communities (TPA SBOM)

{comm_md}

---

## OpenSpec patch plan

**Tasks:**

{chr(10).join(tasks)}

Human review gate: this plan is **not applied** until a human comments `/approve-plan` or `/tweak-plan …` **on this issue** (not on the MR).

---

## Verification commands

```bash
rgctl discover . --full
rgctl update
# when OSV is present:
rgctl -f json vuln analyze --osv .rgctl/osv/<advisory>.json --strict-reachability
rgctl -f json review paths --synthetic-head worktree --max-symbols 25
mvn -B verify
```

---

## Ready to execute?

Approve **only on this issue** (the Renovate MR only links here):

- `/approve-plan` — implement on MR !{mr} (agent comments here + on the MR, then pushes adapt commits to that branch)
- `/tweak-plan <instructions>` — revise the plan, then implement on the same MR

<details><summary>Failure bundle</summary>

```json
{json.dumps(b, indent=2)}
```

</details>

<!-- {marker} -->
"""
    # collapse accidental double blank from empty sections
    body = re.sub(r"\n{4,}", "\n\n\n", body)
    open(args.out, "w", encoding="utf-8").write(body)
    open(args.out + ".meta", "w", encoding="utf-8").write(
        json.dumps({"path": path, "marker": marker, "mr_iid": mr, "osv_id": osv_id, "cve_id": cve})
    )
    print(args.out)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
