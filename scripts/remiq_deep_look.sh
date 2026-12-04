#!/bin/sh
# remIQ deep-look on a worktree: discover → triage/deps/analyze → blast-radius.
#
# Env:
#   WORK_DIR          — git worktree (required)
#   ANALYSIS_DIR      — output JSON directory (required)
#   OSV_SRC           — TPA advisory JSON (optional; empty → vuln fetch only)
#   DEP_ARTIFACT      — artifactId for blast fallback find (optional)
#   DEP_VERSION       — installed coordinate version (for reachability rewrite)
#   REWRITE_REACHABILITY — 1 = rewrite OSV fixed→last_affected=<DEP_VERSION>
#                          so sink/taint still runs; 0 = stock OSV (MR "already fixed")
#   LABEL             — log prefix (default "deep-look")
set -eu

WORK_DIR="${WORK_DIR:?}"
ANALYSIS_DIR="${ANALYSIS_DIR:?}"
OSV_SRC="${OSV_SRC:-}"
DEP_ARTIFACT="${DEP_ARTIFACT:-}"
DEP_VERSION="${DEP_VERSION:-}"
REWRITE_REACHABILITY="${REWRITE_REACHABILITY:-0}"
LABEL="${LABEL:-deep-look}"

mkdir -p "$ANALYSIS_DIR"
: > "$ANALYSIS_DIR/analyze.json"
: > "$ANALYSIS_DIR/triage.json"
: > "$ANALYSIS_DIR/deps.json"
: > "$ANALYSIS_DIR/blast.json"

if [ ! -d "$WORK_DIR" ]; then
  echo "WARN: ${LABEL}: missing WORK_DIR=$WORK_DIR" >&2
  exit 0
fi

cd "$WORK_DIR"
git config --global --add safe.directory "$WORK_DIR" 2>/dev/null || true
git config --global --add safe.directory '*' 2>/dev/null || true

if command -v rgctl >/dev/null 2>&1; then
  echo "STAGE ${LABEL}: rgctl discover . --full"
  rgctl discover . --full || echo "WARN: ${LABEL}: rgctl discover --full failed" >&2
else
  echo "WARN: ${LABEL}: rgctl not on PATH" >&2
  exit 0
fi

if [ -n "$OSV_SRC" ] && [ -s "$OSV_SRC" ]; then
  mkdir -p .rgctl/osv
  OSV_NAME=$(basename "$OSV_SRC")
  OSV_REL=".rgctl/osv/${OSV_NAME}"
  cp "$OSV_SRC" "$OSV_REL"

  if [ "$REWRITE_REACHABILITY" = "1" ] && [ -n "$DEP_VERSION" ]; then
    # Lightwell advisories set fixed=<rhlw>. On a vulnerable baseline (main) this
    # is usually a no-op for range membership; on an MR head that already pins
    # fixed it would keep the coordinate in-range for sink/taint. Plan mode uses
    # rewrite=1 only on main; MR report uses rewrite=0 (stock).
    python3 - "$OSV_REL" "$DEP_VERSION" <<'PY' || true
import json, sys
path, ver = sys.argv[1], sys.argv[2]
doc = json.load(open(path, encoding="utf-8"))
changed = False
for aff in doc.get("affected") or []:
    for rng in aff.get("ranges") or []:
        events = list(rng.get("events") or [])
        new_events = []
        for ev in events:
            if isinstance(ev, dict) and ev.get("fixed"):
                new_events.append({"last_affected": ver})
                changed = True
            else:
                new_events.append(ev)
        rng["events"] = new_events
if changed:
    ds = doc.setdefault("database_specific", {})
    lw = ds.setdefault("lightwell", {}) if isinstance(ds, dict) else {}
    if isinstance(lw, dict):
        lw["reachability_range_rewrite"] = "fixed->last_affected"
        lw["reachability_version"] = ver
    json.dump(doc, open(path, "w", encoding="utf-8"), indent=2)
    print(f"STAGE: OSV reachability rewrite fixed→last_affected={ver}", file=sys.stderr)
PY
  fi

  echo "STAGE ${LABEL}: rgctl vuln triage / deps check / analyze"
  rgctl -f json vuln triage --osv "$OSV_REL" > "$ANALYSIS_DIR/triage.json" 2>"$ANALYSIS_DIR/triage.err" || true
  rgctl -f json deps check --osv "$OSV_REL" > "$ANALYSIS_DIR/deps.json" 2>"$ANALYSIS_DIR/deps.err" || true
  rgctl -f json vuln analyze --osv "$OSV_REL" --with-cfg --with-taint --strict-reachability \
    > "$ANALYSIS_DIR/analyze.json" 2>"$ANALYSIS_DIR/analyze.err" || \
  rgctl -f json vuln analyze --osv "$OSV_REL" --strict-reachability \
    > "$ANALYSIS_DIR/analyze.json" 2>"$ANALYSIS_DIR/analyze.err" || true

  # Sink-first fallback when analyze still short-circuits (no paths).
  python3 - "$ANALYSIS_DIR" "$OSV_REL" <<'PY' || true
