---
name: adapt-plan
description: PR-failure adapt — remIQ-shaped GitLab issue; apply after /approve-plan|/tweak-plan with rgctl
---

# Adapt-plan

Lightwell CI failure → remIQ-shaped plan issue → human gate → apply with
rgctl knowledge graph + OpenSpec-style tasks.

Related skills (vendored from remiq): `remediation-orchestrate`, `cve-impact`,
`openspec-sec-patch`, `vuln-remediate`, `vuln-remediate-dep`.

Issue body shape: `references/issue-template.md` (aligned with
[coolstore-weblogic#3](https://github.com/sshaaf/coolstore-weblogic/issues/3)).

## Commands on the issue (human)

| Comment | Effect |
|---------|--------|
| `/approve-plan` | Implement the current OpenSpec patch plan |
| `/tweak-plan <text>` | Revise the plan from `<text>`, then implement |

## Create issue (MODE=plan)

Runner writes the remIQ-shaped body from the failure bundle (including
`test_failures[]` with message + stacktrace), then:

```bash
python3 /app/scripts/gitlab_api.py issue-create \
  --path "<project_path>" \
  --title "remIQ / Lightwell: adapt plan for failing checks" \
  --description-file /tmp/plan.md \
  --labels lightwell-adapt-plan,remiq \
  --marker "lightwell-adapt:<project>:<mr-iid>:<key>"
```

## On approve (MODE=apply)

Runner posts start notes on the **issue** and the **Renovate MR**, then the
agent implements. When done, agent posts status notes (fix MR URL or findings)
on both again.

```bash
python3 /app/scripts/gitlab_api.py issue-note --path … --issue-iid N --body "…"
python3 /app/scripts/gitlab_api.py mr-note --path … --mr-iid M --body "…"
```

## rgctl

```bash
rgctl discover .
rgctl -f json find --type class --name SwiftMessageParser
rgctl -f json callers '<symbol>'
rgctl update
```

## Marker

```text
lightwell-adapt:<project-path>:<mr-iid>:<pipeline-run-or-sha>
```

## Labels

| Label | Meaning |
|-------|---------|
| `lightwell-adapt-plan` | Plan issue opened/updated |
| `remiq` | remIQ-shaped remediation plan |
| `lightwell-adapt-applied` | Fix MR opened or findings posted after apply/tweak |

## Branch / MR (apply/tweak)

- Branch: `lightwell/adapt-<issue-iid>-<short>`
- MR title: `fix(lightwell): adapt for #<iid>`
- Description must include `Closes #<iid>`
- Prefer `python3 /app/scripts/gitlab_api.py mr-create …` so the
  **Open in Dev Spaces** link is appended when `DEVSPACES_FACTORY_BASE` is set.
