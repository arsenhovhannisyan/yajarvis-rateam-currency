"""Install/update the rate-am plugin on the YaJarvis speaker and set its settings.

Touches ONLY plugin id "rate-am". Run as root (reads the panel password from yajarvis/secrets):
    sudo -n python3 -I tools/speaker_install.py            # upload dist/rate-am.zip, set settings, enable
    sudo -n python3 -I tools/speaker_install.py --fresh    # DELETE rate-am first (drops leftover saved settings), then install
    sudo -n python3 -I tools/speaker_install.py --status   # only show rate-am status
    sudo -n python3 -I tools/speaker_install.py --check    # run the panel action "check" (tool handler)
    sudo -n python3 -I tools/speaker_install.py --ask "курс доллара"
        # command path via /api/ha/ask (speak=false). ONLY send phrases rate-am handles: anything else
        # falls through to the assistant LLM (openclaw-alfred bridge).
"""
import http.cookiejar
import json
import os
import sys
import time
import urllib.error
import urllib.request

SPEAKER = os.environ.get("YAJ_PANEL", "http://192.0.2.21:8080")
YAJ = "/opt/yajarvis"
PASSWORD_FILE = YAJ + "/secrets/panel-password"
HA_TOKEN_FILE = YAJ + "/secrets/yajarvis-ha-token"
ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
ZIP = os.path.join(ROOT, "dist", "rate-am.zip")
PID = "rate-am"

jar = http.cookiejar.CookieJar()
opener = urllib.request.build_opener(urllib.request.HTTPCookieProcessor(jar))


def api(method, path, body=None, raw=None, ctype="application/json", headers=None, timeout=60):
    data = raw if raw is not None else (None if body is None else json.dumps(body, ensure_ascii=False).encode())
    h = {"X-Jarvis": "1", "Content-Type": ctype, **(headers or {})}
    req = urllib.request.Request(SPEAKER + path, data=data, method=method, headers=h)
    try:
        with opener.open(req, timeout=timeout) as r:
            return r.status, json.loads(r.read() or b"null")
    except urllib.error.HTTPError as e:
        txt = e.read()[:500]
        try:
            return e.code, json.loads(txt)
        except ValueError:
            return e.code, txt.decode("utf-8", "replace")


def read(path):
    with open(path, encoding="utf-8") as f:
        return f.read().strip()


def login():
    st, _ = api("POST", "/api/login", {"password": read(PASSWORD_FILE)})
    if st != 200:
        sys.exit(f"login failed: HTTP {st}")


def mine():
    st, d = api("GET", "/api/plugins")
    if st != 200:
        sys.exit(f"/api/plugins: HTTP {st}")
    for p in d.get("installed", []):
        if p.get("id") == PID:
            return {k: p.get(k) for k in ("id", "version", "enabled", "running", "status", "provides", "permissions")}
    return None


def main():
    args = sys.argv[1:]
    if args[:1] == ["--ask"]:
        phrase = args[1]
        req = urllib.request.Request(SPEAKER + "/api/ha/ask", method="POST",
                                     data=json.dumps({"text": phrase, "speak": False}, ensure_ascii=False).encode(),
                                     headers={"Authorization": "Bearer " + read(HA_TOKEN_FILE),
                                              "Content-Type": "application/json"})
        with urllib.request.urlopen(req, timeout=30) as r:
            print(json.dumps(json.loads(r.read()), ensure_ascii=False))
        return
    login()
    if args[:1] == ["--status"]:
        print(json.dumps(mine(), ensure_ascii=False))
        return
    if args[:1] == ["--check"]:
        st, d = api("POST", f"/api/plugins/{PID}/actions/check", {"step": "", "value": ""})
        print(st, json.dumps(d, ensure_ascii=False))
        return
    if args[:1] == ["--fresh"] and mine():
        st, d = api("DELETE", f"/api/plugins/{PID}")
        print("removed old rate-am:", st, d if st != 200 else "ok")
        if st != 200:
            sys.exit("remove failed")
    with open(ZIP, "rb") as f:
        blob = f.read()
    for attempt in range(6):
        st, d = api("POST", "/api/plugins/upload", raw=blob, ctype="application/zip", timeout=120)
        if st == 200:
            break
        print(f"upload attempt {attempt + 1}: HTTP {st} {str(d)[:200]}")
        time.sleep(10)
    else:
        sys.exit("upload failed")
    print("uploaded:", json.dumps({k: d.get(k) for k in ("ok", "changed", "reboot_from")}),
          (d.get("plugin") or {}).get("version"))
    st, d = api("POST", f"/api/plugins/{PID}/settings", {"default_kind": "наличные"})
    print("settings:", st, d if st != 200 else "ok")
    st, d = api("POST", f"/api/plugins/{PID}/enable", {"on": True})
    print("enable:", st, d if st != 200 else "ok")
    for _ in range(15):
        time.sleep(2)
        m = mine()
        if m and m.get("status") and m["status"] != "Запускается":
            break
    print("status:", json.dumps(m, ensure_ascii=False))


if __name__ == "__main__":
    main()
