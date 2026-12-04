#!/bin/sh
# Ephemeral Agent Sandbox runner for adapt-plan.
#
# Modes (ADAPT_PLAN_MODE):
#   plan   — deep-look: clone MR, fetch OSV from TPA, rgctl classify/blast/taint,
#            remIQ-shaped GitLab issue (no code changes / no pom edits).
#   apply  — LLM implements the issue plan on the Renovate MR branch (after /approve-plan).
#   tweak  — LLM revises from COMMENT_BODY, then implements on that same MR (/tweak-plan).
#
# Env:
#   FAILURE_BUNDLE_PATH, GITLAB_URL, GITLAB_PAT/GITLAB_TOKEN
#   ADAPT_PLAN_MODE (default plan)
#   ISSUE_IID (required for apply/tweak)
#   COMMENT_BODY (optional; tweak instructions)
#   ADAPT_PLAN_TIMEOUT_SEC (default 1800)
#   TPA_URL, TPA_CLIENT_ID, TPA_CLIENT_SECRET, KC_TOKEN_URL (optional; OSV + communities)
set -eu

BUNDLE="${FAILURE_BUNDLE_PATH:-/workspace/lightwell-failure-bundle.json}"
BASE="${OPENCODE_BASE_URL:-http://127.0.0.1:4096}"
TIMEOUT="${ADAPT_PLAN_TIMEOUT_SEC:-1800}"
AGENT="${ADAPT_PLAN_AGENT:-adapt-plan}"
ROOT="${OPENCODE_APP_ROOT:-/app}"
MODE="${ADAPT_PLAN_MODE:-plan}"
ISSUE_IID="${ISSUE_IID:-}"
COMMENT_BODY="${COMMENT_BODY:-}"
API="${ROOT}/scripts/gitlab_api.py"

# Prefer remIQ agent PAT (issues/notes/pushes attributed to that GitLab user).
if [ -z "${GITLAB_PAT:-}${GITLAB_TOKEN:-}" ] && [ -n "${GITLAB_PAT_FALLBACK:-}" ]; then
  export GITLAB_PAT="${GITLAB_PAT_FALLBACK}"
  export GITLAB_TOKEN="${GITLAB_PAT_FALLBACK}"
  echo "STAGE auth: using GITLAB_PAT_FALLBACK (root) — remiq-agent secret missing"
elif [ -n "${GITLAB_PAT:-}" ] || [ -n "${GITLAB_TOKEN:-}" ]; then
  export GITLAB_PAT="${GITLAB_PAT:-${GITLAB_TOKEN}}"
  export GITLAB_TOKEN="${GITLAB_TOKEN:-${GITLAB_PAT}}"
  echo "STAGE auth: GitLab PAT present (user=${GITLAB_USERNAME:-unknown})"
fi

if [ ! -f "$BUNDLE" ]; then
  echo "ERROR: missing failure bundle at $BUNDLE" >&2
  exit 2
fi

case "$MODE" in
  plan|apply|tweak) ;;
  *) echo "ERROR: ADAPT_PLAN_MODE must be plan|apply|tweak (got $MODE)" >&2; exit 2 ;;
esac
if [ "$MODE" != "plan" ] && [ -z "$ISSUE_IID" ]; then
  echo "ERROR: ISSUE_IID required for mode=$MODE" >&2
  exit 2
fi

export HOME="${HOME:-/tmp}"
export XDG_DATA_HOME="${XDG_DATA_HOME:-/tmp}"
export XDG_CACHE_HOME="${XDG_CACHE_HOME:-/tmp}"
export XDG_CONFIG_HOME="${XDG_CONFIG_HOME:-/tmp}"

# Secret mounts are read-only; copy so apply can hydrate/rewrite the bundle.
WRITABLE_BUNDLE="${HOME}/lightwell-failure-bundle.json"
cp "$BUNDLE" "$WRITABLE_BUNDLE"
BUNDLE="$WRITABLE_BUNDLE"

cd "$ROOT"

