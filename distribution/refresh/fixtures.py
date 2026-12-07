#!/usr/bin/env python3
"""Bad refresh candidates for the guard's test suite (plan §9.5): a real refresh with one thing changed.

  fixtures.py CANDIDATE TAG MUTATION [ARG...]      pushes the changed candidate to CANDIDATE's repository as TAG
                                                   and prints its digest

Mutations of the extra layer: add-file PATH CONTENT, replace-file PATH CONTENT, symlink PATH TARGET,
whiteout PATH, opaque DIR, drop PATH, dir-mode PATH OCTAL, db-add-file PACKAGE FILE, world-append LINE,
add-apklog, device PATH, remove-package PACKAGE (its database entry out, its files whited out). Of the config: env KEY=VALUE, entrypoint ARG, label KEY VALUE, history,
refresh-of DIGEST, diffid-mismatch. Of the manifest: extra-layer, base-layer, size-mismatch, foreign, urls.
REGISTRY_PLAIN_HTTP=1: a local test registry. Needs crane and oras.
"""
import gzip
import hashlib
import io
import json
import os
import subprocess
import sys
import tarfile
import tempfile

INSECURE = os.environ.get("REGISTRY_PLAIN_HTTP") == "1"
CRANE = ["crane"] + (["--insecure"] if INSECURE else [])
ORAS_NET = ["--plain-http"] if INSECURE else []


def run(cmd, data=None):
    r = subprocess.run(cmd, input=data, capture_output=True, check=False)
    if r.returncode:
        raise SystemExit(f"{' '.join(cmd)}: {r.stderr.decode()}")
    return r.stdout


def push_blob(repo, data):
    d = "sha256:" + hashlib.sha256(data).hexdigest()
    with tempfile.NamedTemporaryFile() as f:
        f.write(data); f.flush()
        run(["oras", "blob", "push", *ORAS_NET, f"{repo}@{d}", f.name])
    return d


def gz(data):
    b = io.BytesIO()
    with gzip.GzipFile(fileobj=b, mode="wb", mtime=0) as g:
        g.write(data)
    return b.getvalue()


def member(name, kind=tarfile.REGTYPE, data=b"", mode=0o644, link=""):
    m = tarfile.TarInfo(name.lstrip("/"))
    m.type, m.mode, m.size, m.linkname, m.mtime = kind, mode, len(data), link, 0
    return m, data


