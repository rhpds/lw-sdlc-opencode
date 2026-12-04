#!/usr/bin/env python3
"""Fetch an OSV advisory (+ TPA affected communities) for adapt-plan deep-look.

Best-effort: exits 0 even when TPA has no advisory so the runner can fall back
to rgctl vuln fetch / continue without OSV.

Env (or flags):
  TPA_URL, TPA_CLIENT_ID, TPA_CLIENT_SECRET, KC_TOKEN_URL
  Optional: DEPENDENCY_GROUP, DEPENDENCY_ARTIFACT, DEPENDENCY_VERSION, CVE_ID
  Optional: TPA_APPS (comma list), GITLAB_GROUP

Writes:
  --osv-out PATH          OSV JSON if found
  --meta-out PATH         JSON metadata (cve, source, communities, errors)
"""
from __future__ import annotations

import argparse
import json
import os
import re
import ssl
import sys
import urllib.error
import urllib.parse
import urllib.request


def _ctx() -> ssl.SSLContext:
    ctx = ssl.create_default_context()
    ctx.check_hostname = False
    ctx.verify_mode = ssl.CERT_NONE
    return ctx


def _request(url: str, *, data: bytes | None = None, headers: dict | None = None) -> tuple[int, object]:
    req = urllib.request.Request(url, data=data, headers=headers or {}, method="POST" if data else "GET")
    try:
        with urllib.request.urlopen(req, context=_ctx(), timeout=60) as resp:
            raw = resp.read().decode() or "{}"
            try:
                return resp.status, json.loads(raw)
            except json.JSONDecodeError:
                return resp.status, raw
    except urllib.error.HTTPError as exc:
        body = exc.read().decode() if exc.fp else ""
        try:
            return exc.code, json.loads(body) if body else {}
        except json.JSONDecodeError:
            return exc.code, {"error": body}
    except Exception as exc:  # noqa: BLE001
        return 0, {"error": str(exc)}


def oauth_token(token_url: str, client_id: str, client_secret: str) -> str:
    form = urllib.parse.urlencode(
        {
            "grant_type": "client_credentials",
            "client_id": client_id,
            "client_secret": client_secret,
        }
    ).encode()
    code, body = _request(
        token_url,
        data=form,
        headers={"Content-Type": "application/x-www-form-urlencoded"},
    )
    if code != 200 or not isinstance(body, dict):
        raise RuntimeError(f"OIDC token failed HTTP {code}: {body}")
    token = body.get("access_token") or ""
    if not token:
        raise RuntimeError(f"OIDC token missing access_token: {body}")
    return token


def tpa_get(tpa: str, path: str, token: str) -> tuple[int, object]:
    return _request(
        f"{tpa.rstrip('/')}{path}",
        headers={"Authorization": f"Bearer {token}", "Accept": "application/json"},
    )


def tpa_download(tpa: str, path: str, token: str) -> tuple[int, bytes]:
    req = urllib.request.Request(
        f"{tpa.rstrip('/')}{path}",
        headers={
            "Authorization": f"Bearer {token}",
            "Accept": "application/octet-stream, application/json, */*",
        },
    )
    try:
        with urllib.request.urlopen(req, context=_ctx(), timeout=60) as resp:
            return resp.status, resp.read()
    except urllib.error.HTTPError as exc:
        return exc.code, exc.read() if exc.fp else b""
    except Exception as exc:  # noqa: BLE001
        return 0, str(exc).encode()


def download_osv_document(tpa: str, token: str, item: dict) -> dict | None:
    """List endpoints return metadata only; full OSV is at /advisory/{uuid}/download."""
    uid = item.get("uuid") or ""
    if not uid:
        return None
    code, raw = tpa_download(
        tpa, f"/api/v3/advisory/{urllib.parse.quote(uid, safe='')}/download", token
    )
    if code != 200 or not raw:
        return None
    try:
        doc = json.loads(raw.decode())
    except Exception:  # noqa: BLE001
        return None
    return doc if isinstance(doc, dict) and (doc.get("id") or doc.get("affected")) else None


def cve_from_text(*parts: str) -> str:
    for part in parts:
        if not part:
            continue
        m = re.search(r"CVE-\d{4}-\d+", part, re.I)
        if m:
            return m.group(0).upper()
    return ""


def advisory_score(item: dict, *, group: str, artifact: str, want_cve: str) -> int:
    """Prefer Lightwell RHLW rows that mention our coordinate / requested CVE."""
    title = item.get("title") or item.get("summary") or ""
    ident = item.get("identifier") or ""
    score = 0
    coord = f"{group}:{artifact}" if group and artifact else artifact or group
    if ident.startswith("RHLW-"):
        score += 50
    if coord and coord in title:
        score += 40
    if artifact and artifact in title:
        score += 15
    if group and group in title:
        score += 15
    if want_cve and want_cve in title.upper():
        score += 30
    # Deprioritize generic upstream CVE rows that only matched a short token like "json"
    if ident.startswith("CVE-") and coord and coord not in title:
        score -= 20
    return score


