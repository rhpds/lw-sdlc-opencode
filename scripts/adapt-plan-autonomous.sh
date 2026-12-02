#!/bin/sh
# Autonomous adapt-plan session for an ephemeral Agent Sandbox pod.
# One process per failure — no shared serve queue, no human accept gate.
#
# Env:
#   FAILURE_BUNDLE_PATH  — JSON bundle (required)
#   GITLAB_URL, GITLAB_PAT (or GITLAB_TOKEN)
#   OPENAI_API_KEY / LiteLLM via OPENCODE_CONFIG_CONTENT as usual
#   OPENCODE_BASE_URL    — default http://127.0.0.1:4096
#   ADAPT_PLAN_TIMEOUT_SEC — default 1800
set -eu

BUNDLE="${FAILURE_BUNDLE_PATH:-/workspace/lightwell-failure-bundle.json}"
BASE="${OPENCODE_BASE_URL:-http://127.0.0.1:4096}"
TIMEOUT="${ADAPT_PLAN_TIMEOUT_SEC:-1800}"
AGENT="${ADAPT_PLAN_AGENT:-adapt-plan}"
ROOT="${OPENCODE_APP_ROOT:-/app}"

if [ ! -f "$BUNDLE" ]; then
  echo "ERROR: missing failure bundle at $BUNDLE" >&2
  exit 2
fi

export HOME="${HOME:-/tmp}"
export XDG_DATA_HOME="${XDG_DATA_HOME:-/tmp}"
export XDG_CACHE_HOME="${XDG_CACHE_HOME:-/tmp}"
export XDG_CONFIG_HOME="${XDG_CONFIG_HOME:-/tmp}"

cd "$ROOT"

echo "STAGE serve: starting opencode serve for autonomous adapt-plan..."
opencode serve --hostname 127.0.0.1 --port 4096 --print-logs --log-level INFO &
SERVE_PID=$!
cleanup() {
  kill "$SERVE_PID" 2>/dev/null || true
}
trap cleanup EXIT

# Wait for server (always bound curls — /session has been observed to hang without --max-time)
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

# Build prompt without nested shell heredocs (those break on """ / backticks).
# prompt_async MUST include agent=… (same as playbooks/tasks/opencode-prompt-async.yml);
# session create alone does not keep the loop on adapt-plan.
PROMPT_JSON=$(FAILURE_BUNDLE_PATH="$BUNDLE" AGENT_NAME="$AGENT" python3 - <<'PY'
import json, os
bundle = json.load(open(os.environ["FAILURE_BUNDLE_PATH"], encoding="utf-8"))
agent = os.environ.get("AGENT_NAME", "adapt-plan")
# Use concatenation (not an f-string) so shell ${VAR} examples stay literal.
text = (
    "Load skill adapt-plan and execute it in AUTONOMOUS mode. Do not wait for human approval.\n\n"
    "Failure bundle:\n```json\n"
    + json.dumps(bundle, indent=2)
    + "\n```\n\n"
    "Execute end-to-end now:\n"
    "1. Create or update a GitLab issue (idempotent --marker from the bundle) with Proposal + Tasks.\n"
    "2. Immediately implement the fix (src/main, src/test, REMEDIATION.md only; never pom.xml).\n"
    "3. Run mvn verify (max 3 failing rounds). On green: branch lightwell/adapt-<iid>-<short>, open MR with Closes #<iid>.\n"
    "4. Label the issue lightwell-adapt-applied (and lightwell-adapt-plan on create).\n"
    "5. If still red after 3 rounds: issue-note findings; do not claim a successful fix MR.\n\n"
    "Clone with the tenant GitLab host from env GITLAB_URL (NOT gitlab.com). Example:\n"
    "  HOST=$(python3 -c 'import os,urllib.parse; print(urllib.parse.urlparse(os.environ[\"GITLAB_URL\"]).netloc)')\n"
    "  git clone \"https://oauth2:${GITLAB_PAT}@${HOST}/<project_path>.git\" /tmp/work\n"
    "Prefer gitlab_api.py for all other GitLab I/O. Never ask a question.\n"
)
print(json.dumps({
    "agent": agent,
    "parts": [{"type": "text", "text": text}],
}))
PY
)

echo "STAGE prompt: posting prompt_async ($(printf '%s' "$PROMPT_JSON" | wc -c) bytes)"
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

echo "STAGE complete: adapt-plan autonomous session finished"
exit 0
