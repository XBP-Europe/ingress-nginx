"""Alpine packages, apk's database and image layers, for the refresh guard (plan §9.5).

A filesystem is a dict path -> entry; an entry is a dict with
  type      f (file), d (directory), l (symlink), h (hard link), c, b, p (device, fifo)
  mode      the permission bits, setuid/setgid/sticky included
  uid, gid
  sha256, sha1, size   for files (a hard link: those of its target)
  link      the target of a symlink or hard link
Paths are absolute ("/usr/lib/libz.so.1"); a directory has no trailing slash.
"""
import base64
import hashlib
import io
import os
import subprocess
import tarfile
import tempfile
import zlib

KEEP = {"/lib/apk/db/installed", "/lib/apk/db/scripts.tar.gz", "/lib/apk/db/triggers", "/etc/apk/world"}


class Refused(Exception):
    """A package or layer that does not verify."""


def gzip_members(data):
    """The members of concatenated gzip streams: [(compressed bytes, decompressed bytes)]."""
    parts, pos = [], 0
    while pos < len(data):
        d = zlib.decompressobj(31)
        out = d.decompress(data[pos:]) + d.flush()
        if not d.eof:
            raise Refused("a truncated gzip stream")
        end = len(data) - len(d.unused_data)
        parts.append((data[pos:end], out))
        pos = end
    return parts


def norm(name):
    if name.startswith("./"):
        name = name[2:]
    name = name.lstrip("/").rstrip("/")
    return "/" + name if name not in ("", ".") else "/"


def entry_of(member, content=None):
    t = {tarfile.REGTYPE: "f", tarfile.AREGTYPE: "f", tarfile.DIRTYPE: "d", tarfile.SYMTYPE: "l",
         tarfile.LNKTYPE: "h", tarfile.CHRTYPE: "c", tarfile.BLKTYPE: "b", tarfile.FIFOTYPE: "p"}.get(member.type)
    if t is None:
        raise Refused(f"{member.name}: unsupported tar entry type {member.type!r}")
    e = {"type": t, "mode": member.mode & 0o7777, "uid": member.uid, "gid": member.gid}
    if t in ("l", "h"):
        e["link"] = member.linkname if t == "l" else norm(member.linkname)
    if t == "f":
        e.update(sha256=hashlib.sha256(content).hexdigest(), sha1=hashlib.sha1(content).hexdigest(), size=len(content))
    return e


def tar_entries(stream_bytes, keep=()):
    """[(path, entry, content-or-None)] of a tar; content only for paths in keep."""
    out = []
    with tarfile.open(fileobj=io.BytesIO(stream_bytes + b"\0" * 1024), mode="r:") as t:
        for m in t:
            content = t.extractfile(m).read() if m.isfile() else None
            p = norm(m.name)
            out.append((p, entry_of(m, content), content if p in keep or keep == "all" else None, m))
    return out


def decompress_layer(blob, media_type):
    """The uncompressed tar of a layer blob."""
    if media_type.endswith("tar"):
        return blob
    if "gzip" in media_type:
        return zlib.decompressobj(31).decompress(blob)
    if "zstd" in media_type:
        with tempfile.NamedTemporaryFile() as f:
            f.write(blob); f.flush()
            return subprocess.run(["zstd", "-dc", f.name], check=True, capture_output=True).stdout
    raise Refused(f"layer media type {media_type}")


def apply_layer(fs, contents, tar_bytes, keep=KEEP):
    """Apply a layer (OCI whiteouts) to fs in place; contents[path] = bytes for paths in keep."""
    for p, e, content, m in tar_entries(tar_bytes, keep):
        d, base = os.path.split(p)
        if base == ".wh..wh..opq":
            for q in [q for q in fs if q.startswith(d.rstrip("/") + "/")]:
                del fs[q]
            continue
        if base.startswith(".wh."):
            gone = os.path.join(d, base[4:])
            for q in [q for q in fs if q == gone or q.startswith(gone + "/")]:
                del fs[q]
            continue
        if e["type"] == "h":
            target = fs.get(e["link"])
            if not target or target["type"] != "f":
                raise Refused(f"{p}: a hard link to {e['link']}, which is no file")
            e.update({k: target[k] for k in ("sha256", "sha1", "size")})
        if e["type"] != "d" and fs.get(p, {}).get("type") == "d":
            for q in [q for q in fs if q.startswith(p + "/")]:
                del fs[q]
        fs[p] = e
        if content is not None:
            contents[p] = content
        elif p in contents and e["type"] != "f":
            del contents[p]


