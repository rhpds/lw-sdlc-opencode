#!/bin/sh
# Ephemeral Agent Sandbox runner for adapt-plan.
#
# Modes (ADAPT_PLAN_MODE):
#   plan   — deterministic GitLab issue+plan (no LLM). Instruct /approve-plan|/tweak-plan.
#   apply  — LLM implements the issue plan and opens a fix MR (after /approve-plan).
#   tweak  — LLM revises from COMMENT_BODY, then implements (/tweak-plan).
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

# ---------- MODE=plan: deterministic issue (no LLM) ----------
if [ "$MODE" = "plan" ]; then
  echo "STAGE plan: writing issue from failure bundle (deterministic)"
  PLAN_FILE=$(mktemp)
  BUNDLE="$BUNDLE" PLAN_FILE="$PLAN_FILE" python3 - <<'PY'
import json, os
b = json.load(open(os.environ["BUNDLE"], encoding="utf-8"))
path = b.get("project_path") or ""
mr = b.get("mr_iid")
run = b.get("pipeline_run") or ""
marker = b.get("marker") or f"lightwell-adapt:{path}:{mr}:{run}"
failing = b.get("failing") or []
fail_lines = "\n".join(
    f"- {x.get('check')}: {x.get('status')}" for x in failing
) or "- (see bundle)"
body = f"""## Failure

- Project: `{path}`
- Merge request: !{mr}
- PipelineRun: `{run}`
- Failing checks:
{fail_lines}

<details><summary>Failure bundle</summary>

```json
{json.dumps(b, indent=2)}
```

</details>

## Proposal

Adapt application source (not `pom.xml`) so the failing checks pass after the
dependency bump. Prefer minimal changes under `src/main/` and `src/test/`, and
document the approach in `REMEDIATION.md`.

## Tasks

- [ ] Inspect failing checks and current source against the bumped dependency
- [ ] Implement the minimal code/test adaptations (never edit `pom.xml`)
- [ ] Run `mvn verify` until green
- [ ] Open a fix MR that `Closes` this issue

<!-- {marker} -->
"""
open(os.environ["PLAN_FILE"], "w", encoding="utf-8").write(body)
print(path)
print(marker)
PY
  # python printed path\nmarker on last two lines — re-read from bundle instead
  PROJECT_PATH=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["project_path"])' "$BUNDLE")
  MARKER=$(python3 -c 'import json,sys; b=json.load(open(sys.argv[1])); print(b.get("marker") or "")' "$BUNDLE")

  CREATE_OUT=$(python3 "$API" issue-create \
    --path "$PROJECT_PATH" \
    --title "fix(lightwell): adapt for failing checks" \
    --description-file "$PLAN_FILE" \
    --labels lightwell-adapt-plan \
    --marker "$MARKER" 2>&1) || {
      echo "$CREATE_OUT" >&2
      echo "ERROR: issue-create failed" >&2
      rm -f "$PLAN_FILE"
      exit 6
    }
  echo "$CREATE_OUT"
  IID=$(printf '%s' "$CREATE_OUT" | python3 -c 'import sys,json; d=json.load(sys.stdin); print(d.get("iid") or d.get("id") or "")' 2>/dev/null || true)
  if [ -z "$IID" ]; then
    # issue-create may print nested JSON; try iid field anywhere
    IID=$(printf '%s' "$CREATE_OUT" | python3 -c 'import sys,re; m=re.search(r"\"iid\"\s*:\s*(\d+)", sys.stdin.read()); print(m.group(1) if m else "")')
  fi
  rm -f "$PLAN_FILE"
  if [ -z "$IID" ]; then
    echo "ERROR: could not parse issue iid from issue-create output" >&2
    exit 6
  fi
  NOTE=$(cat <<EOF
## Next step (human gate)

Comment one of:

- \`/approve-plan\` — implement the Proposal/Tasks as written
- \`/tweak-plan <instructions>\` — revise the plan, then implement

The adapt-plan agent will not change code until one of those comments is posted.
EOF
)
  NOTE_FILE=$(mktemp)
  printf '%s' "$NOTE" > "$NOTE_FILE"
  python3 "$API" issue-note --path "$PROJECT_PATH" --iid "$IID" --body-file "$NOTE_FILE" \
    || python3 "$API" issue-note --path "$PROJECT_PATH" --iid "$IID" --body "$NOTE" \
    || true
  rm -f "$NOTE_FILE"
  echo "STAGE complete: MODE=plan issue !${IID} marker=${MARKER}"
  exit 0
fi

# ---------- MODE=apply|tweak: OpenCode agent ----------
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
mode = os.environ.get("ADAPT_PLAN_MODE", "apply")
issue_iid = os.environ.get("ISSUE_IID", "").strip()
comment = os.environ.get("COMMENT_BODY", "")

bundle_txt = json.dumps(bundle, indent=2)
common = (
    "Load skill adapt-plan. Never ask a question. Never edit pom.xml.\n"
    "Clone with tenant GITLAB_URL host (NOT gitlab.com).\n"
    "Use python3 /app/scripts/gitlab_api.py for GitLab I/O.\n\n"
    "Failure bundle:\n```json\n" + bundle_txt + "\n```\n"
)

if mode == "tweak":
    text = common + (
        f"MODE=tweak. Issue iid=#{issue_iid}.\n"
        f"Human tweak comment:\n```\n{comment}\n```\n"
        "1. Update the issue description (Proposal/Tasks) per the tweak.\n"
        "2. Immediately implement under src/main, src/test, REMEDIATION.md.\n"
        "3. mvn verify (max 3 failing rounds). On green: branch + MR with Closes "
        f"#{issue_iid}; label lightwell-adapt-applied.\n"
        "4. If still red: issue-note findings; do not claim success.\n"
    )
else:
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

echo "STAGE complete: adapt-plan mode=${MODE} finished"
exit 0
