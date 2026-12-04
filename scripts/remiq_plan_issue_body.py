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


def _sink_taint(analyze: dict) -> dict:
    st = analyze.get("sink_taint")
    return st if isinstance(st, dict) else {}


_OPENVEX_STATUS = {
    "exploitable": "affected",
    "affected": "affected",
    "not_affected": "not_affected",
    "not_exploitable": "not_affected",
    "fixed": "fixed",
    "under_investigation": "under_investigation",
}


def _purl(group: str, artifact: str, version: str) -> str:
    g = (group or "").strip()
    a = (artifact or "").strip()
    v = (version or "").strip()
    if not a:
        return ""
    # Maven PURL: pkg:maven/group/artifact@version
    if g:
        return f"pkg:maven/{g}/{a}@{v}" if v else f"pkg:maven/{g}/{a}"
    return f"pkg:maven/{a}@{v}" if v else f"pkg:maven/{a}"


def build_openvex_document(
    *,
    analyze: dict,
    group: str,
    artifact: str,
    version: str,
    cve: str,
    osv_id: str,
    exploitability: str,
    justification: str,
    when: str,
    project_path: str = "",
) -> dict:
    """Normalize rgctl openvex (or synthesize) into an OpenVEX 0.2.0 document."""
    raw = analyze.get("openvex") if isinstance(analyze.get("openvex"), dict) else {}
    # Prefer a full document already returned by rgctl.
    if isinstance(raw.get("statements"), list) and (
        raw.get("@context") or raw.get("context") or raw.get("@id")
    ):
        doc = dict(raw)
        if not doc.get("@context"):
            doc["@context"] = "https://openvex.dev/ns/v0.2.0"
        if not doc.get("author"):
            doc["author"] = "remIQ / Lightwell adapt-plan"
        if not doc.get("timestamp"):
            doc["timestamp"] = when
        return doc

    status = _OPENVEX_STATUS.get((exploitability or "").lower(), "under_investigation")
    vuln_name = (cve or osv_id or "").strip() or "unknown"
    product_id = _purl(group, artifact, version) or (
        f"pkg:generic/{project_path}" if project_path else "pkg:generic/unknown"
    )
    statements = []
    for stmt in raw.get("statements") or []:
        if isinstance(stmt, dict) and (stmt.get("vulnerability") or stmt.get("status")):
            statements.append(stmt)
    if not statements:
        entry: dict = {
            "vulnerability": {"name": vuln_name},
            "products": [{"@id": product_id}],
            "status": status,
        }
        # OpenVEX requires justification only for not_affected.
        if status == "not_affected" and justification:
            # Map free text into a known enum when possible; else inline as note.
            known = {
                "component_not_present",
                "vulnerable_code_not_present",
                "vulnerable_code_not_in_execute_path",
                "vulnerable_code_cannot_be_controlled_by_adversary",
                "inline_mitigations_already_exist",
            }
            jkey = (justification or "").strip().lower().replace(" ", "_")
            if jkey in known:
                entry["justification"] = jkey
            else:
                entry["justification"] = "vulnerable_code_not_in_execute_path"
                entry["status_notes"] = justification
        elif justification:
            entry["status_notes"] = justification
        statements.append(entry)

    return {
        "@context": "https://openvex.dev/ns/v0.2.0",
        "@id": f"https://lightwell.local/openvex/{project_path or 'app'}/{vuln_name}",
        "author": "remIQ / Lightwell adapt-plan (rgctl vuln analyze)",
        "role": "document creator",
        "timestamp": when,
        "version": 1,
        "tooling": "rgctl + remiq_plan_issue_body",
        "statements": statements,
    }


