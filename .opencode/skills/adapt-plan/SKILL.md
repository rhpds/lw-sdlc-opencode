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
  --title "fix(lightwell): adapt for failing checks" \
  --description-file /tmp/plan.md \
  --labels lightwell-adapt-plan,remiq \
  --marker "lightwell-adapt:<project>:<mr-iid>:<key>"
```

## After plan (MODE=plan)

Runner creates the issue, then comments on the **Renovate MR** with a link to
that issue. Humans approve **only on the issue**.

## On approve (MODE=apply)

Runner posts start notes on the **issue** and the **Renovate MR**, then the
agent implements on the Renovate branch. When done, agent posts status notes
(what changed / findings) on both again — still one MR.

```bash
python3 /app/scripts/gitlab_api.py issue-note --path … --issue-iid N --body-file …
python3 /app/scripts/gitlab_api.py mr-note --path … --mr-iid M --body-file …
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

## Branch / MR (apply/tweak) — one MR

- Git author/committer: `remIQ agent <remiq-agent@lightwell.local>` (runner sets this; do not override)
- Work on the **existing Renovate MR branch** (already checked out); push there
- Issue title (plan): `fix(lightwell): adapt for failing checks` — no "remIQ" in the title
- Do **not** open a second MR (`mr-create` is for other flows)
- Status notes on the plan issue and the Renovate MR when done
