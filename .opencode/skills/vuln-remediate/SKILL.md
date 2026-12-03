---
name: vuln-remediate
description: "Use when the user wants to fix a sink-reachable vulnerability that requires code changes, trace a taint path from untrusted input to a vulnerable sink, remediate a deserialization gadget chain, harden XML parser configuration against XXE, or get per-call-site patch guidance. WHENEVER a CVE exploit path goes through unsafe deserialization or XML external entity expansion and the user needs to know exactly which lines to change. Examples: fix the commons-collections deserialization CVE, trace the taint path for CVE-2015-7501, harden our XML parsers against XXE, show me which call sites need patching for jackson-mapper-asl, fix the c3p0 deserialization issue. Do not use when the fix is only a version bump, or for SQL injection which has its own skill."
---

# vuln-remediate

> **Version 0.1.0** · Pattern: Sequential Workflow · Type: Runbooks

Code-change remediation for sink-reachable CVEs. Covers deserialization gadget chains, XXE hardening, and other taint-sink CVE classes. Runs taint analysis and slices each call site — the agent reads the results and determines the appropriate fix pattern from context.

---

## When to use

Use when `cve-impact` returns `exploitable` or `under_investigation` AND the fix requires changing source code, not just bumping a version. The agent determines the fix pattern from the taint sink symbol and slice context. Do not encode a fixed lookup table of CVE class to patch type — read what the sink and data flow reveal and decide from there.

---

## Pipeline

Assumes `OSV` is set to the advisory file path (see `cve-impact`).

### Step 1 — Full taint analysis

```bash
rgctl -f json vuln analyze --osv $OSV --with-cfg --with-taint --strict-reachability
```

CFG and taint tracing are built lazily per call site — this is scoped to the advisory's sink symbols only, not a full graph rebuild. The output contains `sink_callers[]`, `paths[]`, and `call_sites[]` when file/line coordinates are available.

If `paths[]` is empty but `sink_callers[]` is non-empty, taint depth was insufficient. Run standalone taint with higher depth:

```bash
rgctl -f json taint --sink <sink_symbol> --depth 12
```

### Step 2 — Slice each call site

For each entry in `call_sites[]` (or `sink_callers[]` when call_sites is absent):

```bash
rgctl -f json slice <file> --line <line> --variable <variable> --with-alias
```

Where `file`, `line`, and `variable` come directly from the taint output. Do not estimate these values.

### Step 3 — Surface to agent for patch guidance

Present:
- The sink symbol (what is being called unsafely)
- The slice output per call site (data-flow from source to sink)
- The OSV advisory's `affected_methods[]` and `affected_classes[]`

The agent reads this context and proposes the fix. The fix pattern depends entirely on what the sink and data flow show — it may be a type allowlist, a deserializer filter, a library swap, disabling external entity resolution on a parser factory, or something else specific to the call site.

### Step 4 — Verify (after edits)

```bash
rgctl update
rgctl -f json vuln analyze --osv $OSV --strict-reachability
```

Expect `exploitability` to move to `not_exploitable`. If the verdict does not change, surface the remaining `call_sites[]` and return to Step 2.

---

## Gotchas

1. **If `sink_resolution` is `"unresolved"`, the sink is in dependency bytecode, not indexed source.** The taint trace still surfaces first-party callers — slice those. The fix goes in the first-party call site, not the library.
2. **Empty `paths[]` with non-empty `sink_callers[]` means reachability exists but taint depth was insufficient.** Re-run standalone: `rgctl taint --sink <symbol> --depth 12`.
3. **`slice` requires the exact file path and line number from taint output.** Use values from `call_sites[]` directly; do not estimate.
4. **`--with-cfg --with-taint` on `vuln analyze` does not rebuild the full graph.** It is lazily scoped to the advisory's sink symbols only.
5. **Run `rgctl update` before re-running `vuln analyze` after edits.** Without refreshing the graph, the analysis runs on stale index data and the verdict will not reflect the patch.
6. **A `not_exploitable` verdict after patching should carry a matching justification.** `vulnerable_code_not_in_execute_path` means the call site was removed; `inline_mitigations_already_exist` means a check or filter was added. Verify the justification matches the actual fix approach.