# ---------- MODE=plan: remIQ deep-look (OSV/TPA + rgctl), then issue ----------
if [ "$MODE" = "plan" ]; then
  echo "STAGE plan: remIQ deep-look (clone → TPA OSV → rgctl classify/blast/taint → issue)"
  PROJECT_PATH=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1],encoding="utf-8")).get("project_path") or "")' "$BUNDLE")
  MR_IID_PLAN=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1],encoding="utf-8")).get("mr_iid") or 0)' "$BUNDLE")
  MARKER=$(python3 -c 'import json,sys; b=json.load(open(sys.argv[1],encoding="utf-8")); print(b.get("marker") or "")' "$BUNDLE")
  GITLAB_URL="${GITLAB_URL:-}"
  GITLAB_PAT="${GITLAB_PAT:-${GITLAB_TOKEN:-}}"
  WORK_DIR="${HOME}/work"
  ANALYSIS_DIR="${HOME}/remiq-analysis"
  mkdir -p "$ANALYSIS_DIR"
  OSV_OUT="${ANALYSIS_DIR}/advisory.json"
  META_OUT="${ANALYSIS_DIR}/tpa-meta.json"
  : > "$ANALYSIS_DIR/analyze.json"
  : > "$ANALYSIS_DIR/triage.json"
  : > "$ANALYSIS_DIR/deps.json"
  : > "$ANALYSIS_DIR/blast.json"
  echo '{}' > "$META_OUT"

  if [ -n "$PROJECT_PATH" ] && [ -n "$GITLAB_URL" ] && [ -n "$GITLAB_PAT" ]; then
    echo "STAGE plan: clone ${PROJECT_PATH} (MR !${MR_IID_PLAN})"
    rm -rf "$WORK_DIR"
    mkdir -p "$WORK_DIR"
    CLONE_URL=$(GITLAB_URL="$GITLAB_URL" GITLAB_PAT="$GITLAB_PAT" PROJECT_PATH="$PROJECT_PATH" python3 - <<'PY'
import os
from urllib.parse import quote, urlparse, urlunparse
base = os.environ["GITLAB_URL"].rstrip("/")
pat = os.environ["GITLAB_PAT"]
path = os.environ["PROJECT_PATH"].strip("/")
parsed = urlparse(base)
netloc = f"oauth2:{quote(pat, safe='')}@{parsed.hostname}"
if parsed.port:
    netloc += f":{parsed.port}"
print(urlunparse((parsed.scheme, netloc, "/" + path + ".git", "", "", "")))
PY
)
    GIT_SSL_NO_VERIFY=true git -c http.sslVerify=false clone --depth 50 "$CLONE_URL" "$WORK_DIR" || \
      echo "WARN: clone failed; continuing with bundle-only plan" >&2
    if [ -d "$WORK_DIR/.git" ] && [ "$MR_IID_PLAN" != "0" ]; then
      (
        cd "$WORK_DIR"
        GIT_SSL_NO_VERIFY=true git -c http.sslVerify=false fetch origin "merge-requests/${MR_IID_PLAN}/head:mr-${MR_IID_PLAN}" || true
        git checkout "mr-${MR_IID_PLAN}" 2>/dev/null || git checkout -B "mr-${MR_IID_PLAN}" "FETCH_HEAD" 2>/dev/null || true
      )
    fi
    # Enrich bundle dependency from pom if missing
    BUNDLE="$BUNDLE" WORK_DIR="$WORK_DIR" python3 - <<'PY' || true
import json, os, re, pathlib
bpath = os.environ["BUNDLE"]
b = json.load(open(bpath, encoding="utf-8"))
dep = b.get("dependency") or {}
pom = pathlib.Path(os.environ["WORK_DIR"]) / "pom.xml"
if pom.is_file() and not dep.get("artifact"):
    text = pom.read_text(encoding="utf-8", errors="replace")
    # Prefer org.json if present (ADR-073 junction); else first non-plugin dependency.
    for m in re.finditer(
        r"<dependency>\s*<groupId>([^<]+)</groupId>\s*<artifactId>([^<]+)</artifactId>\s*<version>([^<]+)</version>",
        text,
        re.S,
    ):
        g, a, v = m.group(1).strip(), m.group(2).strip(), m.group(3).strip()
        if "plugin" in g:
            continue
        dep = {"group": g, "artifact": a, "version": v, "previous": dep.get("previous") or ""}
        if a == "json" and "json" in g:
            break
    if dep.get("artifact"):
        b["dependency"] = dep
        json.dump(b, open(bpath, "w", encoding="utf-8"), indent=2)
        print(f"STAGE plan: dependency from pom → {dep.get('group')}:{dep.get('artifact')}:{dep.get('version')}")