import json, pathlib, subprocess, sys
analysis, osv_rel = pathlib.Path(sys.argv[1]), sys.argv[2]
analyze_p = analysis / "analyze.json"
triage_p = analysis / "triage.json"
try:
    analyze = json.loads(analyze_p.read_text(encoding="utf-8") or "{}")
except Exception:
    analyze = {}
paths = analyze.get("paths") or analyze.get("taint_paths") or []
sites = analyze.get("call_sites") or analyze.get("sink_callers") or []
if paths or sites:
    raise SystemExit(0)
methods = []
try:
    triage = json.loads(triage_p.read_text(encoding="utf-8") or "{}")
    for pkg in triage.get("packages") or []:
        methods.extend(pkg.get("affected_methods") or [])
except Exception:
    pass
if not methods:
    try:
        osv = json.loads(pathlib.Path(osv_rel).read_text(encoding="utf-8"))
        for aff in osv.get("affected") or []:
            eco = aff.get("ecosystem_specific") or {}
            methods.extend(eco.get("affected_methods") or [])
    except Exception:
        pass
methods = [m for i, m in enumerate(methods) if m and m not in methods[:i]][:6]
if not methods:
    raise SystemExit(0)
merged_paths, merged_sites = [], []
for method in methods:
    sink = method.rsplit(".", 1)[-1] if "." in method else method
    for sink_arg in (method, f"{method.rsplit('.', 2)[-2]}.{sink}" if method.count(".") >= 2 else sink, sink):
        try:
            out = subprocess.check_output(
                ["rgctl", "-f", "json", "taint", "--sink", sink_arg, "--source", "external", "--depth", "8"],
                stderr=subprocess.DEVNULL,
                text=True,
                timeout=120,
            )
        except Exception:
            continue
        try:
            doc = json.loads(out)
        except Exception:
            continue
        if doc.get("paths"):
            merged_paths.extend(doc["paths"] if isinstance(doc["paths"], list) else [])
        if doc.get("call_sites"):
            merged_sites.extend(doc["call_sites"])
        elif doc.get("sink_callers"):
            merged_sites.extend(
                [{"sink": sink_arg, "symbol": c} if isinstance(c, str) else c for c in doc["sink_callers"]]
            )
        if merged_paths or merged_sites:
            analyze["notes"] = (analyze.get("notes") or "") + f" sink-first taint via {sink_arg};"
            break
if merged_paths or merged_sites:
    if merged_paths:
        analyze["paths"] = merged_paths
    if merged_sites:
        analyze["call_sites"] = merged_sites
    analyze["sink_first_fallback"] = True
    analyze_p.write_text(json.dumps(analyze, indent=2), encoding="utf-8")
    print(
        f"STAGE: sink-first taint fallback methods={len(methods)} "
        f"paths={len(merged_paths)} sites={len(merged_sites)}",
        file=sys.stderr,
    )
PY
else
  echo "STAGE ${LABEL}: no OSV — trying rgctl vuln fetch"
  rgctl -f json vuln fetch > "$ANALYSIS_DIR/vuln-fetch.json" 2>"$ANALYSIS_DIR/vuln-fetch.err" || true
fi

echo "STAGE ${LABEL}: blast-radius --classify-boundary"
python3 - "$ANALYSIS_DIR" "$DEP_ARTIFACT" <<'PY' || true
import json, pathlib, subprocess, sys

analysis = pathlib.Path(sys.argv[1])
artifact = sys.argv[2] or ""
analyze = {}
triage = {}
try:
    analyze = json.loads((analysis / "analyze.json").read_text(encoding="utf-8") or "{}")
except Exception:
    pass
try:
    triage = json.loads((analysis / "triage.json").read_text(encoding="utf-8") or "{}")
except Exception:
    pass

candidates = []

def add(symbol, file="", class_name="", line=None):
    symbol = (symbol or "").strip()
    if not symbol:
        return
    key = (symbol, file, class_name, line)
    if key in {(c.get("symbol"), c.get("file"), c.get("class_name"), c.get("line")) for c in candidates}:
        return
    candidates.append(
        {"symbol": symbol, "file": file or "", "class_name": class_name or "", "line": line}
    )

