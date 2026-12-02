#!/bin/sh
# Ephemeral Agent Sandbox runner for adapt-plan.
#
# Modes (ADAPT_PLAN_MODE):
#   plan   — create/update GitLab issue with Proposal+Tasks; do NOT implement.
#            Comment how to /approve-plan or /tweak-plan.
#   apply  — implement the issue plan and open a fix MR (after /approve-plan).
#   tweak  — revise the plan from COMMENT_BODY, then implement (/tweak-plan).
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

cd "$ROOT"

echo "STAGE serve: starting opencode serve (mode=${MODE})..."
opencode serve --hostname 127.0.0.1 --port 4096 --print-logs --log-level INFO &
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
  ISSUE_IID="$ISSUE_IID" COMMENT_BODY="$COMMENT_BODY" python3 - <<'PY'
import json, os
bundle = json.load(open(os.environ["FAILURE_BUNDLE_PATH"], encoding="utf-8"))
agent = os.environ.get("AGENT_NAME", "adapt-plan")
mode = os.environ.get("ADAPT_PLAN_MODE", "plan")
issue_iid = os.environ.get("ISSUE_IID", "").strip()
comment = os.environ.get("COMMENT_BODY", "")

bundle_txt = json.dumps(bundle, indent=2)
common = (
    "Load skill adapt-plan. Never ask a question. Never edit pom.xml.\n"
    "Clone with tenant GITLAB_URL host (NOT gitlab.com).\n"
    "Use python3 /app/scripts/gitlab_api.py for GitLab I/O.\n\n"
    "Failure bundle:\n```json\n" + bundle_txt + "\n```\n"
)

if mode == "plan":
    text = common + (
        "MODE=plan (human gate). Do ONLY these GitLab API calls — no git clone, "
        "no mvn, no code edits, no todowrite stall:\n"
        "1. python3 /app/scripts/gitlab_api.py issue-create "
        "--path <project_path from bundle> "
        "--title 'fix(lightwell): adapt for failing checks' "
        "--description-file /tmp/plan.md "
        "--labels lightwell-adapt-plan "
        "--marker <marker from bundle>\n"
        "   Write /tmp/plan.md first with ## Failure, ## Proposal, ## Tasks.\n"
        "2. python3 /app/scripts/gitlab_api.py issue-note ... with instructions:\n"
        "   - Comment `/approve-plan` to implement the plan as written.\n"
        "   - Comment `/tweak-plan <instructions>` to revise then implement.\n"
        "3. STOP immediately after the note. Success = issue exists with the marker.\n"
    )
elif mode == "tweak":
    text = common + (
        f"MODE=tweak. Issue iid=#{issue_iid}.\n"
        f"Human tweak comment:\n```\n{comment}\n```\n"
        "1. Update the issue description (Proposal/Tasks) per the tweak.\n"
        "2. Immediately implement under src/main, src/test, REMEDIATION.md.\n"
        "3. mvn verify (max 3 failing rounds). On green: branch + MR with Closes "
        f"#{issue_iid}; label lightwell-adapt-applied.\n"
        "4. If still red: issue-note findings; do not claim success.\n"
    )
else:  # apply
    text = common + (
        f"MODE=apply (/approve-plan). Issue iid=#{issue_iid}.\n"
        "1. Read the issue Proposal/Tasks (do not wait for further approval).\n"
        "2. Implement under src/main, src/test, REMEDIATION.md.\n"
        "3. mvn verify (max 3 failing rounds). On green: branch + MR with Closes "
        f"#{issue_iid}; label lightwell-adapt-applied.\n"
        "4. If still red: issue-note findings; do not claim success.\n"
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
while true; do
  NOW=$(date +%s)
  if [ $((NOW - START)) -ge "$TIMEOUT" ]; then
    echo "ERROR: adapt-plan timed out after ${TIMEOUT}s" >&2
    exit 5
  fi
  STATUS=$(curl -sf --max-time 10 $AUTH "${BASE}/session/status" || echo '{}')
  BUSY=$(printf '%s' "$STATUS" | SESSION_ID="$SESSION_ID" python3 -c \
    'import os,sys,json; d=json.load(sys.stdin); s=d.get(os.environ["SESSION_ID"]); print("busy" if s else "idle")' \
    2>/dev/null || echo busy)
  if [ "$BUSY" = "idle" ]; then
    echo "STAGE agent: session idle"
    break
  fi
  sleep 5
done

# For plan mode, require that the issue with the bundle marker exists.
if [ "$MODE" = "plan" ]; then
  echo "STAGE verify: checking GitLab issue for plan marker..."
  VERIFY=$(BUNDLE="$BUNDLE" python3 - <<'PY'
import json, os, subprocess, sys, urllib.parse, urllib.request
bundle = json.load(open(os.environ["BUNDLE"], encoding="utf-8"))
marker = bundle.get("marker") or ""
path = bundle.get("project_path") or ""
if not marker or not path:
    print("missing marker/path"); sys.exit(2)
url = (os.environ.get("GITLAB_URL") or "").rstrip("/")
tok = os.environ.get("GITLAB_PAT") or os.environ.get("GITLAB_TOKEN") or ""
if not url or not tok:
    print("missing GITLAB_URL/PAT"); sys.exit(2)
enc = urllib.parse.quote(path, safe="")
req = urllib.request.Request(
    f"{url}/api/v4/projects/{enc}/issues?state=opened&per_page=50&labels=lightwell-adapt-plan",
    headers={"PRIVATE-TOKEN": tok},
)
import ssl
ctx = ssl.create_default_context()
ctx.check_hostname = False
ctx.verify_mode = ssl.CERT_NONE
with urllib.request.urlopen(req, context=ctx, timeout=30) as resp:
    issues = json.loads(resp.read().decode())
for i in issues:
    body = (i.get("description") or "") + "\n" + (i.get("title") or "")
    if marker in body:
        print(str(i.get("iid")))
        sys.exit(0)
print("none")
sys.exit(1)
PY
) || true
  if [ -z "$VERIFY" ] || [ "$VERIFY" = "none" ]; then
    echo "ERROR: MODE=plan finished but no issue with marker from bundle" >&2
    exit 6
  fi
  echo "STAGE verify: issue !${VERIFY} has plan marker"
fi

echo "STAGE complete: adapt-plan mode=${MODE} finished"
exit 0
