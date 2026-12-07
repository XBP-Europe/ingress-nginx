#!/usr/bin/env python3
"""The parts of an OS/GeoIP refresh (plan §8, §9.5) that build-refresh.sh needs exactly right.

  refresh.py layer DIFF EXCLUDE... < docker-export.tar > layer.tar.gz
      The refresh layer from `docker export` of the refreshed container (stdin) and `docker diff` (the file
      DIFF): every added or changed path (a changed directory: its own entry only), a whiteout for every
      deleted one, nothing under the EXCLUDE paths (apk's lock and log, the build's mount points). Prints the
      DiffID (sha256 of the tar) and the blob digest (sha256 of the gzip) to stderr as "diffid=… digest=…".
  refresh.py image MANIFEST CONFIG LAYER_GZ DIFFID LABELS_JSON CREATED_BY OUTDIR
      The refreshed image: the baseline's MANIFEST and CONFIG with the layer appended, one history entry
      (CREATED_BY), the diff_id, and LABELS_JSON (the refresh labels) added; writes OUTDIR/config.json and
      OUTDIR/manifest.json and prints the manifest's digest.
"""
import gzip
import hashlib
import io
import json
import os
import sys
import tarfile
from datetime import datetime, timezone


def rel(name):
    """a tar member name without a leading ./ or /"""
    if name.startswith("./"):
        name = name[2:]
    return name.lstrip("/").rstrip("/")


def layer(diff_file, excludes):
    added, deleted = set(), set()
    for line in open(diff_file, encoding="utf-8"):
        kind, _, path = line.rstrip("\n").partition(" ")
        if not path or any(path == x or path.startswith(x.rstrip("/") + "/") for x in excludes):
            continue
        (deleted if kind == "D" else added).add(path)
    # a deleted directory's contents are deleted with it: one whiteout for the top
    deleted = {d for d in deleted if not any(d.startswith(o + "/") for o in deleted if o != d)}
    raw = io.BytesIO()
    seen = set()
    with tarfile.open(fileobj=sys.stdin.buffer, mode="r|") as src, \
            tarfile.open(fileobj=raw, mode="w", format=tarfile.PAX_FORMAT) as out:
        for m in src:
            p = "/" + rel(m.name) if rel(m.name) not in ("", ".") else "/"
            if p not in added:
                continue
            if m.islnk() and "/" + rel(m.linkname) not in added:
                raise SystemExit(f"{p}: a hard link to {m.linkname}, which the layer does not have")
            m.name = p.lstrip("/")
            if m.islnk():
                m.linkname = rel(m.linkname)
            out.addfile(m, src.extractfile(m) if m.isfile() else None)
            seen.add(p)
        for d in sorted(deleted):
            parent, base = os.path.split(d)
            w = tarfile.TarInfo((parent.lstrip("/") + "/" if parent != "/" else "") + ".wh." + base)
            w.mode, w.mtime = 0o644, 0
            out.addfile(w, io.BytesIO(b""))
    missing = sorted(added - seen)
    if missing:
        raise SystemExit(f"docker diff names paths the export does not have: {missing[:5]}")
    tar = raw.getvalue()
    gz = io.BytesIO()
    with gzip.GzipFile(fileobj=gz, mode="wb", mtime=0) as g:
        g.write(tar)
    blob = gz.getvalue()
    sys.stdout.buffer.write(blob)
    print(f"diffid=sha256:{hashlib.sha256(tar).hexdigest()} digest=sha256:{hashlib.sha256(blob).hexdigest()} "
          f"size={len(blob)} entries={len(seen) + len(deleted)}", file=sys.stderr)


def image(manifest_f, config_f, layer_f, diffid, labels_json, created_by, outdir):
    manifest = json.load(open(manifest_f))
    config = json.load(open(config_f))
    blob = open(layer_f, "rb").read()
    now = datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
    config["created"] = now
    labels = config.setdefault("config", {}).setdefault("Labels", {}) or {}
    labels.update(json.loads(labels_json))
    config["config"]["Labels"] = labels
    config.setdefault("history", []).append({"created": now, "created_by": created_by})
    config["rootfs"]["diff_ids"].append(diffid)
    cfg = json.dumps(config, separators=(",", ":")).encode()
    open(os.path.join(outdir, "config.json"), "wb").write(cfg)
    layer_type = manifest["layers"][-1]["mediaType"]
    if "gzip" not in layer_type:
        raise SystemExit(f"the baseline's layers are {layer_type}; the refresh layer is gzip")
    manifest["config"] = dict(manifest["config"], digest="sha256:" + hashlib.sha256(cfg).hexdigest(), size=len(cfg))
    manifest["layers"].append({"mediaType": layer_type, "digest": "sha256:" + hashlib.sha256(blob).hexdigest(),
                               "size": len(blob)})
    m = json.dumps(manifest, separators=(",", ":")).encode()
    open(os.path.join(outdir, "manifest.json"), "wb").write(m)
    print("sha256:" + hashlib.sha256(m).hexdigest())


if __name__ == "__main__":
    a = sys.argv[1:]
    if a[:1] == ["layer"] and len(a) >= 2:
        layer(a[1], a[2:])
    elif a[:1] == ["image"] and len(a) == 8:
        image(*a[1:])
    else:
        print(__doc__, file=sys.stderr)
        sys.exit(2)