def pick_osv_from_advisory(item: dict) -> dict | None:
    """TPA may store OSV under document/content/osv or return OSV-shaped JSON."""
    if not isinstance(item, dict):
        return None
    for key in ("document", "content", "osv", "advisory"):
        val = item.get(key)
        if isinstance(val, dict) and (val.get("id") or val.get("affected")):
            return val
        if isinstance(val, str) and val.strip().startswith("{"):
            try:
                parsed = json.loads(val)
                if isinstance(parsed, dict) and (parsed.get("id") or parsed.get("affected")):
                    return parsed
            except json.JSONDecodeError:
                pass
    if item.get("schema_version") or (item.get("id") and item.get("affected")):
        return item
    return None


def synthesize_osv(
    *,
    adv_id: str,
    cve: str,
    group: str,
    artifact: str,
    version: str,
    summary: str,
    details: str,
) -> dict:
    name = f"{group}:{artifact}" if group and artifact else artifact or group
    return {
        "schema_version": "1.6.8",
        "id": adv_id or (cve if cve.startswith("CVE-") else f"LIGHTWELL-{artifact or 'dep'}"),
        "aliases": [cve] if cve.startswith("CVE-") else [],
        "summary": summary or f"Lightwell advisory for {name}",
        "details": details or summary or "",
        "affected": [
            {
                "package": {"ecosystem": "Maven", "name": name},
                "versions": [version] if version else [],
                "ranges": [
                    {
                        "type": "ECOSYSTEM",
                        "events": [{"introduced": "0"}] + ([{"fixed": version}] if version else []),
                    }
                ],
            }
        ],
    }


