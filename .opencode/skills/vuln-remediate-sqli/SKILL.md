---
name: vuln-remediate-sqli
description: "Use when the user wants to fix a SQL injection vulnerability, find string-concatenated JDBC queries, convert raw Statement usage to PreparedStatement, or remediate a PostgreSQL JDBC advisory such as CVE-2024-1597 or CVE-2022-31197. WHENEVER the user asks about SQLi, JDBC injection, parameterized queries, unsafe SQL construction, or which files use raw Statement. Examples: find all string-concatenated SQL queries, convert our JDBC calls to PreparedStatement, fix the PostgreSQL JDBC injection CVE, which files use raw Statement, audit our SQL query construction. Do not use when the vulnerability is not SQL injection or when the fix is only a version bump with no code changes needed."
---

# vuln-remediate-sqli

> **Version 0.1.0** · Pattern: Sequential Workflow · Type: Runbooks

SQL injection remediation. Kept separate from `vuln-remediate` because detection relies on string-concatenation pattern analysis rather than sink-first taint tracing.

---

## When to use

Use when `cve-impact` returns `exploitable` or `under_investigation` for a SQL injection advisory, or when the user asks to audit JDBC query construction directly without a specific advisory.

Target advisories: CVE-2024-1597 (PostgreSQL JDBC line-comment injection), CVE-2022-31197 (JDBC `ResultSet.refreshRow`).

---

## Pipeline

Assumes `OSV` is set to the advisory file path (see `cve-impact`). If auditing without a specific advisory, skip to Step 2.

### Step 1 — Identify call sites from advisory

```bash
rgctl -f json vuln analyze --osv $OSV --strict-reachability
```

Collect `call_sites[]` from the output.

### Step 2 — Slice each query construction site

For each call site:

```bash
rgctl -f json slice <file> --line <line> --variable <query_variable> --with-alias
```

The variable of interest is the query string passed to `Statement.execute*`, `createQuery`, or a native query annotation. Trace its construction back to its source.

### Step 3 — Find remaining raw Statement usages

```bash
rgctl -f json find "Statement*" --type class --scope <module>
```

Run per module. Cross-reference against the slice results to find usage sites not covered by the advisory's known call sites. Also check for ORM native queries:

```bash
rgctl -f json find "nativeQuery*" --type class --scope <module>
```

### Step 4 — Rank and report

Rank call sites by risk:

| Risk | Pattern |
|---|---|
| High | String concatenation with an external or user-controlled variable reaching the query |
| Medium | String concatenation with an internal variable — trace its source |
| Low | `PreparedStatement` already in use — verify parameter binding is complete |

For each high/medium site, provide the conversion:
1. Replace `Statement.execute*(query)` with a `PreparedStatement` and `setString`/`setInt`/etc.
2. For dynamic table or column names (which cannot be parameterized): implement a strict allowlist of valid identifier strings.

### Step 5 — Verify (after edits)

```bash
rgctl update
rgctl -f json vuln analyze --osv $OSV --strict-reachability
```

Expect `exploitability` to move to `not_exploitable`.

---

## Gotchas

1. **Dynamic table or column names cannot be parameterized.** `PreparedStatement` only parameterizes values, not SQL identifiers. If a query constructs table or column names dynamically, the fix is a strict allowlist — not parameterization.
2. **`find "Statement*"` returns all Statement subclasses.** Filter for `java.sql.Statement` and ORM query builders (`javax.persistence.Query`, Spring `JdbcTemplate`, `JdbcTemplate.queryForList`) separately.
3. **ORM frameworks may still build raw SQL internally.** A `nativeQuery = true` annotation in JPA bypasses the ORM's parameterization. Treat these as raw JDBC.
4. **CVE-2024-1597 is specific to the `preferQueryMode=simple` JDBC connection property.** Confirm the JDBC URL or datasource config before assuming all queries are affected.
5. **After converting to `PreparedStatement`, run `rgctl update` before verifying.** The graph must be refreshed to reflect the changed call patterns.