PY

    if [ -d "$WORK_DIR/.git" ] || [ -d "$WORK_DIR" ]; then
      echo "STAGE plan: rgctl discover . --full"
      (
        cd "$WORK_DIR"
        # Sandbox UID may not own the clone; rgctl --full touches git metadata.
        git config --global --add safe.directory "$WORK_DIR" 2>/dev/null || true
        git config --global --add safe.directory '*' 2>/dev/null || true
        if command -v rgctl >/dev/null 2>&1; then
          # --full: staged pipeline (snapshot → CFG/Universe/harmonic/taint → semantic)
          rgctl discover . --full || echo "WARN: rgctl discover --full failed" >&2
        else
          echo "WARN: rgctl not on PATH" >&2
        fi
      )
    fi

    DEP_GROUP=$(python3 -c 'import json,sys; d=(json.load(open(sys.argv[1],encoding="utf-8")).get("dependency") or {}); print(d.get("group") or "")' "$BUNDLE")
    DEP_ARTIFACT=$(python3 -c 'import json,sys; d=(json.load(open(sys.argv[1],encoding="utf-8")).get("dependency") or {}); print(d.get("artifact") or "")' "$BUNDLE")
    DEP_VERSION=$(python3 -c 'import json,sys; d=(json.load(open(sys.argv[1],encoding="utf-8")).get("dependency") or {}); print(d.get("version") or "")' "$BUNDLE")
    CVE_ID=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1],encoding="utf-8")).get("cve_id") or "")' "$BUNDLE")

    echo "STAGE plan: fetch OSV from TPA (best-effort)"
    DEPENDENCY_GROUP="$DEP_GROUP" DEPENDENCY_ARTIFACT="$DEP_ARTIFACT" \
      DEPENDENCY_VERSION="$DEP_VERSION" CVE_ID="$CVE_ID" \
      python3 "$ROOT/scripts/tpa_fetch_osv.py" \
        --osv-out "$OSV_OUT" --meta-out "$META_OUT" \
        --group "$DEP_GROUP" --artifact "$DEP_ARTIFACT" \
        --version "$DEP_VERSION" --cve "$CVE_ID" || true

    if [ -d "$WORK_DIR" ] && command -v rgctl >/dev/null 2>&1; then
      (
        cd "$WORK_DIR"
        mkdir -p .rgctl/osv
        if [ -s "$OSV_OUT" ]; then
          cp "$OSV_OUT" ".rgctl/osv/$(basename "$OSV_OUT")"
          OSV_REL=".rgctl/osv/$(basename "$OSV_OUT")"
          echo "STAGE plan: rgctl vuln triage / deps check / analyze (taint)"
          rgctl -f json vuln triage --osv "$OSV_REL" > "$ANALYSIS_DIR/triage.json" 2>"$ANALYSIS_DIR/triage.err" || true
          rgctl -f json deps check --osv "$OSV_REL" > "$ANALYSIS_DIR/deps.json" 2>"$ANALYSIS_DIR/deps.err" || true
          rgctl -f json vuln analyze --osv "$OSV_REL" --with-cfg --with-taint --strict-reachability \
            > "$ANALYSIS_DIR/analyze.json" 2>"$ANALYSIS_DIR/analyze.err" || \
          rgctl -f json vuln analyze --osv "$OSV_REL" --strict-reachability \
            > "$ANALYSIS_DIR/analyze.json" 2>"$ANALYSIS_DIR/analyze.err" || true
        else
          echo "STAGE plan: no TPA OSV — trying rgctl vuln fetch for landscape"
          rgctl -f json vuln fetch > "$ANALYSIS_DIR/vuln-fetch.json" 2>"$ANALYSIS_DIR/vuln-fetch.err" || true
        fi
        if [ -n "$DEP_ARTIFACT" ]; then
          SYM=$(rgctl -f json find "${DEP_ARTIFACT}*" --type class 2>/dev/null | python3 -c 'import sys,json
try:
  d=json.load(sys.stdin)
  items=d if isinstance(d,list) else (d.get("items") or d.get("results") or [])
  print((items[0].get("name") or items[0].get("symbol") or "") if items else "")
except Exception:
  print("")' || true)
          if [ -n "$SYM" ]; then
            echo "STAGE plan: blast-radius ${SYM}"
            rgctl -f json blast-radius "$SYM" --depth 2 --summary \
              > "$ANALYSIS_DIR/blast.json" 2>"$ANALYSIS_DIR/blast.err" || true
          fi
        fi
      )
    fi
  else
    echo "WARN: missing PROJECT_PATH/GITLAB_URL/PAT — bundle-only plan (no clone/OSV)" >&2
  fi

  # Ensure analysis JSON files are valid objects for the body builder
  for f in analyze triage deps blast; do
    python3 -c 'import json,sys,pathlib; p=pathlib.Path(sys.argv[1]);
t=p.read_text(encoding="utf-8").strip() if p.is_file() else "";
json.dump(json.loads(t) if t.startswith("{") or t.startswith("[") else {}, open(p,"w",encoding="utf-8"))' \
      "$ANALYSIS_DIR/${f}.json" 2>/dev/null || echo '{}' > "$ANALYSIS_DIR/${f}.json"
  done

  PLAN_FILE=$(mktemp)
  python3 "$ROOT/scripts/remiq_plan_issue_body.py" \
    --bundle "$BUNDLE" \
    --meta "$META_OUT" \
    --analyze "$ANALYSIS_DIR/analyze.json" \
    --triage "$ANALYSIS_DIR/triage.json" \
    --deps "$ANALYSIS_DIR/deps.json" \
    --blast "$ANALYSIS_DIR/blast.json" \
    --out "$PLAN_FILE"
  # remiq_plan_issue_body writes PLAN_FILE.meta
  PROJECT_PATH=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]+".meta"))["path"])' "$PLAN_FILE")
  MARKER=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]+".meta"))["marker"])' "$PLAN_FILE")
  MR_IID_PLAN=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]+".meta")).get("mr_iid") or 0)' "$PLAN_FILE")

  CREATE_OUT=$(python3 "$API" issue-create \
    --path "$PROJECT_PATH" \
    --title "fix(lightwell): adapt for failing checks" \
    --description-file "$PLAN_FILE" \
    --labels lightwell-adapt-plan,remiq \
    --marker "$MARKER" 2>&1) || {
      echo "$CREATE_OUT" >&2
      echo "ERROR: issue-create failed" >&2
      rm -f "$PLAN_FILE" "$PLAN_FILE.meta"
      exit 6
    }
  echo "$CREATE_OUT"
  IID=$(printf '%s' "$CREATE_OUT" | python3 -c 'import sys,re; m=re.search(r"\"iid\"\s*:\s*(\d+)", sys.stdin.read()); print(m.group(1) if m else "")')
  ISSUE_URL=$(printf '%s' "$CREATE_OUT" | python3 -c 'import sys,re; m=re.search(r"\"web_url\"\s*:\s*\"([^\"]+)\"", sys.stdin.read()); print(m.group(1) if m else "")')
  rm -f "$PLAN_FILE" "$PLAN_FILE.meta"
  if [ -z "$IID" ]; then
    echo "ERROR: could not parse issue iid from issue-create output" >&2
    exit 6
  fi
  NOTE='## Next step (human gate)

