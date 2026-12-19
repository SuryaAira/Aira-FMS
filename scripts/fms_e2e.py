#!/usr/bin/env python3
"""End-to-end check of the FMS service. Mints hub-style actor tokens from the shared secret file (never printed).
Synthetic data only: a tiny fake PDF and the EICAR test string."""
import base64, hashlib, hmac, json, sys, time, urllib.request, urllib.error, uuid

import os
BASE = os.environ.get("FMS_BASE", "http://localhost:9191") + "/api/fms/v1"
SECRET = open(sys.argv[1] if len(sys.argv) > 1 else "deploy/local/.fms-jwt-secret").read().strip().encode()

def b64(b): return base64.urlsafe_b64encode(b).rstrip(b"=")
def token(**claims):
    h = b64(json.dumps({"alg": "HS256", "typ": "JWT"}).encode())
    c = {"iss": "aira-hub", "exp": int(time.time()) + 300, **claims}
    p = b64(json.dumps(c).encode())
    return (h + b"." + p + b"." + b64(hmac.new(SECRET, h + b"." + p, hashlib.sha256).digest())).decode()

def call(method, path, tok, body=None, ctype=None):
    r = urllib.request.Request(BASE + path, data=body, method=method)
    if tok: r.add_header("Authorization", "Bearer " + tok)
    if ctype: r.add_header("Content-Type", ctype)
    try:
        with urllib.request.urlopen(r, timeout=60) as resp: return resp.status, resp.read()
    except urllib.error.HTTPError as e: return e.code, e.read()

def multipart(fields, fname, data):
    bd = uuid.uuid4().hex; out = b""
    for k, v in fields.items(): out += f'--{bd}\r\nContent-Disposition: form-data; name="{k}"\r\n\r\n{v}\r\n'.encode()
    out += f'--{bd}\r\nContent-Disposition: form-data; name="file"; filename="{fname}"\r\nContent-Type: application/octet-stream\r\n\r\n'.encode() + data + f'\r\n--{bd}--\r\n'.encode()
    return out, f"multipart/form-data; boundary={bd}"

ok = True
def check(name, cond, extra=""):
    global ok; ok &= bool(cond); print(("PASS " if cond else "FAIL ") + name + (" " + extra if extra and not cond else ""))

RUN = uuid.uuid4().hex[:8]; CL1 = "CL1-" + RUN; CL2 = "CL2-" + RUN
cand = token(sub="cand-1", actor_type="candidate", candidate_id="C-100", account_id="A-1", client_id=CL1)
cand_noclient = token(sub="cand-1", actor_type="candidate", candidate_id="C-100")
cand2 = token(sub="cand-2", actor_type="candidate", candidate_id="C-200")
rec = token(sub="rec-1", actor_type="staff", account_id="A-1", client_id=CL1, roles=["RECRUITER"])
rec_other = token(sub="rec-9", actor_type="staff", account_id="A-2", client_id=CL2, roles=["RECRUITER"])
acct_user = token(sub="au-1", actor_type="staff", account_id="A-1", client_id=CL1, roles=["ACCOUNT_USER"])
PDF = b"%PDF-1.4\n1 0 obj<<>>endobj\ntrailer<<>>\n%%EOF synthetic test document"

s, _ = call("GET", "/me/vault", None); check("no token -> 401", s == 401)
s, _ = call("GET", "/me/vault", "garbage"); check("bad token -> 401", s == 401)

body, ct = multipart({"docType": "PAN"}, "pan.pdf", PDF)
s, r = call("POST", "/me/documents", cand, body, ct); check("candidate upload", s == 200, f"{s} {r[:200]}")
res = json.loads(r); link = res.get("linkId"); doc = res.get("documentId")
check("upload linked to client", bool(link))

eicar = b"X5O!P%@AP[4\\PZX54(P^)7CC)7}$EICAR-STANDARD-ANTIVIRUS-TEST-FILE!$H+H*"
body, ct = multipart({"docType": "PAN"}, "e.pdf", eicar)
s, r = call("POST", "/me/documents", cand, body, ct); check("malware refused (422)", s == 422 and b"malware" in r, f"{s} {r[:100]}")
body, ct = multipart({"docType": "PAN"}, "x.exe", b"MZ\x90\x00 not a document")
s, _ = call("POST", "/me/documents", cand, body, ct); check("wrong file type refused (415)", s == 415)

s, r = call("GET", "/me/vault", cand); check("vault lists the document", s == 200 and doc in r.decode())
s, r = call("GET", "/me/vault", cand2); check("other candidate sees nothing", s == 200 and json.loads(r) == [])
s, _ = call("GET", "/review-queue", cand); check("candidate cannot open review queue (403)", s == 403)
s, _ = call("GET", "/review-queue", acct_user); check("account user cannot review (403)", s == 403)

s, r = call("GET", "/review-queue", rec); check("recruiter sees pending item", s == 200 and link in r.decode())
s, r = call("GET", "/review-queue", rec_other); check("other client sees nothing", s == 200 and json.loads(r) == [])
s, _ = call("GET", f"/document-links/{link}/view", rec_other); check("out-of-scope view -> 404", s == 404)
s, r = call("GET", f"/document-links/{link}/view", rec); check("recruiter views decrypted document", s == 200 and r == PDF, f"{s}")

s, r = call("POST", f"/document-links/{link}/reject", rec, json.dumps({"reasonCode": "OTHER"}).encode(), "application/json")
check("reject OTHER without comment -> 422", s == 422)
s, r = call("POST", f"/document-links/{link}/approve", rec_other, b"", "application/json"); check("approve out-of-scope -> 404", s == 404)
s, r = call("POST", f"/document-links/{link}/approve", rec, b"", "application/json"); check("approve", s == 200)
s, r = call("POST", f"/document-links/{link}/approve", rec, b"", "application/json"); check("second decision -> 409", s == 409)

# second client: same vault document, separate review
cl2 = token(sub="cand-1", actor_type="candidate", candidate_id="C-100", account_id="A-2", client_id=CL2)
s, r = call("POST", f"/me/documents/{doc}/attach", cl2, b"", "application/json"); check("reuse doc for second client", s == 200, f"{s} {r[:100]}")
link2 = json.loads(r).get("linkId")
s, r = call("GET", "/review-queue", rec_other); check("second client reviews separately", link2 and link2 in r.decode())
s, r = call("POST", f"/document-links/{link2}/reject", rec_other, json.dumps({"reasonCode": "UNREADABLE"}).encode(), "application/json"); check("second client rejects", s == 200)
s, r = call("GET", f"/document-links/{link}/history", rec); h = r.decode()
check("history shows view + approve", s == 200 and "DOCUMENT_VIEWED" in h and "DOCUMENT_APPROVED" in h)
s, r = call("GET", "/review-queue?status=APPROVED", rec); check("first client's approval unaffected by second's rejection", link in r.decode())

print("\nALL PASSED" if ok else "\nSOME FAILED"); sys.exit(0 if ok else 1)
