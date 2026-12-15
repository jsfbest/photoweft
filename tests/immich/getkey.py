"""Admin-signup + API-key bootstrap for a fresh throwaway Immich stack.

    python3 getkey.py http://127.0.0.1:32400   ->  prints an API key

The tested v2.5.6 and v3 builds require explicit API-key permissions.
Try that shape first, retaining a compatibility fallback for older fixtures.
"""
import json,sys,urllib.request,urllib.error,urllib.parse,uuid
BASE=sys.argv[1]
endpoint=urllib.parse.urlsplit(BASE)
if (endpoint.scheme != "http" or endpoint.hostname not in ("127.0.0.1", "localhost", "::1")
        or endpoint.port is None or not 32400 <= endpoint.port <= 32499
        or endpoint.username or endpoint.password or endpoint.query or endpoint.fragment):
    raise SystemExit("Refusing non-isolated endpoint: use a newly created local test stack on ports 32400-32499")
def req(m,p,b=None,tok=None):
    h={"Content-Type":"application/json"}
    if tok: h["Authorization"]="Bearer "+tok
    r=urllib.request.Request(BASE+"/api/"+p,data=json.dumps(b).encode() if b else None,headers=h,method=m)
    try:
        with urllib.request.urlopen(r,timeout=30) as x: return json.loads(x.read())
    except urllib.error.HTTPError as e: return json.loads(e.read() or b'{}')
req("POST","auth/admin-sign-up",{"email":"admin@immibridge.test","password":"test1234","name":"A"})
t=req("POST","auth/login",{"email":"admin@immibridge.test","password":"test1234"})["accessToken"]
for body in ({"name":"h"+uuid.uuid4().hex[:6],"permissions":["all"]},{"name":"h"+uuid.uuid4().hex[:6]}):
    r=req("POST","api-keys",body,tok=t)
    k=r.get("secret") or (r.get("apiKey") or {}).get("secret")
    if k: print(k); break