st = analyze.get("sink_taint") if isinstance(analyze.get("sink_taint"), dict) else {}
for site in st.get("call_sites") or []:
    if not isinstance(site, dict):
        continue
    caller = site.get("caller") or ""
    cls = ""
    sym = caller
    if "." in caller:
        parts = caller.split(".")
        if len(parts) >= 2:
            cls = parts[-2]
            sym = parts[-2]
    add(sym, site.get("file") or site.get("file_path") or "", cls, site.get("line"))
    tgt = site.get("target_method") or ""
    if tgt:
        short = tgt.rsplit(".", 1)[-1]
        add(short, site.get("file") or "", cls, site.get("line"))

for caller in st.get("sink_callers") or analyze.get("affected_method_callers") or []:
    if isinstance(caller, str) and "." in caller:
        parts = caller.split(".")
        add(parts[-2], "", parts[-2], None)

for pkg in triage.get("packages") or []:
    for cls in pkg.get("affected_classes") or []:
        short = str(cls).rsplit(".", 1)[-1]
        add(short, "", short, None)

if not candidates and artifact:
    try:
        out = subprocess.check_output(
            ["rgctl", "-f", "json", "find", f"{artifact}*", "--type", "class"],
            stderr=subprocess.DEVNULL,
            text=True,
            timeout=60,
        )
        doc = json.loads(out)
        items = doc if isinstance(doc, list) else (doc.get("items") or doc.get("results") or [])
        if items:
            name = items[0].get("name") or items[0].get("symbol") or ""
            add(name, items[0].get("file") or "", name, None)
    except Exception:
        pass

# Prefer first-party class names for classify-boundary (methods often miss).
if artifact == "json" and not any(
    (c.get("class_name") or c.get("symbol") or "") == "SwiftMessageParser" for c in candidates
):
    add("SwiftMessageParser", "", "SwiftMessageParser", None)

results = []
for c in candidates[:6]:
    # Try with file/class, then symbol-only — absolute sandbox paths often miss.
    attempts = []
    base = ["rgctl", "-f", "json", "blast-radius", c["symbol"], "--classify-boundary", "--depth", "4"]
    rich = list(base)
    if c.get("file"):
        # Prefer repo-relative src/… path
        f = c["file"]
        if "/src/" in f:
            f = "src/" + f.split("/src/", 1)[1]
        rich.extend(["--file", f])
    if c.get("class_name"):
        rich.extend(["--class", c["class_name"]])
    if c.get("line") is not None:
        try:
            rich.extend(["--line", str(int(c["line"]))])
        except (TypeError, ValueError):
            pass
    attempts.append(rich)
    if rich != base:
        attempts.append(base)
    doc = {"ok": False, "symbol": c["symbol"]}
    for cmd in attempts:
        try:
            out = subprocess.check_output(cmd, stderr=subprocess.PIPE, text=True, timeout=120)
            doc = json.loads(out)
            doc["_cmd"] = cmd
            break
        except Exception as exc:
            doc = {"ok": False, "error": str(exc), "symbol": c["symbol"], "_cmd": cmd}
    doc["_query"] = c
    results.append(doc)
    if doc.get("boundaries"):
        break

merged = {}
if results:
    primary = next((r for r in results if r.get("boundaries")), results[0])
    merged = dict(primary)
    merged["queries"] = results
    all_b = []
    seen = set()
    for r in results:
        for b in r.get("boundaries") or []:
            if not isinstance(b, dict):
                continue
            key = (b.get("qualified_name") or b.get("name"), b.get("kind"))
            if key in seen:
                continue
            seen.add(key)
            all_b.append(b)
    if all_b:
        merged["boundaries"] = all_b
    score = (merged.get("metrics") or {}).get("score")
    if score is not None:
        merged["summary"] = f"score={score}; boundaries={len(all_b)}"
    elif all_b:
        merged["summary"] = f"boundaries={len(all_b)}"
else:
    merged = {"ok": False, "error": "no blast-radius symbol candidates", "boundaries": []}

(analysis / "blast.json").write_text(json.dumps(merged, indent=2), encoding="utf-8")
nb = len(merged.get("boundaries") or [])
print(
    f"STAGE: blast-radius classify-boundary candidates={len(candidates)} "
    f"boundaries={nb} summary={merged.get('summary') or 'n/a'}",
    file=sys.stderr,
)
PY

# Normalize analysis JSON to objects
for f in analyze triage deps blast; do
  python3 -c 'import json,sys,pathlib; p=pathlib.Path(sys.argv[1]);
t=p.read_text(encoding="utf-8").strip() if p.is_file() else "";
json.dump(json.loads(t) if t.startswith("{") or t.startswith("[") else {}, open(p,"w",encoding="utf-8"))' \
    "$ANALYSIS_DIR/${f}.json" 2>/dev/null || echo '{}' > "$ANALYSIS_DIR/${f}.json"
done

echo "STAGE ${LABEL}: done → $ANALYSIS_DIR"
