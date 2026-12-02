---
name: adapt-plan
description: Autonomous failure adapt — GitLab issue+plan+fix MR in one Agent Sandbox session; no accept gate
---

# Adapt-plan (autonomous)

One ephemeral Agent Sandbox session per failure. No `lightwell-plan-accepted` wait.

```bash
python3 /app/scripts/gitlab_api.py <subcommand> ...
```

## Create issue (exact flags)

```bash
python3 /app/scripts/gitlab_api.py issue-create \
  --path "<project_path>" \
  --title "fix(lightwell): adapt for failing checks" \
  --description-file /tmp/plan.md \
  --labels lightwell-adapt-plan \
  --marker "lightwell-adapt:<project>:<mr-iid>:<key>"
```

`--project-path` is accepted as an alias for `--path`. There is no `issue-upsert` command — use `issue-create --marker` for idempotency.

## Marker

```text
lightwell-adapt:<project-path>:<mr-iid>:<pipeline-run-or-sha>
```

## Labels (audit only)

| Label | Meaning |
|-------|---------|
| `lightwell-adapt-plan` | Issue opened/updated by adapt-plan |
| `lightwell-adapt-applied` | Fix MR opened or findings posted |

## Branch / MR

- Branch: `lightwell/adapt-<issue-iid>-<short>`
- MR title: `fix(lightwell): adapt for #<iid>`
- Description must include `Closes #<iid>`