def format_openvex_section(doc: dict, attach_note: str = "") -> str:
    stmts = doc.get("statements") if isinstance(doc.get("statements"), list) else []
    rows = ["| Status | Vulnerability | Product | Notes |", "|---|---|---|---|"]
    for s in stmts[:12]:
        if not isinstance(s, dict):
            continue
        vuln = s.get("vulnerability") or {}
        if isinstance(vuln, dict):
            vname = vuln.get("name") or vuln.get("@id") or "—"
        else:
            vname = str(vuln)
        products = s.get("products") or []
        prod = "—"
        if products and isinstance(products[0], dict):
            prod = products[0].get("@id") or products[0].get("purl") or "—"
        elif products and isinstance(products[0], str):
            prod = products[0]
        status = s.get("status") or "—"
        notes = s.get("status_notes") or s.get("justification") or ""
        rows.append(f"| `{status}` | `{vname}` | `{prod}` | {notes} |")
    table = "\n".join(rows) if len(rows) > 2 else "_No OpenVEX statements._"
    attach = f"\n\n{attach_note}\n" if attach_note else "\n"
    return (
        "Machine-readable exploitability attestation from remIQ / `rgctl vuln analyze` "
        "on the **main** baseline (OpenVEX 0.2). Download the attached "
        "`openvex.json` or use the embedded document below.\n\n"
        f"{table}{attach}\n"
        "<details>\n<summary>openvex.json</summary>\n\n"
        f"```json\n{json.dumps(doc, indent=2)}\n```\n\n"
        "</details>\n"
    )


def extract_call_sites(analyze: dict, test_failures: list) -> list[str]:
    sites: list[str] = []
    st = _sink_taint(analyze)
    # rgctl vuln analyze nests call evidence under sink_taint.
    bags = [
        analyze.get("call_sites"),
        analyze.get("sink_callers"),
        analyze.get("affected_method_callers"),
        st.get("call_sites"),
        st.get("sink_callers"),
    ]
    for bag in bags:
        for item in bag or []:
            if isinstance(item, dict):
                file = (
                    item.get("file")
                    or item.get("file_path")
                    or item.get("path")
                    or ""
                )
                line = item.get("line") or item.get("start_line") or ""
                sink = (
                    item.get("sink")
                    or item.get("target_method")
                    or item.get("symbol")
                    or item.get("caller")
                    or item.get("name")
                    or ""
                )
                sites.append(f"| `{file}` | {line} | `{sink}` |")
            elif isinstance(item, str):
                sites.append(f"|  |  | `{item[:180]}` |")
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


def _short_symbol(raw: str) -> str:
    """Human label for diagrams: drop file coords, keep Class.method."""
    s = (raw or "").strip()
    if not s:
        return "?"
    # "Foo.bar (src/...:12)" → "Foo.bar"
    s = re.sub(r"\s*\([^)]*\)\s*$", "", s).strip()
    parts = s.split(".")
    if len(parts) >= 2:
        return f"{parts[-2]}.{parts[-1]}"
    return s[:80]


def _mermaid_id(label: str, used: dict[str, str]) -> str:
    """Stable mermaid node id from a display label."""
    if label in used:
        return used[label]
    base = re.sub(r"[^A-Za-z0-9_]", "_", label)[:48] or "n"
    if base[0].isdigit():
        base = "n_" + base
    candidate = base
    n = 1
    existing = set(used.values())
    while candidate in existing:
        n += 1
        candidate = f"{base}_{n}"
    used[label] = candidate
    return candidate


def _edge_pair(item: dict | str) -> tuple[str, str, int | None] | None:
    """Return (from, to, hops) for a path or caller_chain entry."""
    if isinstance(item, str) and "→" in item:
        left, _, right = item.partition("→")
        hops = None
        m = re.search(r"\((\d+)\s*hops?\)", item, re.I)
        if m:
            hops = int(m.group(1))
        return left.strip(), right.strip(), hops
    if not isinstance(item, dict):
        return None
    src = item.get("source") or item.get("from") or ""
    dst = item.get("sink") or item.get("to") or ""
    if not src or not dst:
        return None
    hops = item.get("hops")
    try:
        hops_i = int(hops) if hops is not None else None
    except (TypeError, ValueError):
        hops_i = None
    return str(src), str(dst), hops_i


