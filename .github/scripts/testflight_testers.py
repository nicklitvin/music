"""Make sure a TestFlight build of the app actually reaches its testers.

TestFlight groups belong to one app: a new app starts with none, so an
uploaded build goes nowhere until someone sets one up. This does that
with the App Store Connect API key the upload already uses, and is safe
to run again:

  1. finds (or creates) an internal beta group for the app, with automatic
     distribution on, so every later build reaches it as soon as Apple has
     processed it;
  2. puts the testers in it: the emails in TESTFLIGHT_TESTERS (comma-
     separated) or, if that's empty, every user on the App Store Connect
     team. Internal testers must be team users either way;
  3. adds the newest processed build to the group, for builds that were
     uploaded before automatic distribution was on.

Env: ASC_KEY_ID, ASC_ISSUER_ID, ASC_KEY_PATH, BUNDLE_ID, TESTFLIGHT_TESTERS
(optional), BETA_GROUP (optional, default "Internal").
"""

import json
import os
import sys
import time
import urllib.error
import urllib.parse
import urllib.request

import jwt

API = "https://api.appstoreconnect.apple.com/v1"


def token():
    with open(os.environ["ASC_KEY_PATH"]) as f:
        key = f.read()
    now = int(time.time())
    return jwt.encode(
        {"iss": os.environ["ASC_ISSUER_ID"], "iat": now, "exp": now + 15 * 60,
         "aud": "appstoreconnect-v1"},
        key, algorithm="ES256", headers={"kid": os.environ["ASC_KEY_ID"], "typ": "JWT"},
    )


TOKEN = None


def call(method, path, params=None, body=None, ok_statuses=()):
    url = API + path
    if params:
        url += "?" + urllib.parse.urlencode(params)
    data = json.dumps(body).encode() if body is not None else None
    req = urllib.request.Request(url, data=data, method=method, headers={
        "Authorization": f"Bearer {TOKEN}", "Content-Type": "application/json"})
    try:
        with urllib.request.urlopen(req) as r:
            raw = r.read()
            return json.loads(raw) if raw else {}
    except urllib.error.HTTPError as e:
        if e.code in ok_statuses:
            return None
        detail = e.read().decode(errors="replace")
        sys.exit(f"::error::App Store Connect {method} {path} failed ({e.code}): {detail}")


def main():
    global TOKEN
    TOKEN = token()
    bundle = os.environ["BUNDLE_ID"]
    group_name = os.environ.get("BETA_GROUP") or "Internal"

    apps = call("GET", "/apps", {"filter[bundleId]": bundle})["data"]
    if not apps:
        sys.exit(f"::error::No app with bundle ID {bundle} in App Store Connect.")
    app_id = apps[0]["id"]

    # 1. The internal group, with automatic distribution.
    groups = call("GET", f"/apps/{app_id}/betaGroups", {"limit": 200})["data"]
    internal = [g for g in groups if g["attributes"].get("isInternalGroup")]
    group = next((g for g in internal if g["attributes"]["name"] == group_name),
                 internal[0] if internal else None)
    if group is None:
        group = call("POST", "/betaGroups", body={"data": {
            "type": "betaGroups",
            "attributes": {"name": group_name, "isInternalGroup": True,
                           "hasAccessToAllBuilds": True},
            "relationships": {"app": {"data": {"type": "apps", "id": app_id}}},
        }})["data"]
        print(f"Created internal group \"{group_name}\"")
    elif not group["attributes"].get("hasAccessToAllBuilds"):
        call("PATCH", f"/betaGroups/{group['id']}", body={"data": {
            "type": "betaGroups", "id": group["id"],
            "attributes": {"hasAccessToAllBuilds": True}}})
        print(f"Turned on automatic distribution for \"{group['attributes']['name']}\"")
    group_id = group["id"]
    print(f"Group: \"{group['attributes']['name']}\"")

    # 2. Testers.
    wanted = [e.strip() for e in os.environ.get("TESTFLIGHT_TESTERS", "").split(",") if e.strip()]
    people = []  # (email, first, last)
    if wanted:
        people = [(e, "", "") for e in wanted]
    else:
        users = call("GET", "/users", {"limit": 200})["data"]
        people = [(u["attributes"]["username"], u["attributes"].get("firstName", ""),
                   u["attributes"].get("lastName", "")) for u in users]
    if not people:
        sys.exit("::error::No testers to add.")

    in_group = {t["attributes"].get("email", "").lower()
                for t in call("GET", f"/betaGroups/{group_id}/betaTesters", {"limit": 200})["data"]}
    for email, first, last in people:
        if email.lower() in in_group:
            print("Tester already in the group")
            continue
        found = call("GET", "/betaTesters", {"filter[email]": email})["data"]
        if found:
            call("POST", f"/betaGroups/{group_id}/relationships/betaTesters",
                 body={"data": [{"type": "betaTesters", "id": found[0]["id"]}]})
        else:
            attrs = {"email": email}
            if first:
                attrs["firstName"] = first
            if last:
                attrs["lastName"] = last
            call("POST", "/betaTesters", body={"data": {
                "type": "betaTesters", "attributes": attrs,
                "relationships": {"betaGroups": {"data": [{"type": "betaGroups", "id": group_id}]}},
            }})
        print("Added a tester to the group")

    # 3. The newest processed build, in case it predates automatic distribution.
    builds = call("GET", "/builds", {"filter[app]": app_id, "filter[processingState]": "VALID",
                                     "sort": "-uploadedDate", "limit": 1})["data"]
    if builds:
        b = builds[0]
        call("POST", f"/betaGroups/{group_id}/relationships/builds",
             body={"data": [{"type": "builds", "id": b["id"]}]}, ok_statuses=(409,))
        print(f"Build {b['attributes']['version']} is available to the group")
    else:
        print("No processed build yet; this run's build reaches the group once Apple has processed it")


if __name__ == "__main__":
    main()
