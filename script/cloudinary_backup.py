#!/usr/bin/env python3
"""Copy every Cloudinary asset that isn't already in S3 into the backup bucket.

Each file is GPG-encrypted (same passphrase as the database dumps) and stored as
  files/<resource_type>/<type>/<public_id>__v<version>[.<format>].gpg
Nothing is ever deleted from S3: assets removed from Cloudinary stay in the backup.
A manifest of everything Cloudinary held on the day is written to manifests/.

Env: CLOUDINARY_URL (cloudinary://KEY:SECRET@CLOUD), BACKUP_PASSPHRASE, S3_BUCKET,
     AWS_ACCESS_KEY_ID, AWS_SECRET_ACCESS_KEY, AWS_DEFAULT_REGION
"""
import base64
import json
import os
import subprocess
import sys
import tempfile
import time
import urllib.parse
import urllib.request
from concurrent.futures import ThreadPoolExecutor, as_completed
from datetime import datetime, timezone

import boto3

BUCKET = os.environ["S3_BUCKET"]
PASSPHRASE = os.environ["BACKUP_PASSPHRASE"]
_cu = urllib.parse.urlparse(os.environ["CLOUDINARY_URL"])
API_KEY, API_SECRET, CLOUD = _cu.username, _cu.password, _cu.hostname
PREFIX = "files/"
WORKERS = 6

s3 = boto3.client("s3")


def list_assets():
    url = f"https://api.cloudinary.com/v1_1/{CLOUD}/resources/search"
    auth = base64.b64encode(f"{API_KEY}:{API_SECRET}".encode()).decode()
    assets, cursor = [], None
    while True:
        body = {"max_results": 500}
        if cursor:
            body["next_cursor"] = cursor
        req = urllib.request.Request(
            url,
            data=json.dumps(body).encode(),
            headers={"Authorization": f"Basic {auth}", "Content-Type": "application/json"},
        )
        with urllib.request.urlopen(req, timeout=60) as r:
            data = json.load(r)
        assets.extend(data["resources"])
        cursor = data.get("next_cursor")
        if not cursor:
            return assets


def key_for(a):
    name = f'{a["public_id"]}__v{a["version"]}'
    fmt = a.get("format")
    if fmt and not a["public_id"].lower().endswith("." + fmt.lower()):
        name += "." + fmt
    return f'{PREFIX}{a["resource_type"]}/{a["type"]}/{name}.gpg'


def existing_keys():
    keys = set()
    for page in s3.get_paginator("list_objects_v2").paginate(Bucket=BUCKET, Prefix=PREFIX):
        keys.update(o["Key"] for o in page.get("Contents", []))
    return keys


def encrypt(src, dst):
    subprocess.run(
        ["gpg", "--batch", "--yes", "--pinentry-mode", "loopback", "--passphrase-fd", "0",
         "--symmetric", "--cipher-algo", "AES256", "--output", dst, src],
        input=PASSPHRASE.encode(), check=True, capture_output=True,
    )


def backup_one(a, key):
    """Returns True if the downloaded size matched Cloudinary's recorded size."""
    last = None
    for attempt in range(3):
        try:
            with tempfile.TemporaryDirectory() as tmp:
                plain, enc = os.path.join(tmp, "f"), os.path.join(tmp, "f.gpg")
                req = urllib.request.Request(a["secure_url"], headers={"User-Agent": "hams2-backup"})
                with urllib.request.urlopen(req, timeout=120) as r, open(plain, "wb") as f:
                    while chunk := r.read(1 << 20):
                        f.write(chunk)
                size = os.path.getsize(plain)
                if size == 0:
                    raise RuntimeError("downloaded 0 bytes")
                encrypt(plain, enc)
                s3.upload_file(enc, BUCKET, key)
                return size == a.get("bytes")
        except Exception as e:  # noqa: BLE001 - retry anything, report at the end
            last = e
            time.sleep(2 * (attempt + 1))
    raise last


def write_manifest(assets):
    fields = ("public_id", "resource_type", "type", "format", "version", "bytes",
              "created_at", "secure_url")
    today = datetime.now(timezone.utc).strftime("%Y-%m-%d")
    with tempfile.TemporaryDirectory() as tmp:
        plain, enc = os.path.join(tmp, "m.json"), os.path.join(tmp, "m.json.gpg")
        with open(plain, "w") as f:
            json.dump([{k: a.get(k) for k in fields} | {"s3_key": key_for(a)} for a in assets], f)
        encrypt(plain, enc)
        s3.upload_file(enc, BUCKET, f"manifests/cloudinary-{today}.json.gpg")


def main():
    assets = list_assets()
    have = existing_keys()
    todo = [(a, key_for(a)) for a in assets if key_for(a) not in have]
    print(f"Cloudinary: {len(assets)} assets. Already in S3: {len(assets) - len(todo)}. To copy: {len(todo)}.")

    copied, mismatched, failed = 0, [], []
    with ThreadPoolExecutor(WORKERS) as pool:
        futures = {pool.submit(backup_one, a, k): (a, k) for a, k in todo}
        for fut in as_completed(futures):
            a, k = futures[fut]
            try:
                if not fut.result():
                    mismatched.append(a["public_id"])
                copied += 1
                if copied % 100 == 0:
                    print(f"  {copied}/{len(todo)} copied")
            except Exception as e:  # noqa: BLE001
                failed.append((a["public_id"], repr(e)))

    write_manifest(assets)
    print(f"Done. Copied {copied}, failed {len(failed)}, size mismatches {len(mismatched)}.")
    for pid in mismatched[:20]:
        print(f"  size differs from Cloudinary's record: {pid}")
    for pid, err in failed[:50]:
        print(f"  FAILED {pid}: {err}")
    if failed:
        sys.exit(1)


if __name__ == "__main__":
    main()
