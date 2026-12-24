"""Read-only inventory of the App Store Connect account, for diagnosing
TestFlight: every app, and for the Sheet Music ones their builds, beta
groups and testers. Changes nothing. Emails are never printed: each tester
shows as a masked address plus a short sha256 of the lowercased email, so
the owner can check which address it is without it appearing in this
public log.
"""

import hashlib
import sys

sys.path.insert(0, __file__.rsplit("/", 1)[0])
import testflight_testers as t  # noqa: E402  (reuses its API helpers)


def h(email):
    return hashlib.sha256(email.strip().lower().encode()).hexdigest()[:10]


def main():
    t.TOKEN = t.token()
    apps = t.call("GET", "/apps", {"limit": 200})["data"]
    print(f"{len(apps)} apps in the account:")
    for a in apps:
        at = a["attributes"]
        print(f"  {at['name']!r}  bundle={at['bundleId']}  sku={at.get('sku')}  id={a['id']}")
    for a in apps:
        at = a["attributes"]
        if not any(w in (at["name"] + at["bundleId"]).lower() for w in ("sheet", "scroll", "music")):
            continue
        print(f"\n=== {at['name']} ({at['bundleId']}) ===")
        builds = t.call("GET", "/builds", {"filter[app]": a["id"], "sort": "-uploadedDate",
                                           "limit": 50, "include": "preReleaseVersion,buildBetaDetail"})
        inc = {(i["type"], i["id"]): i["attributes"] for i in builds.get("included", [])}
        for b in builds["data"]:
            ba = b["attributes"]
            r = b.get("relationships", {})
            pv = inc.get(("preReleaseVersions", ((r.get("preReleaseVersion") or {}).get("data") or {}).get("id")), {})
            bd = inc.get(("buildBetaDetails", ((r.get("buildBetaDetail") or {}).get("data") or {}).get("id")), {})
            print(f"  build {pv.get('version', '?')} ({ba['version']})  uploaded={ba.get('uploadedDate', '')[:16]}  "
                  f"{ba.get('processingState')}  expired={ba.get('expired')}  "
                  f"internal={bd.get('internalBuildState')}  external={bd.get('externalBuildState')}")
        for g in t.call("GET", f"/apps/{a['id']}/betaGroups", {"limit": 200})["data"]:
            ga = g["attributes"]
            print(f"  group {ga['name']!r} internal={ga.get('isInternalGroup')} "
                  f"auto={ga.get('hasAccessToAllBuilds')} publicLink={ga.get('publicLinkEnabled')}")
            for m in t.call("GET", f"/betaGroups/{g['id']}/betaTesters", {"limit": 200})["data"]:
                ma = m["attributes"]
                e = ma.get("email") or ""
                print(f"    tester {t.mask(e)} sha={h(e)} state={ma.get('state')} invite={ma.get('inviteType')}")
    users = t.call("GET", "/users", {"limit": 200})["data"]
    print("\nTeam users:")
    for u in users:
        e = u["attributes"].get("username") or ""
        print(f"  {t.mask(e)} sha={h(e)} roles={u['attributes'].get('roles')}")


if __name__ == "__main__":
    main()
