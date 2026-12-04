---
name: adapt-plan
description: PR-failure adapt — remIQ-shaped GitLab issue; apply after /approve-plan|/tweak-plan with rgctl
---

# Adapt-plan

Lightwell CI failure → **remIQ deep-look** (TPA OSV + rgctl classify / blast /
taint / communities) → plan issue → human gate → apply (no `pom.xml` edits).

Related skills (vendored from remiq): `remediation-orchestrate`, `cve-impact`,
`openspec-sec-patch`, `vuln-remediate`, `vuln-remediate-dep`, `vuln-wave-planner`.

Issue body shape: `references/issue-template.md` (aligned with
[remediation-orchestrate](https://github.com/sshaaf/remiq/blob/main/remediation-orchestrate/SKILL.md)).

## Commands on the issue (human)

| Comment | Effect |
|---------|--------|
| `/approve-plan` | Implement the current OpenSpec patch plan |
| `/tweak-plan <text>` | Revise the plan from `<text>`, then implement |

## Create issue (MODE=plan) — deep-look

Runner (no code changes):

1. Clone Renovate MR head; `rgctl discover .`
2. Fetch OSV from TPA when credentials exist (`tpa_fetch_osv.py`); hydrate `.rgctl/osv/`
3. Run remIQ analysis: `vuln triage` → `deps check` → `vuln analyze --with-cfg --with-taint` → `blast-radius`; TPA SBOM **affected communities**
4. Write remIQ-shaped issue (verdict, call sites, taint paths, wave plan, communities, exact test failures, OpenSpec tasks that **never** bump the pom)
5. Comment on the Renovate MR with clear next steps: open the plan issue and
   `/approve-plan` **there**, **or** fix yourself in Dev Spaces and push to this MR

```bash
python3 /app/scripts/gitlab_api.py issue-create \
  --path "<project_path>" \
  --title "fix(lightwell): adapt for failing checks" \
  --description-file /tmp/plan.md \
  --labels lightwell-adapt-plan,remiq \
  --marker "lightwell-adapt:<project>:<mr-iid>:<key>"
```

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