def main(argv):
    if len(argv) < 4:
        print(__doc__, file=sys.stderr)
        return 2
    cand, tag, mut, args = argv[1], argv[2], argv[3], argv[4:]
    repo = cand.split("@")[0]
    manifest = json.loads(run(CRANE + ["manifest", cand]))
    config = json.loads(run(CRANE + ["config", cand]))
    extra = manifest["layers"][-1]
    raw = gzip.decompress(run(CRANE + ["blob", f"{repo}@{extra['digest']}"]))
    with tarfile.open(fileobj=io.BytesIO(raw)) as t:
        members = [(m, t.extractfile(m).read() if m.isfile() else b"") for m in t]
    names = [m.name for m, _ in members]

    def find(path):
        p = path.lstrip("/")
        return names.index(p) if p in names else None

    layer_changed = True
    if mut == "add-file":
        members.append(member(args[0], data=args[1].encode()))
    elif mut == "replace-file":
        i = find(args[0])
        m, _ = members[i] if i is not None else member(args[0])
        m.size = len(args[1].encode())
        if i is None:
            members.append((m, args[1].encode()))
        else:
            members[i] = (m, args[1].encode())
    elif mut == "symlink":
        i = find(args[0])
        if i is not None:
            del members[i]
        members.append(member(args[0], tarfile.SYMTYPE, mode=0o777, link=args[1]))
    elif mut == "whiteout":
        d, b = os.path.split(args[0])
        members.append(member(os.path.join(d, ".wh." + b)))
    elif mut == "opaque":
        members.append(member(os.path.join(args[0], ".wh..wh..opq")))
    elif mut == "drop":
        i = find(args[0])
        if i is None:
            raise SystemExit(f"{args[0]} is not in the layer")
        del members[i]
    elif mut == "dir-mode":
        i = find(args[0])
        if i is not None:
            members[i][0].mode = int(args[1], 8)
        else:
            members.append(member(args[0], tarfile.DIRTYPE, mode=int(args[1], 8)))
    elif mut in ("db-add-file", "world-append"):
        path = "lib/apk/db/installed" if mut == "db-add-file" else "etc/apk/world"
        i = find(path)
        m, data = members[i]
        text = data.decode()
        if mut == "db-add-file":
            block_start = text.index(f"\nP:{args[0]}\n") + 1
            block_end = text.find("\n\n", block_start)
            block_end = len(text) if block_end < 0 else block_end
            text = text[:block_end] + f"\nF:usr/share\nR:{args[1]}\nZ:Q1" + "A" * 27 + "=" + text[block_end:]
        else:
            text = text.rstrip("\n") + "\n" + args[0] + "\n"
        data = text.encode()
        m.size = len(data)
        members[i] = (m, data)
    elif mut == "remove-package":
        i = find("lib/apk/db/installed")
        m, data = members[i]
        blocks = data.decode().strip("\n").split("\n\n")
        gone = [b for b in blocks if f"\nP:{args[0]}\n" in "\n" + b + "\n"]
        if len(gone) != 1:
            raise SystemExit(f"no database entry for {args[0]}")
        cur, paths = "", []
        for line in gone[0].splitlines():
            if line.startswith("F:"):
                cur = line[2:]
            elif line.startswith("R:"):
                paths.append((cur + "/" if cur else "") + line[2:])
        text = "\n\n".join(b for b in blocks if b is not gone[0]) + "\n\n"
        m.size = len(text.encode())
        members[i] = (m, text.encode())
        for p in paths:
            d, b = os.path.split(p)
            members.append(member(os.path.join(d, ".wh." + b)))
    elif mut == "add-apklog":
        members.append(member("var/log/apk.log", data=b"refresh\n"))
    elif mut == "device":
        members.append(member(args[0], tarfile.CHRTYPE, mode=0o600))
    else:
        layer_changed = False

    if layer_changed:
        out = io.BytesIO()
        with tarfile.open(fileobj=out, mode="w", format=tarfile.PAX_FORMAT) as t:
            for m, data in members:
                t.addfile(m, io.BytesIO(data) if m.isfile() else None)
        tar = out.getvalue()
        blob = gz(tar)
        extra = dict(extra, digest=push_blob(repo, blob), size=len(blob))
        manifest["layers"][-1] = extra
        config["rootfs"]["diff_ids"][-1] = "sha256:" + hashlib.sha256(tar).hexdigest()

    labels = config["config"].setdefault("Labels", {})
    if mut == "env":
        config["config"].setdefault("Env", []).append(args[0])
    elif mut == "entrypoint":
        config["config"]["Entrypoint"] = [args[0]]
    elif mut == "label":
        labels[args[0]] = args[1]
    elif mut == "history":
        config["history"].append(dict(config["history"][-1]))
    elif mut == "refresh-of":
        labels["eu.xbp-europe.refresh-of"] = args[0]
    elif mut == "diffid-mismatch":
        config["rootfs"]["diff_ids"][-1] = "sha256:" + "0" * 64
    elif mut == "extra-layer":
        tar = io.BytesIO()
        with tarfile.open(fileobj=tar, mode="w") as t:
            m, data = member("usr/share/second-layer", data=b"x")
            t.addfile(m, io.BytesIO(data))
        blob = gz(tar.getvalue())
        manifest["layers"].append({"mediaType": extra["mediaType"], "digest": push_blob(repo, blob), "size": len(blob)})
        config["rootfs"]["diff_ids"].append("sha256:" + hashlib.sha256(tar.getvalue()).hexdigest())
    elif mut == "base-layer":
        tar = io.BytesIO()
        with tarfile.open(fileobj=tar, mode="w") as t:
            m, data = member("usr/share/other-base", data=b"x")
            t.addfile(m, io.BytesIO(data))
        blob = gz(tar.getvalue())
        manifest["layers"][0] = dict(manifest["layers"][0], digest=push_blob(repo, blob), size=len(blob))
        config["rootfs"]["diff_ids"][0] = "sha256:" + hashlib.sha256(tar.getvalue()).hexdigest()
    elif mut == "size-mismatch":
        manifest["layers"][-1] = dict(extra, size=extra["size"] + 1)
    elif mut == "foreign":
        manifest["layers"][-1] = dict(extra, mediaType="application/vnd.docker.image.rootfs.foreign.diff.tar.gzip")
    elif mut == "urls":
        manifest["layers"][-1] = dict(extra, urls=["https://example.invalid/layer"])
    elif not layer_changed:
        raise SystemExit(f"unknown mutation {mut}")

    cfg = json.dumps(config, separators=(",", ":")).encode()
    manifest["config"] = dict(manifest["config"], digest=push_blob(repo, cfg), size=len(cfg))
    m = json.dumps(manifest, separators=(",", ":")).encode()
    with tempfile.NamedTemporaryFile(suffix=".json") as f:
        f.write(m); f.flush()
        run(["oras", "manifest", "push", *ORAS_NET, "--media-type", manifest["mediaType"], f"{repo}:{tag}", f.name])
    print("sha256:" + hashlib.sha256(m).hexdigest())
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