**Deep-look complete — not making a fix yet.** Review the remIQ verdict, taint paths, blast, and communities on **this issue only**.

Comment one of:

- `/approve-plan` — push adapt commits onto the linked Renovate MR (one MR)
- `/tweak-plan <instructions>` — revise the plan, then implement on that same MR

Do **not** approve on the merge request — approval is issue-only.'
  python3 "$API" issue-note --path "$PROJECT_PATH" --issue-iid "$IID" --body "$NOTE" || true

  if [ -n "$PROJECT_PATH" ] && [ "$MR_IID_PLAN" != "0" ] && [ -n "$MR_IID_PLAN" ]; then
    if [ -z "$ISSUE_URL" ]; then
      ISSUE_URL="#${IID}"
    fi
    # Instructional MR comment: approve on the issue, or fix yourself in Dev Spaces.
    MR_LINK_BODY=$(
      ISSUE_IID="$IID" ISSUE_URL="$ISSUE_URL" PROJECT_PATH="$PROJECT_PATH" \
      MR_IID="$MR_IID_PLAN" API="$API" python3 - <<'PY'
import importlib.util, os

api = os.environ.get("API") or "/app/scripts/gitlab_api.py"
factory_url = lambda *a, **k: ""
try:
    spec = importlib.util.spec_from_file_location("gitlab_api", api)
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    factory_url = mod.factory_url
except Exception:
    pass

iid = os.environ["ISSUE_IID"]
issue_url = os.environ["ISSUE_URL"]
path = os.environ["PROJECT_PATH"]
ds = factory_url(path, "")
app = path.strip("/").split("/")[-1] if path else "app"

ds_block = ""
if ds:
    ds_block = f"""
### Option B — Fix it yourself in Dev Spaces

1. Open the pre-warmed workspace: [Open Acme labs in Dev Spaces]({ds})
2. Checkout this MR branch under `/projects/{app}`, edit `src/main` / `src/test` (do **not** edit `pom.xml`), and push back to this MR.
"""
else:
    ds_block = """
### Option B — Fix it yourself in Dev Spaces

Use the **Open in Dev Spaces** control on this MR (or the workspace link in the MR description), checkout this branch, edit `src/main` / `src/test` only (do **not** edit `pom.xml`), and push back here.
"""

print(f"""## Validation failed — choose how to remediate

Automated checks on this Renovate MR are **not green**. remIQ ran a deep-look (TPA advisory when available, reachability / blast / communities) and opened a plan issue.

**Plan issue:** [#{iid} — fix(lightwell): adapt for failing checks]({issue_url})

Do **not** approve or merge from this MR comment thread. Pick one path:

### Option A — Approve the remIQ plan (recommended for the demo)

1. Open the plan issue above and **review** the verdict, taint paths, and OpenSpec tasks.
2. On **that issue** (not here), comment:
   - `/approve-plan` — remIQ implements the plan and pushes adapts onto **this same MR**
   - `/tweak-plan <instructions>` — revise the plan, then implement on this MR
3. Wait for adapt commits + a new pipeline on this MR. `pom.xml` stays Renovate-owned.
{ds_block}
After either path, merge **this one MR** once validation is green.""")
PY
    )
    MR_NOTE_FILE=$(mktemp)
    printf '%s\n' "$MR_LINK_BODY" > "$MR_NOTE_FILE"
    python3 "$API" mr-note --path "$PROJECT_PATH" --mr-iid "$MR_IID_PLAN" --body-file "$MR_NOTE_FILE" || true
    rm -f "$MR_NOTE_FILE"
    echo "STAGE plan: commented remediation choices on MR !${MR_IID_PLAN} → issue #${IID}"
  fi
  echo "STAGE complete: MODE=plan issue !${IID} marker=${MARKER}"
  exit 0
fi

# ---------- MODE=apply|tweak: hydrate bundle from issue, announce, then agent ----------
echo "STAGE hydrate: enrich skinny note-hook bundle from issue description"
BUNDLE="$BUNDLE" ISSUE_IID="$ISSUE_IID" API="$API" python3 - <<'PY'
import json, os, re, subprocess, sys

