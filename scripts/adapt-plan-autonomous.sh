#!/bin/sh
# Ephemeral Agent Sandbox runner for adapt-plan.
#
# Modes (ADAPT_PLAN_MODE):
#   plan   — deterministic GitLab issue+plan (no LLM). Instruct /approve-plan|/tweak-plan.
#   apply  — LLM implements the issue plan on the Renovate MR branch (after /approve-plan).
#   tweak  — LLM revises from COMMENT_BODY, then implements on that same MR (/tweak-plan).
#
# Env:
#   FAILURE_BUNDLE_PATH, GITLAB_URL, GITLAB_PAT/GITLAB_TOKEN
#   ADAPT_PLAN_MODE (default plan)
#   ISSUE_IID (required for apply/tweak)
#   COMMENT_BODY (optional; tweak instructions)
#   ADAPT_PLAN_TIMEOUT_SEC (default 1800)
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

# ---------- MODE=plan: deterministic remIQ-shaped issue (no LLM) ----------
if [ "$MODE" = "plan" ]; then
  echo "STAGE plan: writing remIQ-shaped issue from failure bundle (deterministic)"
  PLAN_FILE=$(mktemp)
  BUNDLE="$BUNDLE" PLAN_FILE="$PLAN_FILE" python3 - <<'PY'
import json, os, datetime as dt
b = json.load(open(os.environ["BUNDLE"], encoding="utf-8"))
path = b.get("project_path") or ""
mr = b.get("mr_iid")
run = b.get("pipeline_run") or ""
marker = b.get("marker") or f"lightwell-adapt:{path}:{mr}:{run}"
failing = b.get("failing") or []
results = b.get("results") or {}
test_failures = b.get("test_failures") or []
when = b.get("generated_at") or dt.datetime.utcnow().isoformat() + "Z"
fail_checks = ", ".join(
    f"{x.get('check')} ({x.get('status')})" for x in failing
) or "(see results)"
reg = (results.get("regression") or {}).get("details") or ""
integ = (results.get("integration_tests") or {}).get("details") or ""
justification = reg or integ or "Automated validation is not green after the Lightwell dependency bump."
impact = "behavioral_break" if test_failures or (results.get("regression") or {}).get("status") == "failed" else "validation_failed"

def fmt_failure(tf: dict) -> str:
    cls = tf.get("classname") or "(unknown class)"
    name = tf.get("name") or "(unknown test)"
    kind = tf.get("type") or "failure"
    msg = (tf.get("message") or "").strip() or "(no message)"
    stack = (tf.get("stacktrace") or "").strip() or "(no stacktrace)"
    return (
        f"### `{cls}#{name}` ({kind})\n\n"
        f"```text\n{msg}\n\n{stack}\n```\n"
    )

failures_md = "\n".join(fmt_failure(tf) for tf in test_failures) or (
    "_No surefire/failsafe failure details were attached to the bundle. "
    "Inspect PipelineRun `run-tests` Failsafe logs._\n"
)

# Best-effort call sites from stack frames under src/
sites = []
for tf in test_failures:
    for line in (tf.get("stacktrace") or "").splitlines():
        line = line.strip()
        if ".java:" not in line:
            continue
        if "src/main" not in line and "src/test" not in line and "com.acme" not in line:
            continue
        sites.append(line[:200])
        if len(sites) >= 6:
            break
    if len(sites) >= 6:
        break
if sites:
    sites_md = "| Stack frame |\n|---|\n" + "\n".join(f"| `{s}` |" for s in sites)
else:
    sites_md = (
        "_No first-party frames parsed from the stacktrace. After clone, run "
        "`rgctl discover .` and `rgctl -f json callers <symbol>` to fill this table._"
    )

body = f"""## remIQ / Lightwell Adapt Plan

**Trigger:** Lightwell remediated dependency validation failure
**Repository:** `{path}`
**Merge request:** !{mr}
**PipelineRun:** `{run}`
**Analysis date:** {when}
**Marker:** `{marker}`

---

## Verdict

| Field | Value |
|---|---|
| Impact | `{impact}` |
| Justification | {justification} |
| Failing checks | {fail_checks} |
| Exact failing tests | {len(test_failures)} |

---

## Exact test failures

{failures_md}

---

## Affected call sites

Use the rgctl knowledge graph after clone (`rgctl discover .`) to refine sinks and callers. Seed frames from the failure:

{sites_md}

---

## OpenSpec patch plan

**Tasks:**

1. Inspect the exact failing test(s) above against the bumped dependency (use `rgctl discover .` / `rgctl find` / `rgctl callers` when available).
2. Adapt application code under `src/main/` and tests under `src/test/` only — **never edit `pom.xml`**.
3. Document the approach in `REMEDIATION.md`.
4. Run `mvn verify` until green.
5. Push adapt commits onto Renovate MR !{mr} (one MR — do **not** open a second MR).

Human review gate: this plan is **not applied** until a human comments `/approve-plan` or `/tweak-plan …` **on this issue** (not on the MR).

---

## Verification commands

```bash
rgctl discover .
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
open(os.environ["PLAN_FILE"], "w", encoding="utf-8").write(body)
open(os.environ["PLAN_FILE"] + ".meta", "w", encoding="utf-8").write(
    json.dumps({"path": path, "marker": marker, "mr_iid": mr})
)
PY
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

**Not making a fix yet.** Review the remIQ plan on **this issue only**.

Comment one of:

- `/approve-plan` — push adapt commits onto the linked Renovate MR (one MR)
- `/tweak-plan <instructions>` — revise the plan, then implement on that same MR

Do **not** approve on the merge request — approval is issue-only.'
  python3 "$API" issue-note --path "$PROJECT_PATH" --issue-iid "$IID" --body "$NOTE" || true

  # Link from Renovate MR → plan issue (user finds the plan from the red MR).
  if [ -n "$PROJECT_PATH" ] && [ "$MR_IID_PLAN" != "0" ] && [ -n "$MR_IID_PLAN" ]; then
    if [ -z "$ISSUE_URL" ]; then
      ISSUE_URL="#${IID}"
    fi
    MR_LINK_BODY="## Adapt plan ready for review

Automated validation failed on this MR. remIQ opened a remediation plan:

**→ [Issue #${IID}: fix(lightwell): adapt for failing checks](${ISSUE_URL})**

Please review the plan and approve **on that issue** (comment \`/approve-plan\` or \`/tweak-plan …\` there).

After approval, the remIQ agent will push application/test adapts onto **this same MR** — there will not be a second merge request."
    python3 "$API" mr-note --path "$PROJECT_PATH" --mr-iid "$MR_IID_PLAN" --body "$MR_LINK_BODY" || true
    echo "STAGE plan: linked issue #${IID} from MR !${MR_IID_PLAN}"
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
- Using rgctl knowledge graph (\`rgctl discover .\`)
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
echo "STAGE prep: rgctl discover ."
(
  cd "$WORK_DIR"
  if command -v rgctl >/dev/null 2>&1; then
    rgctl discover . || echo "WARN: rgctl discover failed (continuing)" >&2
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
    f"Working tree is ALREADY cloned at `{work_dir}` and `rgctl discover .` was run.\n"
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
