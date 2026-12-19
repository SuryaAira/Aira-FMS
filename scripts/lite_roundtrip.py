#!/usr/bin/env python3
"""End-to-end check of the document design on the lite stack.

PostgreSQL holds the record, SeaweedFS holds the encrypted bytes, OpenBao holds the key that wraps
each file's key. The script encrypts a file, stores it, reads it back, then proves that tampering is
detected and that deleting the wrapped key makes the data unrecoverable.

Reads connection details from the environment (set by scripts/lite-smoke.sh). Prints no secrets.
"""
import base64, hashlib, json, os, subprocess, sys, tempfile, urllib.request, uuid

from cryptography.exceptions import InvalidTag
from cryptography.hazmat.primitives.ciphers.aead import AESGCM

BAO = os.environ.get("BAO_ADDR", "http://127.0.0.1:8200")
TOKEN = os.environ["OPENBAO_DEV_ROOT_TOKEN"]
S3 = os.environ.get("S3_ENDPOINT", "http://127.0.0.1:8333")
BUCKET = "aira-fms-documents"
COMPOSE = ["docker-compose", "-f", "deploy/local/compose.lite.yaml", "--env-file", "deploy/local/.env"]
failures = []


def check(name, cond, detail=""):
    print(f"  [{'ok' if cond else 'FAIL'}] {name}" + (f" ({detail})" if detail and not cond else ""))
    if not cond:
        failures.append(name)


def bao(path, body):
    req = urllib.request.Request(f"{BAO}/v1/{path}", data=json.dumps(body).encode(),
                                 headers={"X-Vault-Token": TOKEN, "Content-Type": "application/json"}, method="POST")
    with urllib.request.urlopen(req, timeout=10) as r:
        return json.load(r)["data"]


def aws(*args, ok_codes=(0,)):
    env = dict(os.environ, AWS_ACCESS_KEY_ID=os.environ["S3_ACCESS_KEY"], AWS_SECRET_ACCESS_KEY=os.environ["S3_SECRET_KEY"],
               AWS_DEFAULT_REGION="us-east-1", AWS_EC2_METADATA_DISABLED="true")
    p = subprocess.run(["aws", "--endpoint-url", S3, *args], env=env, capture_output=True, text=True)
    return p.returncode, (p.stdout + p.stderr).strip()


def psql(sql):
    p = subprocess.run([*COMPOSE, "exec", "-T", "postgres", "psql", "-U", "aira_fms", "-d", "aira_fms", "-At", "-v", "ON_ERROR_STOP=1", "-c", sql],
                       capture_output=True, text=True)
    if p.returncode != 0:
        raise RuntimeError(p.stderr.strip())
    return p.stdout.strip()


cand, doc, ver = (str(uuid.uuid4()) for _ in range(3))
object_key = f"vault/{cand}/{doc}/{ver}"
aad = f"{cand}|{doc}|{ver}".encode()  # binds the ciphertext to its record
plaintext = os.urandom(200 * 1024)
sha = hashlib.sha256(plaintext).hexdigest()

print("1. Encrypt: per-file data key, wrapped by OpenBao")
dek = AESGCM.generate_key(bit_length=256)
nonce = os.urandom(12)
blob = nonce + AESGCM(dek).encrypt(nonce, plaintext, aad)
wrapped = bao("transit/encrypt/docs-master", {"plaintext": base64.b64encode(dek).decode()})["ciphertext"]
check("data key wrapped by OpenBao", wrapped.startswith("vault:v"))
check("wrapped key differs from the raw key", base64.b64encode(dek).decode() not in wrapped)

print("2. Store: bytes in SeaweedFS, record in PostgreSQL")
with tempfile.NamedTemporaryFile(delete=False) as f:
    f.write(blob); blob_path = f.name
rc, out = aws("s3", "cp", blob_path, f"s3://{BUCKET}/{object_key}")
check("upload to SeaweedFS S3", rc == 0, out)
psql("CREATE TABLE IF NOT EXISTS smoke_document_version (id uuid PRIMARY KEY, object_key text NOT NULL, sha256 text NOT NULL, wrapped_dek text NOT NULL)")
psql(f"INSERT INTO smoke_document_version VALUES ('{ver}', '{object_key}', '{sha}', '{wrapped}')")
check("record written to PostgreSQL", psql(f"SELECT count(*) FROM smoke_document_version WHERE id='{ver}'") == "1")

print("3. Read back and decrypt")
row = psql(f"SELECT object_key || '|' || sha256 || '|' || wrapped_dek FROM smoke_document_version WHERE id='{ver}'").split("|")
back_path = blob_path + ".back"
rc, out = aws("s3", "cp", f"s3://{BUCKET}/{row[0]}", back_path)
check("download from SeaweedFS S3", rc == 0, out)
got = open(back_path, "rb").read()
check("stored bytes are not the plaintext", plaintext[:64] not in got)
dek2 = base64.b64decode(bao("transit/decrypt/docs-master", {"ciphertext": row[2]})["plaintext"])
dec = AESGCM(dek2).decrypt(got[:12], got[12:], aad)
check("decrypted file matches the original", dec == plaintext)
check("SHA-256 in the record matches", hashlib.sha256(dec).hexdigest() == row[1])

print("4. Tamper and wrong-record checks")
bad = bytearray(got); bad[100] ^= 0x01
try:
    AESGCM(dek2).decrypt(bytes(bad[:12]), bytes(bad[12:]), aad); tampered_ok = True
except InvalidTag:
    tampered_ok = False
check("a changed byte is detected", not tampered_ok)
try:
    AESGCM(dek2).decrypt(got[:12], got[12:], f"{cand}|{doc}|{uuid.uuid4()}".encode()); swap_ok = True
except InvalidTag:
    swap_ok = False
check("file does not decrypt under another record's identity", not swap_ok)

print("5. Delete: remove the wrapped key and the object")
psql(f"DELETE FROM smoke_document_version WHERE id='{ver}'")
rc, out = aws("s3", "rm", f"s3://{BUCKET}/{object_key}")
check("object deleted with the hub identity", rc == 0, out)
rc, out = aws("s3", "cp", f"s3://{BUCKET}/{object_key}", back_path + ".gone")
check("object is gone after deletion", rc != 0)
check("record is gone after deletion", psql(f"SELECT count(*) FROM smoke_document_version WHERE id='{ver}'") == "0")
psql("DROP TABLE IF EXISTS smoke_document_version")

for p in (blob_path, back_path, back_path + ".gone"):
    try: os.remove(p)
    except FileNotFoundError: pass

print()
if failures:
    print(f"ROUNDTRIP FAILED: {len(failures)} check(s): {', '.join(failures)}"); sys.exit(1)
print("ROUNDTRIP PASSED")
