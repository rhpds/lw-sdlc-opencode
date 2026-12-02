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

# Wait for server
i=0
while [ "$i" -lt 60 ]; do
  if curl -sf "${BASE}/session" >/dev/null 2>&1 || curl -sf "${BASE}/" >/dev/null 2>&1; then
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
SESSION_JSON=$(curl -sf $AUTH -X POST "${BASE}/session" \
  -H 'Content-Type: application/json' \
  -d "{\"agent\":\"${AGENT}\"}" || true)
SESSION_ID=$(printf '%s' "$SESSION_JSON" | python3 -c 'import sys,json; d=json.load(sys.stdin); print(d.get("id") or d.get("sessionID") or "")')
if [ -z "$SESSION_ID" ]; then
  echo "ERROR: could not create OpenCode session: $SESSION_JSON" >&2
  exit 3
fi
echo "STAGE session: Session $SESSION_ID"

PROMPT=$(python3 - <<PY
import json
bundle=json.load(open("${BUNDLE}"))
print("""You are adapt-plan in AUTONOMOUS mode. Do not wait for human approval.

Failure bundle:
```json
""" + json.dumps(bundle, indent=2) + """
```

Execute end-to-end now:
1. Create or update a GitLab issue (idempotent --marker from the bundle) with Proposal + Tasks.
2. Immediately implement the fix (src/main, src/test, REMEDIATION.md only; never pom.xml).
3. Run mvn verify (max 3 failing rounds). On green: branch lightwell/adapt-<iid>-<short>, open MR with Closes #<iid>.
4. Label the issue lightwell-adapt-applied (and lightwell-adapt-plan on create).
5. If still red after 3 rounds: issue-note findings; do not claim a successful fix MR.

Use python3 /app/scripts/gitlab_api.py for all GitLab I/O. Never ask a question.
""")
PY
)

# prompt_async body shape used by existing playbooks
PROMPT_JSON=$(PROMPT_TEXT="$PROMPT" python3 -c 'import json,os; print(json.dumps({"parts":[{"type":"text","text":os.environ["PROMPT_TEXT"]}]}))')

HTTP=$(curl -sS $AUTH -o /tmp/prompt.out -w '%{http_code}' -X POST \
  "${BASE}/session/${SESSION_ID}/prompt_async" \
  -H 'Content-Type: application/json' \
  -d "$PROMPT_JSON" || true)
echo "STAGE prompt: prompt_async HTTP $HTTP"
if [ "$HTTP" != "204" ] && [ "$HTTP" != "200" ]; then
  cat /tmp/prompt.out >&2 || true
  exit 4
fi

# Wait until session idle or timeout
echo "STAGE agent: waiting for idle (timeout=${TIMEOUT}s)"
START=$(date +%s)
while true; do
  NOW=$(date +%s)
  if [ $((NOW - START)) -ge "$TIMEOUT" ]; then
    echo "ERROR: adapt-plan timed out after ${TIMEOUT}s" >&2
    exit 5
  fi
  STATUS=$(curl -sf $AUTH "${BASE}/session/status" || echo '{}')
  BUSY=$(printf '%s' "$STATUS" | python3 -c "import sys,json; d=json.load(sys.stdin); s=d.get('${SESSION_ID}'); print('busy' if s else 'idle')" 2>/dev/null || echo busy)
  # API omits idle sessions from the map
  if [ "$BUSY" = "idle" ]; then
    echo "STAGE agent: session idle"
    break
  fi
  sleep 5
done

echo "STAGE complete: adapt-plan autonomous session finished"
exit 0