bundle_path = os.environ["BUNDLE"]
api = os.environ.get("API") or "scripts/gitlab_api.py"
iid = (os.environ.get("ISSUE_IID") or "").strip()
b = json.load(open(bundle_path, encoding="utf-8"))
path = (b.get("project_path") or "").strip()
desc = ""
if path and iid:
    try:
        out = subprocess.check_output(
            [sys.executable, api, "issue-get", "--path", path, "--issue-iid", str(iid)],
            text=True,
        )
        desc = json.loads(out).get("description") or ""
    except Exception as exc:
        print(f"WARN: issue-get failed: {exc}", file=sys.stderr)

# Prefer the Failure bundle JSON embedded by MODE=plan.
embedded = None
if desc:
    m = re.search(
        r"<details><summary>Failure bundle</summary>\s*```json\s*(\{.*?\})\s*```\s*</details>",
        desc,
        re.S,
    )
    if m:
        try:
            embedded = json.loads(m.group(1))
        except Exception as exc:
            print(f"WARN: embedded failure bundle parse failed: {exc}", file=sys.stderr)

if isinstance(embedded, dict):
    # Note-hook stub wins only for issue_iid; keep rich plan fields from embed.
    merged = dict(embedded)
    merged["issue_iid"] = int(iid) if iid.isdigit() else embedded.get("issue_iid")
    if b.get("project_path"):
        merged["project_path"] = b["project_path"]
    b = merged
    print(
        "STAGE hydrate: merged embedded failure bundle "
        f"(test_failures={len(b.get('test_failures') or [])}, mr_iid={b.get('mr_iid')})"
    )
else:
    print("STAGE hydrate: no embedded failure bundle; using note-hook stub")

# Recover Renovate MR from issue text when still missing.
try:
    mr = int(b.get("mr_iid") or 0)
except Exception:
    mr = 0
if not mr and desc:
    m = re.search(r"Merge request:\s*!?(\d+)", desc, re.I)
    if not m:
        m = re.search(r"\*\*Merge request:\*\*\s*!(\d+)", desc)
    if m:
        mr = int(m.group(1))
        b["mr_iid"] = mr
        print(f"STAGE hydrate: recovered mr_iid={mr} from issue description")

open(bundle_path, "w", encoding="utf-8").write(json.dumps(b))
meta = {
    "project_path": (b.get("project_path") or "").strip(),
    "mr_iid": int(b.get("mr_iid") or 0),
}
open(bundle_path + ".meta", "w", encoding="utf-8").write(json.dumps(meta))
PY
PROJECT_PATH=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]+".meta"))["project_path"])' "$BUNDLE")
MR_IID=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]+".meta"))["mr_iid"])' "$BUNDLE")
rm -f "${BUNDLE}.meta"
echo "STAGE announce: project=${PROJECT_PATH} mr=!${MR_IID} issue=#${ISSUE_IID:-}"
START_BODY="## remIQ apply started

