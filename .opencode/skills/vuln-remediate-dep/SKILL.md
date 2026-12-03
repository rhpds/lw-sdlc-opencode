---
name: vuln-remediate-dep
description: "Use when the user wants to upgrade a vulnerable dependency, get a version bump recommendation for a CVE fix, check how many files a dependency upgrade would affect, assess blast radius before bumping a dep, or remediate a vulnerability whose fix is a version change with no code changes needed. WHENEVER the user asks which version to upgrade to for a CVE, or wants blast-radius data for a dep upgrade. Examples: what version should we upgrade jackson-databind to, how many files does bumping c3p0 affect, is it safe to upgrade activemq-client now, what is the upgrade path for this advisory. Do not use when the fix requires source code changes, the advisory has no fixed version, or taint analysis is needed."
---

# vuln-remediate-dep

> **Version 0.1.0** · Pattern: Sequential Workflow · Type: Runbooks

Dependency upgrade advisor. For CVEs where the fix is a version bump with no API change — determines the safe upgrade target and measures blast radius before recommending the change.

---

## When to use

Use when `cve-impact` returns `exploitable` or `under_investigation` AND:
- The advisory has a fixed version (`triage output upper.kind: "FIXED"`)
- The fix does not require API-level code changes

For CVEs that require code changes (deserialization, XXE), use `vuln-remediate`. For SQL injection, use `vuln-remediate-sqli`.

---

## Pipeline

Assumes `cve-impact` has already been run and `OSV` is set to the advisory file path.

### Step 1 — Confirm fixed version exists

From triage output, check `packages[].ranges[].upper`:

```json
{ "kind": "FIXED", "version": "2.14.3" }
```

If `kind` is `"OPEN"` (no fixed version yet), report to the user and stop. Do not guess a safe version.

### Step 2 — Identify all affected coordinates

```bash
rgctl -f json deps check --osv $OSV
```

Collect every `matched[].name`, `matched[].version`, `matched[].is_direct`, and `matched[].provenance`. Some advisories affect multiple artifacts in the same group (e.g. `jackson-core` and `jackson-databind` together) — all must be upgraded.

### Step 3 — Measure blast radius per affected dep

For each matched dep, locate its boundary symbol and run:

```bash
rgctl -f json blast-radius <dep_boundary_symbol> --depth 2 --summary
```

If the boundary symbol is not obvious:

```bash
rgctl find "<artifact-name>*" --type class
```

### Step 4 — Report upgrade plan

Output per matched coordinate, ordered by blast-radius score ascending (smallest change surface first):

| Field | Value |
|---|---|
| Coordinate | `groupId:artifactId` |
| Current version | `matched[].version` |
| Safe upgrade target | `ranges[].upper.version` |
| Blast radius score | blast-radius output |
| Affected file count | blast-radius summary |
| Is direct dep | `matched[].is_direct` |
| Provenance | `matched[].provenance` |

For transitive deps (`is_direct: false`), note that a dependency management override is required in the build file.

---

## Gotchas

1. **`blast-radius` needs a symbol, not a dep coordinate.** Use `rgctl find "<artifact-name>*" --type class` to locate the entry class if the boundary symbol is unknown.
2. **Check all matched coordinates.** An advisory may cover multiple artifacts. Upgrading only one may leave another at a vulnerable version.
3. **`is_direct: false` means the dep is transitive.** Upgrading transitive deps requires a dependency management override (e.g. `<dependencyManagement>` in Maven, `resolutions` in Gradle).
4. **Confirm the fixed version is published.** The OSV `FIXED` version is what the advisory states — verify it exists on the registry before recommending it.
5. **`versions_array_not_authoritative: true` in triage output** means the version range may be incomplete. Cross-check with the upstream advisory before recommending a specific target version.