class Package:
    """A verified .apk (v2): signature by a pinned key, control and data bound by datahash."""

    def __init__(self, path, keys_dir):
        try:
            self._load(path, keys_dir)
        except Refused:
            raise
        except Exception as e:  # a damaged package: zlib, tar or text errors
            raise Refused(f"{path}: not a readable package ({e})")

    def _load(self, path, keys_dir):
        data = open(path, "rb").read()
        members = gzip_members(data)
        if len(members) != 3:
            raise Refused(f"{path}: {len(members)} gzip streams, a signed v2 package has 3")
        (_, sig_tar), (control_raw, control_tar), (data_raw, data_tar) = members
        sigs = [(p, c) for p, _, c, _ in tar_entries(sig_tar, "all") if os.path.basename(p).startswith(".SIGN.RSA")]
        if len(sigs) != 1:
            raise Refused(f"{path}: {len(sigs)} signatures")
        sig_name, sig = os.path.basename(sigs[0][0]), sigs[0][1]
        algo, key = ("-sha256", sig_name[len(".SIGN.RSA256."):]) if sig_name.startswith(".SIGN.RSA256.") \
            else ("-sha1", sig_name[len(".SIGN.RSA."):])
        keyfile = os.path.join(keys_dir, key)
        if "/" in key or not os.path.isfile(keyfile):
            raise Refused(f"{path}: signed with {key}, not a pinned key of this architecture")
        with tempfile.TemporaryDirectory() as td:
            open(f"{td}/sig", "wb").write(sig)
            open(f"{td}/control", "wb").write(control_raw)
            r = subprocess.run(["openssl", "dgst", algo, "-verify", keyfile, "-signature", f"{td}/sig", f"{td}/control"],
                               capture_output=True, text=True)
        if r.returncode != 0 or "Verified OK" not in r.stdout:
            raise Refused(f"{path}: the signature by {key} does not verify")
        self.key = key
        self.control = {os.path.basename(p): c for p, _, c, _ in tar_entries(control_tar, "all") if c is not None}
        info = {}
        for line in self.control.get(".PKGINFO", b"").decode().splitlines():
            if " = " in line and not line.startswith("#"):
                k, v = line.split(" = ", 1)
                info.setdefault(k, []).append(v)
        self.info = info
        try:
            self.name, self.version, self.arch = info["pkgname"][0], info["pkgver"][0], info["arch"][0]
            datahash = info["datahash"][0]
        except KeyError as k:
            raise Refused(f"{path}: .PKGINFO has no {k}")
        if hashlib.sha256(data_raw).hexdigest() != datahash:
            raise Refused(f"{path}: the data does not match the signed datahash")
        self.scripts = {k: v for k, v in self.control.items() if k.startswith(".") and k not in (".PKGINFO",)}
        self.triggers = info.get("triggers", [""])[0].split()
        self.files = {}
        for p, e, _, m in tar_entries(data_tar):
            if e["type"] == "f":
                want = m.pax_headers.get("APK-TOOLS.checksum.SHA1")
                if want and want != e["sha1"]:
                    raise Refused(f"{path}: {p} does not match its checksum")
            self.files[p] = e

    def key_id(self):
        return f"{self.name}-{self.version}"


def parse_installed(text):
    """apk's /lib/apk/db/installed: name -> {version, arch, entry (the raw text), files {path: Q1 checksum},
    dirs {path: acl}, acls {path: acl}}."""
    pkgs = {}
    for block in text.strip("\n").split("\n\n"):
        if not block.strip():
            continue
        p = {"entry": block, "files": {}, "dirs": {}, "acls": {}}
        cur_dir, last = None, None
        for line in block.splitlines():
            k, _, v = line.partition(":")
            if k == "P":
                p["name"] = v
            elif k == "V":
                p["version"] = v
            elif k == "A":
                p["arch"] = v
            elif k == "F":
                cur_dir = "/" + v
                p["dirs"][cur_dir] = None
                last = None
            elif k == "M" and cur_dir:
                p["dirs"][cur_dir] = v
            elif k == "R":
                last = (cur_dir or "") + "/" + v
                p["files"][last] = None
            elif k == "Z" and last:
                p["files"][last] = v
            elif k == "a" and last:
                p["acls"][last] = v
        if "name" not in p:
            raise Refused("an installed database entry without a name")
        pkgs[p["name"]] = p
    return pkgs


def q1(sha1_hex):
    """apk's checksum notation of a sha1."""
    return "Q1" + base64.b64encode(bytes.fromhex(sha1_hex)).decode()