def mermaid_taint_diagram(
    paths: list,
    chains: list,
    *,
    sink: str = "",
) -> str:
    """GitLab-flavoured mermaid flowchart for reachability edges."""
    # (src_label, dst_label, hops)
    edges: list[tuple[str, str, int | None]] = []
    seen: set[tuple[str, str]] = set()
    for bag in (paths, chains):
        for item in bag or []:
            pair = _edge_pair(item)
            if not pair:
                continue
            raw_a, raw_b, hops = pair
            a, b = _short_symbol(raw_a), _short_symbol(raw_b)
            key = (a, b)
            if key in seen or a == b:
                continue
            seen.add(key)
            edges.append((a, b, hops))
            if len(edges) >= 10:
                break
        if len(edges) >= 10:
            break
    if not edges and sink:
        # At least show the sink node when we only have resolution metadata.
        edges.append(("(callers)", _short_symbol(sink), None))
    if not edges:
        return ""

    ids: dict[str, str] = {}
    lines = [
        "```mermaid",
        "flowchart LR",
        "  classDef src fill:#fef3c7,stroke:#b45309,color:#111",
        "  classDef sink fill:#fee2e2,stroke:#b91c1c,color:#111",
        "  classDef mid fill:#e0f2fe,stroke:#0369a1,color:#111",
    ]
    sources = {a for a, _, _ in edges}
    sinks = {b for _, b, _ in edges}
    for a, b, hops in edges:
        ida, idb = _mermaid_id(a, ids), _mermaid_id(b, ids)
        la = a.replace('"', "'")
        lb = b.replace('"', "'")
        if hops is None:
            edge = f'  {ida}["{la}"] --> {idb}["{lb}"]'
        else:
            hop_label = f"{hops} hop" if hops == 1 else f"{hops} hops"
            edge = f'  {ida}["{la}"] -- "{hop_label}" --> {idb}["{lb}"]'
        lines.append(edge)
    for label, nid in ids.items():
        if label in sinks and label not in sources:
            lines.append(f"  class {nid} sink")
        elif label in sources and label not in sinks:
            lines.append(f"  class {nid} src")
        else:
            lines.append(f"  class {nid} mid")
    lines.append("```")
    return "\n".join(lines) + "\n"