\`/approve-plan\` (or tweak) accepted — the adapt-plan agent is **now making the fix** (\`MODE=${MODE}\`).

- Adapting \`src/main\` / \`src/test\` / \`REMEDIATION.md\` only (never \`pom.xml\`)
- Using rgctl knowledge graph (\`rgctl discover . --full\`)
- Pushing commits onto Renovate MR !\`${MR_IID}\` (one MR — no second merge request)
- Will comment again here and on that MR with status when done

Issue: #\`${ISSUE_IID:-unknown}\` · MR: !\`${MR_IID}\`"
if [ -n "$PROJECT_PATH" ] && [ -n "$ISSUE_IID" ]; then
  python3 "$API" issue-note --path "$PROJECT_PATH" --issue-iid "$ISSUE_IID" --body "$START_BODY" || true
fi
if [ -n "$PROJECT_PATH" ] && [ "$MR_IID" != "0" ]; then
  python3 "$API" mr-note --path "$PROJECT_PATH" --mr-iid "$MR_IID" --body "$START_BODY" || true
fi

# Deterministic prep: clone + rgctl before the LLM so apply is not stuck on
# "load skills then idle". Agent then edits the prepared worktree.
WORK_DIR="${HOME}/work"
echo "STAGE prep: clone ${PROJECT_PATH} into ${WORK_DIR}"
GITLAB_URL="${GITLAB_URL:-}"
GITLAB_PAT="${GITLAB_PAT:-${GITLAB_TOKEN:-}}"
if [ -z "$PROJECT_PATH" ] || [ -z "$GITLAB_URL" ] || [ -z "$GITLAB_PAT" ]; then
  echo "ERROR: PROJECT_PATH/GITLAB_URL/GITLAB_PAT required for apply clone" >&2
  exit 7
fi
# Commits from the adapt agent must attribute to this identity (not root/PAT).
export GIT_AUTHOR_NAME="${GIT_AUTHOR_NAME:-remIQ agent}"
export GIT_AUTHOR_EMAIL="${GIT_AUTHOR_EMAIL:-remiq-agent@lightwell.local}"
export GIT_COMMITTER_NAME="${GIT_COMMITTER_NAME:-$GIT_AUTHOR_NAME}"
export GIT_COMMITTER_EMAIL="${GIT_COMMITTER_EMAIL:-$GIT_AUTHOR_EMAIL}"
git config --global user.name "$GIT_AUTHOR_NAME"
git config --global user.email "$GIT_AUTHOR_EMAIL"
echo "STAGE prep: git identity ${GIT_AUTHOR_NAME} <${GIT_AUTHOR_EMAIL}>"
rm -rf "$WORK_DIR"
mkdir -p "$WORK_DIR"
CLONE_URL=$(GITLAB_URL="$GITLAB_URL" GITLAB_PAT="$GITLAB_PAT" PROJECT_PATH="$PROJECT_PATH" python3 - <<'PY'
import os
from urllib.parse import quote, urlparse, urlunparse
base = os.environ["GITLAB_URL"].rstrip("/")
pat = os.environ["GITLAB_PAT"]
path = os.environ["PROJECT_PATH"].strip("/")
parsed = urlparse(base)
netloc = f"oauth2:{quote(pat, safe='')}@{parsed.hostname}"
if parsed.port:
    netloc += f":{parsed.port}"
print(urlunparse((parsed.scheme, netloc, "/" + path + ".git", "", "", "")))
PY
)
GIT_SSL_NO_VERIFY=true git -c http.sslVerify=false clone --depth 50 "$CLONE_URL" "$WORK_DIR"
# Prefer Renovate MR head when known so the agent adapts the bumped tree.
if [ "$MR_IID" != "0" ]; then
  echo "STAGE prep: fetch merge-request/${MR_IID} head"
  (
    cd "$WORK_DIR"
    GIT_SSL_NO_VERIFY=true git -c http.sslVerify=false fetch origin "merge-requests/${MR_IID}/head:mr-${MR_IID}" || true
    git checkout "mr-${MR_IID}" 2>/dev/null || git checkout -B "mr-${MR_IID}" "FETCH_HEAD" 2>/dev/null || true
  )
fi
echo "STAGE prep: rgctl discover . --full"
(
  cd "$WORK_DIR"
  git config --global --add safe.directory "$WORK_DIR" 2>/dev/null || true
  git config --global --add safe.directory '*' 2>/dev/null || true
  if command -v rgctl >/dev/null 2>&1; then
    rgctl discover . --full || echo "WARN: rgctl discover --full failed (continuing)" >&2
    rgctl --version || true
  else
    echo "WARN: rgctl not on PATH" >&2
  fi
)
# Maven local repo + optional Nexus mirror (rhlw artifacts).
mkdir -p /tmp/.m2/repository
if [ -n "${MAVEN_MIRROR_URL:-}" ]; then
  echo "STAGE prep: writing Maven settings mirror ${MAVEN_MIRROR_URL}"
  cat > /tmp/.m2/settings.xml <<EOF
<settings xmlns="http://maven.apache.org/SETTINGS/1.2.0"
          xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance"
          xsi:schemaLocation="http://maven.apache.org/SETTINGS/1.2.0 https://maven.apache.org/xsd/settings-1.2.0.xsd">
  <localRepository>/tmp/.m2/repository</localRepository>
  <mirrors>
    <mirror>
      <id>lightwell-nexus</id>
      <name>Tenant Nexus maven-public</name>
      <url>${MAVEN_MIRROR_URL}</url>
      <mirrorOf>*</mirrorOf>
    </mirror>
  </mirrors>
</settings>
EOF
fi
if command -v java >/dev/null 2>&1 && command -v mvn >/dev/null 2>&1; then
  echo "STAGE prep: java=$(java -version 2>&1 | head -1) mvn=$(mvn -version 2>/dev/null | head -1)"
else
  echo "WARN: java/mvn missing from image PATH" >&2
fi
export ADAPT_WORK_DIR="$WORK_DIR"

echo "STAGE serve: starting opencode serve in ${WORK_DIR} (mode=${MODE})..."
# Serve from the clone so edit permissions (src/main/*, src/test/*) resolve.
ln -sfn /app/opencode.json "${WORK_DIR}/opencode.json"
ln -sfn /app/.opencode "${WORK_DIR}/.opencode"
ln -sfn /app/scripts "${WORK_DIR}/.lightwell-scripts"
(
  cd "$WORK_DIR"
  opencode serve --hostname 127.0.0.1 --port 4096 --print-logs --log-level INFO
) &
SERVE_PID=$!
cleanup() {
  kill "$SERVE_PID" 2>/dev/null || true
}
trap cleanup EXIT

curl_ok() {
  curl -sf --max-time 3 "$@" >/dev/null 2>&1
}
i=0
while [ "$i" -lt 60 ]; do
  if curl_ok "${BASE}/global/health" || curl_ok "${BASE}/" || curl_ok "${BASE}/session"; then
    echo "STAGE serve: ready after ${i}s"
    break
  fi
  i=$((i + 1))
  sleep 1
done

AUTH=""
if [ -n "${OPENCODE_SERVER_USERNAME:-}" ] && [ -n "${OPENCODE_SERVER_PASSWORD:-}" ]; then
  AUTH="-u ${OPENCODE_SERVER_USERNAME}:${OPENCODE_SERVER_PASSWORD}"
fi

echo "STAGE session: creating agent=${AGENT}"
SESSION_JSON=$(curl -sf --max-time 30 $AUTH -X POST "${BASE}/session" \
  -H 'Content-Type: application/json' \
  -d "{\"agent\":\"${AGENT}\"}" || true)
SESSION_ID=$(printf '%s' "$SESSION_JSON" | python3 -c 'import sys,json; d=json.load(sys.stdin); print(d.get("id") or d.get("sessionID") or "")')
if [ -z "$SESSION_ID" ]; then
  echo "ERROR: could not create OpenCode session: $SESSION_JSON" >&2
  exit 3
fi
echo "STAGE session: Session $SESSION_ID"

PROMPT_JSON=$(
  FAILURE_BUNDLE_PATH="$BUNDLE" AGENT_NAME="$AGENT" ADAPT_PLAN_MODE="$MODE" \
  ISSUE_IID="$ISSUE_IID" COMMENT_BODY="$COMMENT_BODY" MR_IID="$MR_IID" \
  PROJECT_PATH="$PROJECT_PATH" ADAPT_WORK_DIR="$WORK_DIR" python3 - <<'PY'
import json, os
bundle = json.load(open(os.environ["FAILURE_BUNDLE_PATH"], encoding="utf-8"))
agent = os.environ.get("AGENT_NAME", "adapt-plan")
mode = os.environ.get("ADAPT_PLAN_MODE", "apply")
issue_iid = os.environ.get("ISSUE_IID", "").strip()
mr_iid = os.environ.get("MR_IID", "0").strip() or "0"
project_path = os.environ.get("PROJECT_PATH", "").strip()
work_dir = os.environ.get("ADAPT_WORK_DIR", "/tmp/work").strip() or "/tmp/work"
comment = os.environ.get("COMMENT_BODY", "")

bundle_txt = json.dumps(bundle, indent=2)
common = (
    "Load skill adapt-plan (optionally remediation-orchestrate / vuln-remediate-dep).\n"
    "Never ask a question. Never edit pom.xml. Do not stop after loading skills.\n"
    f"Working tree is ALREADY cloned at `{work_dir}` and `rgctl discover . --full` was run.\n"
    f"cd {work_dir} immediately. Use `rgctl -f json find|callers|blast-radius` as needed.\n"
    "Use python3 /app/scripts/gitlab_api.py for GitLab I/O "
    "(issue-note / mr-note / issue-get / issue-label). "
    "For notes, write the markdown to a file and pass --body-file (avoid shell backticks).\n"
    "Git identity is already set to `remIQ agent` — do not change user.name/email.\n"
    "ONE MR ONLY: push adapt commits to the current Renovate MR branch "
    f"(renovate_mr_iid={mr_iid}). Do NOT create a second merge request with mr-create.\n"
    "You MUST edit sources under src/main and/or src/test, run `mvn -B verify` "
    "(Java/Maven are on PATH; settings may mirror tenant Nexus via /tmp/.m2/settings.xml), "
    "git add/commit/push to the checked-out MR branch, and post status notes.\n\n"
    f"project_path={project_path} renovate_mr_iid={mr_iid} work_dir={work_dir}\n\n"
    "Failure bundle:\n```json\n" + bundle_txt + "\n```\n"
)

status_done = (
    "On success: git push to the Renovate MR branch (already checked out); "
    f"label issue #{issue_iid} lightwell-adapt-applied; "
    f"issue-note AND mr-note on !{mr_iid} with status: what changed, "
    "`mvn verify` result, and that adapts landed on this same MR.\n"
    "On failure after retries: issue-note + mr-note with findings; do not claim success.\n"
)

if mode == "tweak":
    text = common + (
        f"MODE=tweak. Issue iid=#{issue_iid}. Renovate MR !{mr_iid}.\n"
        f"Human tweak comment:\n```\n{comment}\n```\n"
        "1. Update the issue description (remIQ sections / OpenSpec tasks) per the tweak.\n"
        "2. Implement under src/main, src/test, REMEDIATION.md on the MR branch.\n"
        "3. mvn verify (max 3 failing rounds).\n"
        "4. git commit + git push origin HEAD (same Renovate branch).\n"
        + status_done
    )
else:
    text = common + (
        f"MODE=apply (/approve-plan). Issue iid=#{issue_iid}. Renovate MR !{mr_iid}.\n"
        "1. Read the issue OpenSpec patch plan (do not wait for further approval).\n"
        "2. Implement under src/main, src/test, REMEDIATION.md on the MR branch.\n"
        "3. mvn verify (max 3 failing rounds).\n"
        "4. git commit + git push origin HEAD (same Renovate branch — one MR).\n"
        + status_done
    )

print(json.dumps({"agent": agent, "parts": [{"type": "text", "text": text}]}))
PY
)

echo "STAGE prompt: posting prompt_async mode=${MODE} ($(printf '%s' "$PROMPT_JSON" | wc -c) bytes)"
HTTP=$(curl -sS --max-time 60 $AUTH -o /tmp/prompt.out -w '%{http_code}' -X POST \
  "${BASE}/session/${SESSION_ID}/prompt_async" \
  -H 'Content-Type: application/json' \
  -d "$PROMPT_JSON" || true)
echo "STAGE prompt: prompt_async HTTP $HTTP"
if [ "$HTTP" != "204" ] && [ "$HTTP" != "200" ]; then
  cat /tmp/prompt.out >&2 || true
  exit 4
fi

echo "STAGE agent: waiting for idle (timeout=${TIMEOUT}s)"
START=$(date +%s)
SEEN_BUSY=0
IDLE_STREAK=0
# /session/status often flickers idle between LLM steps. Require a sustained
# idle streak after we have observed busy at least once.
# apply/tweak needs a longer streak than plan (plan does not use this waiter).
if [ "$MODE" = "plan" ]; then
  NEED_IDLE=2
else
  NEED_IDLE=12
fi
while true; do
  NOW=$(date +%s)
  ELAPSED=$((NOW - START))
  if [ "$ELAPSED" -ge "$TIMEOUT" ]; then
    echo "ERROR: adapt-plan timed out after ${TIMEOUT}s" >&2
    exit 5
  fi
  STATUS=$(curl -sf --max-time 10 $AUTH "${BASE}/session/status" || echo '{}')
  BUSY=$(printf '%s' "$STATUS" | SESSION_ID="$SESSION_ID" python3 -c \
    'import os,sys,json
d=json.load(sys.stdin)
sid=os.environ["SESSION_ID"]
s=d.get(sid)
if s is None and isinstance(d, dict):
    sessions=d.get("sessions") if isinstance(d.get("sessions"), dict) else None
    if sessions is not None:
        s=sessions.get(sid)
    elif isinstance(d.get("data"), dict):
        s=d["data"].get(sid)
print("busy" if s else "idle")' \
    2>/dev/null || echo busy)
  if [ "$BUSY" = "busy" ]; then
    if [ "$SEEN_BUSY" -eq 0 ]; then
      echo "STAGE agent: session busy"
    fi
    SEEN_BUSY=1
    IDLE_STREAK=0
  elif [ "$SEEN_BUSY" -eq 1 ]; then
    IDLE_STREAK=$((IDLE_STREAK + 1))
    if [ "$IDLE_STREAK" -eq 1 ] || [ $((IDLE_STREAK % 3)) -eq 0 ]; then
      echo "STAGE agent: idle streak ${IDLE_STREAK}/${NEED_IDLE}"
    fi
    if [ "$IDLE_STREAK" -ge "$NEED_IDLE" ]; then
      # One nudge if the agent idled without leaving a status note / branch work.
      if [ "${NUDGED:-0}" -eq 0 ] && [ "$MODE" != "plan" ]; then
        NUDGED=1
        echo "STAGE agent: idle streak met — checking for progress before finish"
        PROGRESS=$(cd "${ADAPT_WORK_DIR:-/tmp/work}" 2>/dev/null && git status --porcelain 2>/dev/null | head -5 || true)
        if [ -z "$PROGRESS" ]; then
          echo "STAGE agent: no working-tree changes yet — nudging once"
          NUDGE_JSON=$(ISSUE_IID="$ISSUE_IID" MR_IID="$MR_IID" WORK_DIR="${ADAPT_WORK_DIR:-/tmp/work}" python3 - <<'PY'
import json, os
iid=os.environ.get("ISSUE_IID","")
mr=os.environ.get("MR_IID","0")
wd=os.environ.get("WORK_DIR","/tmp/work")
text=(
  f"Continue MODE=apply. You stopped early. cd {wd} now. "
  "Inspect the Exact test failures. "
  "Edit src/main and/or src/test (never pom.xml), run mvn verify, "
  f"commit and push to the Renovate MR !{mr} branch (no second MR), "
  f"then issue-note + mr-note with status. Do not stop until those notes are posted."
)
print(json.dumps({"parts":[{"type":"text","text":text}]}))
PY
)
          curl -sS --max-time 60 $AUTH -o /tmp/nudge.out -w '%{http_code}' -X POST \
            "${BASE}/session/${SESSION_ID}/prompt_async" \
            -H 'Content-Type: application/json' \
            -d "$NUDGE_JSON" || true
          IDLE_STREAK=0
          SEEN_BUSY=0
          sleep 5
          continue
        fi
      fi
      echo "STAGE agent: session idle"
      break
    fi
  elif [ "$ELAPSED" -lt 30 ]; then
    :
  else
    echo "WARN: session never reported busy after ${ELAPSED}s; continuing to wait" >&2
  fi
  sleep 5
done

echo "STAGE complete: adapt-plan mode=${MODE} finished"
exit 0
