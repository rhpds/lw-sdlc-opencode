---
name: adapt-plan
description: PR-failure adapt — plan on GitLab issue; apply only after /approve-plan or /tweak-plan
---

# Adapt-plan

## Commands on the issue (human)

| Comment | Effect |
|---------|--------|
| `/approve-plan` | Implement the current Proposal/Tasks |
| `/tweak-plan <text>` | Revise the plan from `<text>`, then implement |

## Create issue (MODE=plan)

```bash
python3 /app/scripts/gitlab_api.py issue-create \
  --path "<project_path>" \
  --title "fix(lightwell): adapt for failing checks" \
  --description-file /tmp/plan.md \
  --labels lightwell-adapt-plan \
  --marker "lightwell-adapt:<project>:<mr-iid>:<key>"
```

Then `issue-note` with the `/approve-plan` and `/tweak-plan` instructions.
`--project-path` is an alias for `--path`.

## Marker

```text
lightwell-adapt:<project-path>:<mr-iid>:<pipeline-run-or-sha>
```

## Labels

| Label | Meaning |
|-------|---------|
| `lightwell-adapt-plan` | Plan issue opened/updated |
| `lightwell-adapt-applied` | Fix MR opened or findings posted after apply/tweak |

## Branch / MR (apply/tweak)

- Branch: `lightwell/adapt-<issue-iid>-<short>`
- MR title: `fix(lightwell): adapt for #<iid>`
- Description must include `Closes #<iid>`
- Prefer `python3 /app/scripts/gitlab_api.py mr-create …` so the
  **Open in Dev Spaces** factory link is appended automatically when
  `DEVSPACES_FACTORY_BASE` is set. If you create the MR another way,
  add:

  ```markdown
  ## Open in Dev Spaces

  [Open this branch in OpenShift Dev Spaces]({FACTORY_BASE}/#{GITLAB_URL}/{project_path}/-/tree/{source_branch})
  ```