def extract_taint_paths(analyze: dict) -> str:
    st = _sink_taint(analyze)
    paths = (
        analyze.get("paths")
        or analyze.get("taint_paths")
        or st.get("paths")
        or []
    )
    chains = list(st.get("caller_chains") or analyze.get("caller_chains") or [])
    # Synthesize chains from call_sites / sink_callers when PDG paths are empty
    # (common for Lightwell advisories that only resolve callers).
    if not chains:
        sink = str(st.get("sink") or analyze.get("sink") or "")
        for site in st.get("call_sites") or analyze.get("call_sites") or []:
            if not isinstance(site, dict):
                continue
            caller = site.get("caller") or site.get("symbol") or ""
            tgt = site.get("target_method") or sink or site.get("sink") or ""
            if caller and tgt:
                chains.append(
                    {
                        "from": caller,
                        "to": tgt,
                        "hops": site.get("hops") if site.get("hops") is not None else 1,
                        "file": site.get("file") or site.get("file_path") or "",
                        "line": site.get("line"),
                    }
                )
        for caller in st.get("sink_callers") or analyze.get("affected_method_callers") or []:
            if isinstance(caller, str) and sink:
                chains.append({"from": caller, "to": sink, "hops": 1})
    rows = []
    for i, p in enumerate(list(paths)[:8], 1):
        if isinstance(p, dict):
            rows.append(
                f"{i}. `{p.get('source') or p.get('from') or '?'}` → "
                f"`{p.get('sink') or p.get('to') or '?'}` "
                f"({p.get('file') or p.get('path') or ''}:{p.get('line') or ''})"
            )
        else:
            rows.append(f"{i}. `{str(p)[:240]}`")
    # caller_chains are the usual evidence when PDG paths[] is empty
    chain_rows_start = len(rows)
    if not rows and chains:
        for i, c in enumerate(list(chains)[:8], 1):
            if isinstance(c, dict):
                hops = c.get("hops")
                hop_s = f" ({hops} hops)" if hops is not None else ""
                rows.append(
                    f"{i}. `{c.get('from') or '?'}` → `{c.get('to') or '?'}`{hop_s}"
                )
            else:
                rows.append(f"{i}. `{str(c)[:240]}`")
    if rows:
        note = ""
        if st.get("sink"):
            note = (
                f"_Sink `{st.get('sink')}` "
                f"(resolution: `{st.get('sink_resolution') or 'n/a'}`"
                f"{'; CFG' if st.get('cfg_available') else ''})._\n\n"
            )
        diagram = mermaid_taint_diagram(
            list(paths)[:8],
            list(chains)[:8] if chain_rows_start == 0 or not paths else list(chains)[:8],
            sink=str(st.get("sink") or ""),
        )
        # Prefer diagram first; keep numbered list as accessible detail.
        parts = [note]
        if diagram:
            parts.append(diagram)
            parts.append("<details>\n<summary>Path list</summary>\n\n")
            parts.append("\n".join(rows))
            parts.append("\n</details>\n")
        else:
            parts.append("\n".join(rows) + "\n")
        return "".join(parts)

    phases = analyze.get("phases") or []
    exploit = analyze.get("exploitability") or ""
    if "deps_check" in phases and exploit in ("not_affected", "not_exploitable") and len(phases) <= 2:
        return (
            "_No taint paths — `vuln analyze` stopped after `deps_check` "
            f"(`{exploit}`). Plan deep-look should use **main** (vulnerable "
            "coordinate); if this still appears, OSV may lack sinks or the "
            "baseline checkout was already on the remediated version._\n"
        )
    return (
        "_No taint/reachability paths returned by `rgctl vuln analyze` "
        "(advisory may lack sink symbols, analyze early-exited, or OSV was unavailable)._\n"
    )


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--bundle", required=True)
    ap.add_argument("--meta", default="")
    ap.add_argument("--analyze", default="")
    ap.add_argument("--triage", default="")
    ap.add_argument("--deps", default="")
    ap.add_argument("--blast", default="")
    ap.add_argument("--mr-report", default="")
    ap.add_argument("--out", required=True)
    ap.add_argument(
        "--openvex-out",
        default="",
        help="write OpenVEX JSON here (default: <out>.openvex.json)",
    )
    ap.add_argument(
        "--threat-model-link",
        default="",
        help="GitLab markdown or URL for the attached rgctl threat-model.json "
        "(shown under the Verdict table)",
    )
    args = ap.parse_args()

    b = _load(args.bundle)
    meta = _load(args.meta) if args.meta else {}
    analyze = _load(args.analyze) if args.analyze else {}
    triage = _load(args.triage) if args.triage else {}
    deps = _load(args.deps) if args.deps else {}
    blast = _load(args.blast) if args.blast else {}
    mr_report = _load(args.mr_report) if args.mr_report else {}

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
    if not sites:
        # Surface advisory sinks from triage even when analyze early-exited.
        for pkg in triage.get("packages") or []:
            for method in pkg.get("affected_methods") or []:
                sites.append(f"| _(advisory sink)_ |  | `{method}` |")
                if len(sites) >= 8:
                    break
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
    if not blast_score and isinstance(blast.get("metrics"), dict):
        m = blast["metrics"]
        if m.get("score") is not None:
            blast_score = f"score={m.get('score')}; callers={m.get('direct_callers_count')}"
    if isinstance(blast_score, dict):
        blast_score = json.dumps(blast_score)
    wave_md = (
        f"| `{coord}` | `{exploitability}` | {blast_score or 'n/a'} | "
        f"{'yes' if artifact else 'n/a'} | code adapt (pom owned by Renovate) |"
    )

    def format_boundaries(blast_doc: dict) -> str:
        boundaries = blast_doc.get("boundaries") or []
        if not boundaries:
            err = blast_doc.get("error") or blast_doc.get("message") or ""
            if err:
                return f"_No boundary labels (`{err}`)._\n"
            return (
                "_No `blast-radius --classify-boundary` results. "
                "Plan will retry when a first-party caller/sink symbol resolves._\n"
            )
        target = ""
        tgt = blast_doc.get("target") if isinstance(blast_doc.get("target"), dict) else {}
        if tgt.get("canonical_fqn") or tgt.get("symbol"):
            target = f"_Target `{tgt.get('canonical_fqn') or tgt.get('symbol')}`"
            if (blast_doc.get("metrics") or {}).get("score") is not None:
                target += f" — blast score `{blast_doc['metrics']['score']}`"
            target += "._\n\n"
        rows = [
            "| Symbol | Kind | Rule | File |",
            "|---|---|---|---|",
        ]
        for b in boundaries[:16]:
            if not isinstance(b, dict):
                continue
            qn = b.get("qualified_name") or b.get("name") or "?"
            kind = b.get("kind") or "?"
            rule = b.get("rule_id") or "—"
            file = b.get("file") or ""
            # shorten absolute sandbox paths
            if "/src/" in file:
                file = "src/" + file.split("/src/", 1)[1]
            rows.append(f"| `{qn}` | `{kind}` | `{rule}` | `{file}` |")
        # Kind tallies for a quick read
        kinds: dict[str, int] = {}
        for b in boundaries:
            if isinstance(b, dict):
                k = str(b.get("kind") or "?")
                kinds[k] = kinds.get(k, 0) + 1
        tally = ", ".join(f"`{k}`×{n}" for k, n in sorted(kinds.items()))
        return target + "\n".join(rows) + f"\n\nKind mix: {tally}.\n"

    boundaries_md = format_boundaries(blast)

    failures_md = "\n".join(fmt_failure(tf) for tf in test_failures) or (
        "_No surefire/failsafe failure details were attached to the bundle._\n"
    )

    def _class_from_fqn(fqn: str) -> str:
        s = (fqn or "").strip()
        s = re.sub(r"\s*\([^)]*\)\s*$", "", s)
        if not s:
            return ""
        # com.acme...Foo.bar → Foo ; Foo.java:31 stack → Foo
        if ".java:" in s:
            s = s.split("(")[-1] if "(" in s else s
            s = s.split(".java:")[0].split(".")[-1]
            return s
        parts = s.split(".")
        if len(parts) >= 2 and parts[-1] and parts[-1][0].islower():
            return parts[-2]  # method → enclosing class
        return parts[-1]

    def planned_class_changes(
        analyze_doc: dict,
        blast_doc: dict,
        failures: list,
        dep_coord: str,
    ) -> str:
        """Short class-level change plan derived from deep-look evidence."""
        st = _sink_taint(analyze_doc)
        sink = st.get("sink") or ""
        sink_short = _short_symbol(str(sink)) if sink else "affected sink"
        # class → summary
        plans: dict[str, str] = {}

        def note(cls: str, summary: str) -> None:
            cls = (cls or "").strip()
            if not cls or cls in ("?", "stack frame"):
                return
            # Prefer the more specific summary if we already have a generic one
            if cls not in plans or len(summary) > len(plans[cls]):
                plans[cls] = summary

        for site in st.get("call_sites") or []:
            if not isinstance(site, dict):
                continue
            cls = _class_from_fqn(str(site.get("caller") or ""))
            tgt = site.get("target_method") or sink_short
            if cls.endswith("IT") or cls.endswith("Test"):
                note(
                    cls,
                    f"Update assertions for `{_short_symbol(str(tgt))}` so "
                    "pathological / boundary inputs expect the remediated rejection "
                    "(or a safe wrapper result), not unconstrained parse success.",
                )
            else:
                note(
                    cls,
                    f"Guard or wrap the call into `{_short_symbol(str(tgt))}` "
                    f"(depth/size limits, catch `{dep_coord}` hard-stop, return a "
                    "controlled error) so untrusted input cannot crash the flow.",
                )

        for caller in st.get("sink_callers") or analyze_doc.get("affected_method_callers") or []:
            if isinstance(caller, str):
                cls = _class_from_fqn(caller)
                if cls.endswith("IT") or cls.endswith("Test"):
                    note(
                        cls,
                        f"Align tests with remediated `{sink_short}` behaviour on "
                        "oversized / deeply nested payloads.",
                    )
                else:
                    note(
                        cls,
                        f"Add a boundary check before `{sink_short}` and fail closed "
                        "on input that the Lightwell build rejects.",
                    )

        for b in blast_doc.get("boundaries") or []:
            if not isinstance(b, dict):
                continue
            cls = _class_from_fqn(str(b.get("qualified_name") or b.get("name") or ""))
            kind = str(b.get("kind") or "")
            if kind == "TEST" or cls.endswith("IT") or cls.endswith("Test"):
                note(
                    cls,
                    "Flip stress / compliance tests to expect rejection (or a handled "
                    f"error) after the `{dep_coord}` behavioural change; keep realistic "
                    "payloads green.",
                )
            elif kind in ("REST_ENDPOINT", "HTTP", "SERVLET", "MESSAGING", "EXTERNAL"):
                note(
                    cls,
                    f"Entrypoint `{kind}`: validate or bound request payloads before they "
                    f"reach `{sink_short}`; map library hard-stops to a client-safe response.",
                )
            elif kind == "INTERNAL":
                note(
                    cls,
                    f"Internal caller: encapsulate `{sink_short}` behind a safe helper "
                    "and propagate a typed failure instead of an unchecked parse blow-up.",
                )

        for tf in failures:
            cls = _class_from_fqn(str(tf.get("classname") or ""))
            name = tf.get("name") or "failing test"
            msg = (tf.get("message") or "").lower()
            if "nesting" in msg or "depth" in msg or "jsonexception" in msg:
                note(
                    cls,
                    f"`{name}`: change the expectation to match the nesting-depth "
                    "hard-stop (assert throw / handled error on pathological input).",
                )
            else:
                note(
                    cls,
                    f"`{name}`: adjust the test for the remediated `{dep_coord}` behaviour.",
                )

        if not plans:
            return (
                "_No class-level change plan yet — deep-look did not resolve call sites. "
                "Apply will refine after `rgctl` callers/taint._\n"
            )

        rows = ["| Class | Planned change |", "|---|---|"]
        # Stable order: main before test
        def sort_key(item: tuple[str, str]) -> tuple[int, str]:
            cls, _ = item
            if cls.endswith("IT") or cls.endswith("Test"):
                return (1, cls)
            return (0, cls)

        for cls, summary in sorted(plans.items(), key=sort_key)[:10]:
            rows.append(f"| `{cls}` | {summary} |")
        return "\n".join(rows) + "\n"

    patch_plan_md = planned_class_changes(analyze, blast, test_failures, coord)

    def format_mr_report(doc: dict) -> str:
        if not doc or not (doc.get("already_fixed") or doc.get("mr") or doc.get("dependency")):
            return (
                "_No MR already-fixed report "
                "(missing MR iid, clone, or stock analysis on the Renovate head)._\n"
            )
        d = doc.get("dependency") or {}
        main_v = d.get("main_version") or previous or "—"
        mr_v = d.get("mr_version") or version or "—"
        files = doc.get("files_touched") or []
        file_md = (
            ", ".join(f"`{f}`" for f in files[:16]) + ("…" if len(files) > 16 else "")
            if files
            else "_none detected_"
        )
        already = doc.get("already_fixed") or []
        still = doc.get("still_open") or []
        already_md = "\n".join(f"- {x}" for x in already) if already else "- _(none)_"
        still_md = "\n".join(f"- {x}" for x in still) if still else "- _(none)_"
        mr_ex = (doc.get("mr") or {}).get("exploitability") or "n/a"
        main_ex = (doc.get("main") or {}).get("exploitability") or exploitability or "n/a"
        return (
            f"Deep-look for the **plan** used **main** (`{d.get('coord_main') or main_v}` → "
            f"exploitability `{main_ex}`). A second pass on **MR !{doc.get('mr_iid') or mr}** "
            f"used stock OSV (no reachability rewrite) so we can see what Renovate already closed.\n\n"
            f"| | Version | Exploitability (that tree) |\n|---|---|---|\n"
            f"| main (plan baseline) | `{main_v}` | `{main_ex}` |\n"
            f"| MR head | `{mr_v}` | `{mr_ex}` |\n\n"
            f"**Files touched on the MR:** {file_md}\n\n"
            f"**Already addressed by the MR**\n\n{already_md}\n\n"
            f"**Still open (for `/approve-plan`)**\n\n{still_md}\n"
        )

    mr_report_md = format_mr_report(mr_report)

    # Prefer main-tree coordinate for the product PURL (vulnerable baseline).
    openvex_version = previous or version
    openvex_doc = build_openvex_document(
        analyze=analyze,
        group=group,
        artifact=artifact,
        version=openvex_version,
        cve=cve,
        osv_id=str(osv_id),
        exploitability=str(exploitability),
        justification=str(justification),
        when=str(when),
        project_path=str(path),
    )
    openvex_path = args.openvex_out or (args.out + ".openvex.json")
    open(openvex_path, "w", encoding="utf-8").write(json.dumps(openvex_doc, indent=2) + "\n")
    openvex_md = format_openvex_section(openvex_doc)

    tasks = [
        "1. Confirm remIQ verdict / taint / boundaries above against the **main** "
        f"baseline and the bumped dependency (`{coord}`) — **never edit `pom.xml`**.",
        "2. Apply the class changes summarized in the table "
        "(production callers first, then tests).",
        "3. Document the approach in `REMEDIATION.md`.",
        "4. Run `mvn verify` until green, then push onto Renovate MR "
        f"!{mr} (one MR — do **not** open a second MR).",
    ]

    osv_note = meta.get("source") or "unavailable"
    osv_path = meta.get("osv_path") or ""
    baseline = b.get("_plan_baseline") or (mr_report.get("baseline") if mr_report else "") or "main"

    threat_link = (args.threat_model_link or "").strip()
    if threat_link:
        # project-upload returns markdown like [threat-model.json](/uploads/...)
        link_md = threat_link if threat_link.startswith("[") else f"[threat-model.json]({threat_link})"
        threat_model_row = (
            f"| Threat model | {link_md} (`rgctl vuln threat-model` on main) |"
        )
    else:
        threat_model_row = (
            "| Threat model | _not generated_ |"
        )

    body = f"""## remIQ / Lightwell Adapt Plan

**Trigger:** Lightwell remediated dependency validation failure (deep-look)  
**Repository:** `{path}`  
**Merge request:** !{mr}  
**PipelineRun:** `{run}`  
**Deep-look baseline:** `{baseline}` (plan body); MR head used only for the already-fixed report  
**Dependency:** `{coord}` (previous / main `{previous or '—'}`)  
**Advisory / CVE:** `{osv_id}` / `{cve or '—'}`  
**OSV source:** `{osv_note}`{f' (`{osv_path}`)' if osv_path else ''}  
**Analysis date:** {when}  
**Marker:** `{marker}`

---

## Verdict

| Field | Value |
|---|---|
| Exploitability (main) | `{exploitability}` |
| Justification | {justification} |
| Affected dependency | `{coord}` |
| Failing checks | {fail_checks} |
| Exact failing tests | {len(test_failures)} |
| Phases reached | `{analyze.get('phases') or triage.get('phases') or 'n/a'}` |
{threat_model_row}

> CI failed after the Renovate bump. remIQ deep-look for this plan runs on **main** (vulnerable tree) so taint / boundaries reflect real reachability. **pom.xml stays Renovate-owned.**

---

## What the Renovate MR already fixed

{mr_report_md}

---

## Exact test failures

{failures_md}

---

## Affected call sites

{sites_md}

---

## Taint / reachability paths

These edges show which first-party code can reach the vulnerable sink on **main**, and how many call hops that path takes.

{extract_taint_paths(analyze)}

---

## Attack boundaries

Each caller is labeled by how it faces the outside world (for example `TEST`, `INTERNAL`, or an HTTP/messaging entrypoint) so you can tell whether the sink is only hit from tests or from a real attack surface.

{boundaries_md}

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

What we intend to change (class-level, not a line-by-line diff) — derived from the **main** deep-look:

{patch_plan_md}

**Tasks:**

{chr(10).join(tasks)}

Human review gate: this plan is **not applied** until a human comments `/approve-plan` or `/tweak-plan …` **on this issue** (not on the MR).

---

## OpenVEX

{openvex_md}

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
{json.dumps({k: v for k, v in b.items() if not str(k).startswith('_')}, indent=2)}
```

</details>

<!-- {marker} -->
"""
    # collapse accidental double blank from empty sections
    body = re.sub(r"\n{4,}", "\n\n\n", body)
    open(args.out, "w", encoding="utf-8").write(body)
    open(args.out + ".meta", "w", encoding="utf-8").write(
        json.dumps(
            {
                "path": path,
                "marker": marker,
                "mr_iid": mr,
                "osv_id": osv_id,
                "cve_id": cve,
                "openvex_path": openvex_path,
            }
        )
    )
    print(args.out)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