def affected_communities(
    tpa: str,
    token: str,
    *,
    group: str,
    artifact: str,
    apps: list[str],
) -> list[dict]:
    if not group or not artifact or not apps:
        return []
    base_purl = f"pkg:maven/{group}/{artifact}"
    out: list[dict] = []
    for app in apps:
        code, listing = tpa_get(
            tpa,
            f"/api/v2/sbom?q={urllib.parse.quote(app)}&limit=20&sort={urllib.parse.quote('ingested:desc')}",
            token,
        )
        if code != 200 or not isinstance(listing, dict):
            continue
        items = listing.get("items") or []
        named = [i for i in items if i.get("name") == app]
        cdx = [
            i
            for i in named
            if isinstance(i.get("labels"), dict) and i["labels"].get("type") == "cyclonedx"
        ]
        sbom = (cdx or named or [None])[0]
        if not sbom:
            continue
        sbom_id = sbom.get("id") or ""
        code, pkgs = tpa_get(
            tpa,
            f"/api/v3/sbom/{urllib.parse.quote(sbom_id, safe='')}"
            f"/packages?q={urllib.parse.quote(artifact)}&limit=50",
            token,
        )
        if code != 200 or not isinstance(pkgs, dict):
            continue
        hits = []
        for pkg in pkgs.get("items") or []:
            for p in pkg.get("purl") or []:
                purl = p.get("purl") if isinstance(p, dict) else None
                if purl and base_purl in purl:
                    hits.append(purl)
        if hits:
            out.append({"app": app, "sbom_id": sbom_id, "purls": hits[:5]})
    return out


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--osv-out", required=True)
    ap.add_argument("--meta-out", required=True)
    ap.add_argument("--group", default=os.environ.get("DEPENDENCY_GROUP", ""))
    ap.add_argument("--artifact", default=os.environ.get("DEPENDENCY_ARTIFACT", ""))
    ap.add_argument("--version", default=os.environ.get("DEPENDENCY_VERSION", ""))
    ap.add_argument("--cve", default=os.environ.get("CVE_ID", ""))
    ap.add_argument(
        "--apps",
        default=os.environ.get("TPA_APPS", "wire-transfer-svc,benefits-mgmt-app,report-generator-app"),
    )
    args = ap.parse_args()

    meta: dict = {
        "ok": False,
        "source": None,
        "cve_id": args.cve if args.cve.startswith("CVE-") else "",
        "advisory_id": "",
        "osv_path": "",
        "communities": [],
        "errors": [],
    }

    tpa = (os.environ.get("TPA_URL") or "").rstrip("/")
    client_id = os.environ.get("TPA_CLIENT_ID") or "tpa-cli"
    client_secret = os.environ.get("TPA_CLIENT_SECRET") or ""
    token_url = os.environ.get("KC_TOKEN_URL") or ""

    if not tpa or not client_secret or not token_url:
        meta["errors"].append("TPA_URL / TPA_CLIENT_SECRET / KC_TOKEN_URL not set")
        open(args.meta_out, "w", encoding="utf-8").write(json.dumps(meta, indent=2))
        print("WARN: TPA credentials incomplete; skipping OSV fetch", file=sys.stderr)
        return 0

    try:
        token = oauth_token(token_url, client_id, client_secret)
    except Exception as exc:  # noqa: BLE001
        meta["errors"].append(f"oauth: {exc}")
        open(args.meta_out, "w", encoding="utf-8").write(json.dumps(meta, indent=2))
        print(f"WARN: TPA oauth failed: {exc}", file=sys.stderr)
        return 0

    osv_doc = None
    cve = meta["cve_id"]
    # Prefer precise queries; bare artifact ("json") also hits jackson-databind noise.
    queries: list[str] = []
    if args.group and args.artifact:
        queries.append(f"{args.group}:{args.artifact}")
    if args.group:
        queries.append(args.group)
    if cve:
        queries.append(cve)
    if args.artifact and args.artifact not in queries:
        queries.append(args.artifact)

    seen_ids: set[str] = set()
    ranked: list[tuple[int, dict]] = []
    for q in queries:
        code, adv = tpa_get(tpa, f"/api/v3/advisory?q={urllib.parse.quote(q)}&limit=20", token)
        if code != 200 or not isinstance(adv, dict):
            continue
        for item in adv.get("items") or []:
            ident = item.get("identifier") or item.get("uuid") or ""
            if not ident or ident in seen_ids:
                continue
            seen_ids.add(ident)
            ranked.append(
                (
                    advisory_score(
                        item, group=args.group, artifact=args.artifact, want_cve=cve
                    ),
                    item,
                )
            )

    ranked.sort(key=lambda x: x[0], reverse=True)
    for score, item in ranked:
        if score < 10:
            # Too weak (e.g. unrelated CVE hit from short token)
            continue
        title = item.get("title") or ""
        # Prefer CVE named in the Lightwell title over wrongly linked upstream vulns[]
        title_cve = cve_from_text(title)
        if title_cve:
            cve = title_cve
        elif not cve:
            for vul in item.get("vulnerabilities") or []:
                ident = (vul.get("identifier") if isinstance(vul, dict) else "") or ""
                if ident.startswith("CVE-"):
                    cve = ident
                    break

        downloaded = download_osv_document(tpa, token, item)
        if downloaded:
            osv_doc = downloaded
            # Ensure requested / title CVE is visible to rgctl consumers
            aliases = list(osv_doc.get("aliases") or [])
            if cve and cve not in aliases:
                aliases.insert(0, cve)
                osv_doc["aliases"] = aliases
            meta["source"] = "tpa-advisory-download"
            meta["advisory_id"] = osv_doc.get("id") or item.get("identifier") or ""
            meta["match_score"] = score
            break

        embedded = pick_osv_from_advisory(item)
        if embedded:
            osv_doc = embedded
            meta["source"] = "tpa-advisory"
            meta["advisory_id"] = osv_doc.get("id") or item.get("identifier") or ""
            meta["match_score"] = score
            break

        ident = item.get("identifier") or ""
        if ident:
            osv_doc = synthesize_osv(
                adv_id=ident,
                cve=cve or "",
                group=args.group,
                artifact=args.artifact,
                version=args.version,
                summary=title,
                details=item.get("details") or item.get("description") or "",
            )
            meta["source"] = "tpa-advisory-synthesized"
            meta["advisory_id"] = osv_doc["id"]
            meta["match_score"] = score
            break

    if not osv_doc and (args.artifact or args.group or cve):
        q = cve or (f"{args.group}:{args.artifact}" if args.group and args.artifact else args.artifact or args.group)
        code, vulns = tpa_get(
            tpa, f"/api/v3/vulnerability?q={urllib.parse.quote(q)}&limit=20", token
        )
        if code == 200 and isinstance(vulns, dict):
            for item in vulns.get("items") or []:
                ident = item.get("identifier") or ""
                if ident.startswith("CVE-"):
                    cve = ident
                osv_doc = synthesize_osv(
                    adv_id=ident or f"TPA-{args.artifact or 'dep'}",
                    cve=cve or ident,
                    group=args.group,
                    artifact=args.artifact,
                    version=args.version,
                    summary=item.get("title") or "",
                    details=item.get("description") or "",
                )
                meta["source"] = "tpa-vulnerability-synthesized"
                meta["advisory_id"] = osv_doc["id"]
                break

    apps = [a.strip() for a in (args.apps or "").split(",") if a.strip()]
    try:
        meta["communities"] = affected_communities(
            tpa, token, group=args.group, artifact=args.artifact, apps=apps
        )
    except Exception as exc:  # noqa: BLE001
        meta["errors"].append(f"communities: {exc}")

    meta["cve_id"] = cve
    if osv_doc:
        open(args.osv_out, "w", encoding="utf-8").write(json.dumps(osv_doc, indent=2))
        meta["ok"] = True
        meta["osv_path"] = args.osv_out
        print(f"STAGE tpa: wrote OSV from {meta['source']} → {args.osv_out} cve={cve or '-'}")
    else:
        meta["errors"].append("no advisory/vulnerability matched in TPA")
        print("WARN: no OSV from TPA", file=sys.stderr)

    open(args.meta_out, "w", encoding="utf-8").write(json.dumps(meta, indent=2))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
