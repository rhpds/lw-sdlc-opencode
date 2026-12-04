# Lightwell adapt-plan issue body (remIQ-shaped)

Deterministic `MODE=plan` fills this shape from the failure bundle.
Use the same sections when the agent revises a plan (`MODE=tweak`).

---

## remIQ / Lightwell Adapt Plan

**Trigger:** Lightwell remediated dependency validation failure  
**Repository:** `{project_path}`  
**Merge request:** !{mr_iid}  
**PipelineRun:** `{pipeline_run}`  
**Analysis date:** `{generated_at}`  
**Marker:** `{marker}`

---

## Verdict

| Field | Value |
|---|---|
| Impact | `{impact}` |
| Justification | `{justification}` |
| Failing checks | `{failing_checks}` |
| Exact failing tests | `{failing_test_count}` |

---

## Exact test failures

For each entry in `test_failures[]`:

### `{classname}#{name}` ({type})

```text
{message}

{stacktrace}
```

---

## Affected call sites

Prefer rgctl knowledge-graph evidence after `rgctl discover .`:

```bash
rgctl discover .
rgctl -f json find --type class --name <ClassFromStack>
rgctl -f json callers <symbol>
```

If rgctl is unavailable, list stack frames under `src/main` / `src/test` from the failure above.

| File | Line | Symbol / note |
|---|---|---|
| `{file}` | {line} | `{symbol}` |

---

## OpenSpec patch plan

**Tasks:**

1. … (never edit `pom.xml`)
2. …
3. `mvn verify` green
4. Push adapts onto Renovate MR !{mr_iid} (one MR — no second MR)

Human review gate: this plan is **not applied** until `/approve-plan` or `/tweak-plan …` **on this issue**.

---

## Verification commands

```bash
rgctl discover .                         # index knowledge graph (when available)
mvn -B verify
```

---

## Ready to execute?

Approve **only on this issue** (Renovate MR links here):

- `/approve-plan` — implement on the linked Renovate MR
- `/tweak-plan <instructions>` — revise, then implement on that same MR
