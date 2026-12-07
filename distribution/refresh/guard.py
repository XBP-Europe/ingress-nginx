#!/usr/bin/env python3
"""The refresh guard, steps 2-4 (plan §9.5): proves that a candidate is only an OS/GeoIP refresh of a baseline
build, trusting nothing the candidate says about itself without checking it against something independent:
the baseline (which passed the full build gate), the .apk set verified with Alpine's keys pinned in this
repository, and the GeoIP database the refresh fetched.

  guard.py BASELINE CANDIDATE APK_SET_DIR ARCH GEOIP_SHA256 GEOIP_RELEASE GEOIP_URL > verdict.json

BASELINE and CANDIDATE are platform images (<repository>@sha256:…); APK_SET_DIR holds the .apk files of the set
the candidate's provenance binds (step 1, refresh-guard.sh, checks that binding and the signatures); ARCH is
amd64 or arm64. The verdict (JSON on stdout): pass, manual (only findings a package script or trigger may
explain, or a removed package: published, never auto-followed) or fail, with every finding, the package
changes and the scripts and triggers that ran. Exit 0 pass, 3 manual, 1 fail, 2 usage or an error.
REGISTRY_PLAIN_HTTP=1: a local test registry.
"""
import copy
import fnmatch
import hashlib
import json
import os
import subprocess
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import apk  # noqa: E402

HERE = os.path.dirname(os.path.abspath(__file__))
INSECURE = ["--insecure"] if os.environ.get("REGISTRY_PLAIN_HTTP") == "1" else []
LAYER_TYPES = {"application/vnd.oci.image.layer.v1.tar", "application/vnd.oci.image.layer.v1.tar+gzip",
               "application/vnd.oci.image.layer.v1.tar+zstd", "application/vnd.docker.image.rootfs.diff.tar.gzip"}
GEOIP_DIR = "/etc/ingress-controller/geoip"
GEOIP = GEOIP_DIR + "/GeoLite2-Country.mmdb"
LICENSE = GEOIP_DIR + "/DBIP-LICENSE.txt"
# no entry may touch these, even where a package claims the path
PROTECTED = ["/nginx-ingress-controller", "/dbg", "/wait-shutdown", "/etc/nginx", "/usr/local/nginx",
             "/usr/local/modsecurity", "/etc/nginx/owasp-modsecurity-crs", "/etc/nginx/lua", "/usr/local/lib/lua",
             "/usr/local/share/lua", "/etc/ingress-controller"]
DB_FILES = {"/lib/apk/db/installed", "/lib/apk/db/scripts.tar.gz", "/lib/apk/db/triggers", "/etc/apk/world"}
NEVER_IN_LAYER = {"/lib/apk/db/lock", "/var/log/apk.log"}
# the reviewed rule (plan §9.5): package scripts may append system accounts to these, nothing else
ACCOUNTS = {"/etc/passwd": 7, "/etc/group": 4, "/etc/shadow": 9}
LICENSE_TEMPLATE = (
    'GeoLite2-Country.mmdb in this directory is DB-IP "IP to Country Lite", release {release}\n'
    "({url}, sha256 {sha256}), renamed for the ingress-nginx GeoIP2 integration.\n"
    "IP Geolocation by DB-IP (https://db-ip.com), licensed under the Creative Commons Attribution 4.0\n"
    "International License (https://creativecommons.org/licenses/by/4.0/).\n")


class Guard:
    def __init__(self):
        self.findings = []

    def find(self, step, cls, what, path=None, **extra):
        f = {"step": step, "class": cls, "finding": what}
        if path:
            f["path"] = path
        f.update(extra)
        self.findings.append(f)

    def verdict(self):
        classes = {f["class"] for f in self.findings}
        return "fail" if "fail" in classes else "manual" if "manual" in classes else "pass"


def crane(*args, binary=False):
    r = subprocess.run(["crane", *INSECURE, *args], capture_output=True, check=False)
    if r.returncode != 0:
        raise apk.Refused(f"crane {' '.join(args)}: {r.stderr.decode().strip()}")
    return r.stdout if binary else r.stdout.decode()


def blob(ref, desc):
    """A layer blob, checked against its descriptor's digest and size."""
    data = crane("blob", ref.split("@")[0] + "@" + desc["digest"], binary=True)
    if "sha256:" + hashlib.sha256(data).hexdigest() != desc["digest"] or len(data) != desc.get("size", len(data)):
        raise apk.Refused(f"the blob {desc['digest']} does not match its digest or size")
    return data


def protected(path):
    if path in (GEOIP, LICENSE, GEOIP_DIR):
        return False
    return any(path == p or path.startswith(p + "/") for p in PROTECTED)


def same(a, b, keys=("type", "mode", "uid", "gid", "sha256", "link")):
    return all(a.get(k) == b.get(k) for k in keys)


def step2(g, bm, cm, cref):
    """Layers: the baseline's, digest for digest and in order, plus exactly one; returns (blob, tar, diffid)."""
    bl, cl = bm.get("layers", []), cm.get("layers", [])
    if len(cl) != len(bl) + 1:
        g.find(2, "fail", f"the candidate has {len(cl)} layers, the baseline {len(bl)}: not exactly one more")
        return None
    for i, (b, c) in enumerate(zip(bl, cl)):
        if (b["digest"], b["mediaType"], b.get("size")) != (c["digest"], c["mediaType"], c.get("size")):
            g.find(2, "fail", f"layer {i} differs from the baseline's ({c['digest']} instead of {b['digest']})")
            return None
    extra = cl[-1]
    if extra.get("mediaType") not in LAYER_TYPES:
        g.find(2, "fail", f"the extra layer's media type {extra.get('mediaType')} is not a plain layer")
        return None
    if extra.get("urls"):
        g.find(2, "fail", "the extra layer has urls (a foreign layer)")
        return None
    try:
        data = blob(cref, extra)
        tar = apk.decompress_layer(data, extra["mediaType"])
    except (apk.Refused, OSError, ValueError, subprocess.CalledProcessError) as e:
        g.find(2, "fail", f"the extra layer: {e}")
        return None
    return data, tar, "sha256:" + hashlib.sha256(tar).hexdigest()


def step4(g, bc, cc, baseline_digest, diffid, geoip_sha256, geoip_release):
    """The image config, whole: only created, the refresh labels, one history entry and one diff_id differ."""
    bl = dict((bc.get("config") or {}).get("Labels") or {})
    cl = dict((cc.get("config") or {}).get("Labels") or {})
    allowed = {"eu.xbp-europe.refresh-of": baseline_digest, "org.opencontainers.image.base.digest": baseline_digest,
               "eu.xbp-europe.geoip.sha256": geoip_sha256, "eu.xbp-europe.geoip.release": geoip_release}
    for k in sorted(set(bl) | set(cl)):
        if k in allowed:
            if cl.get(k) != allowed[k]:
                g.find(4, "fail", f"the label {k} is {cl.get(k)!r}, not {allowed[k]!r}")
        elif bl.get(k) != cl.get(k):
            g.find(4, "fail", f"the label {k} changed ({bl.get(k)!r} -> {cl.get(k)!r})")
    bh, ch = bc.get("history", []), cc.get("history", [])
    if len(ch) != len(bh) + 1 or ch[:-1] != bh:
        g.find(4, "fail", f"the history is not the baseline's plus one entry ({len(bh)} -> {len(ch)})")
    else:
        last = ch[-1]
        if set(last) - {"created", "created_by"} or not str(last.get("created_by", "")).startswith(
                f"xbp-europe refresh of {baseline_digest}:"):
            g.find(4, "fail", f"the appended history entry is not the refresh's: {last}")
    br, cr = bc.get("rootfs", {}), cc.get("rootfs", {})
    if cr.get("type") != br.get("type") or cr.get("diff_ids") != br.get("diff_ids", []) + [diffid]:
        g.find(4, "fail", "the diff_ids are not the baseline's plus the extra layer's DiffID")
    rest_b, rest_c = copy.deepcopy(bc), copy.deepcopy(cc)
    for r in (rest_b, rest_c):
        r.pop("created", None); r.pop("history", None); r.pop("rootfs", None)
        (r.get("config") or {}).pop("Labels", None)
    if rest_b != rest_c:
        diff = sorted(k for k in set(rest_b.get("config", {})) | set(rest_c.get("config", {}))
                      if rest_b.get("config", {}).get(k) != rest_c.get("config", {}).get(k))
        g.find(4, "fail", f"the config differs beyond the refresh's own fields: {diff or 'top level'}")


def accounts_rule(g, path, old, new):
    """The reviewed rule: package scripts may append system accounts; True when the change is only that."""
    fields = ACCOUNTS[path]
    o, n = old.decode().splitlines(), new.decode().splitlines()
    if n[:len(o)] != o:
        return False
    for line in n[len(o):]:
        parts = line.split(":")
        if len(parts) != fields:
            return False
        if path == "/etc/shadow":
            if parts[1] not in ("!", "*", "!!"):
                return False
        else:
            ident = int(parts[2]) if parts[2].isdigit() else -1
            if not 100 <= ident <= 999:
                return False
            if path == "/etc/passwd" and parts[6] not in ("/sbin/nologin", "/bin/false", "/usr/sbin/nologin"):
                return False
    return True


def step3(g, bm, bref, layer_tar, set_dir, keys_dir, geoip):
    """The extra layer, file by file, and the whole resulting filesystem."""
    base_fs, base_c = {}, {}
    keep = apk.KEEP | set(ACCOUNTS) | {p + "-" for p in ACCOUNTS}
    for desc in bm["layers"]:
        apk.apply_layer(base_fs, base_c, apk.decompress_layer(blob(bref, desc), desc["mediaType"]), keep)
    if "/lib/apk/db/installed" not in base_c:
        raise apk.Refused("the baseline has no apk database")
    base_db = apk.parse_installed(base_c["/lib/apk/db/installed"].decode())
    entries = apk.tar_entries(layer_tar, "all")
    cand_fs, cand_c = copy.deepcopy(base_fs), dict(base_c)
    apk.apply_layer(cand_fs, cand_c, layer_tar, keep | {GEOIP, LICENSE})
    cand_db = apk.parse_installed(cand_c["/lib/apk/db/installed"].decode()) if "/lib/apk/db/installed" in cand_c else base_db

    upgraded = {n: (base_db[n]["version"], cand_db[n]["version"]) for n in cand_db
                if n in base_db and cand_db[n]["version"] != base_db[n]["version"]}
    added = {n: cand_db[n]["version"] for n in cand_db if n not in base_db}
    removed = {n: base_db[n]["version"] for n in base_db if n not in cand_db}
    for n, v in removed.items():
        g.find(3, "manual", f"the package {n} {v} is removed (a refresh normally removes nothing)")

    # the .apk set: exactly one verified package per upgraded or added one, nothing else
    pkgs = {}
    files = sorted(f for f in os.listdir(set_dir) if f.endswith(".apk"))
    for f in files:
        try:
            p = apk.Package(os.path.join(set_dir, f), keys_dir)
        except apk.Refused as e:
            g.find(3, "fail", f"package payload: {e}")
            continue
        if p.name in pkgs:
            g.find(3, "fail", f"package payload: two .apk files for {p.name}")
        pkgs[p.name] = p
    want = {**{n: v[1] for n, v in upgraded.items()}, **added}
    for n, v in want.items():
        p = pkgs.get(n)
        if not p:
            g.find(3, "fail", f"package payload: the .apk set has no {n} {v}")
        elif p.version != v or p.arch not in (cand_db[n].get("arch"), "noarch"):
            g.find(3, "fail", f"package payload: the set has {n} {p.version} ({p.arch}), the database {v} ({cand_db[n].get('arch')})")
    for n in sorted(set(pkgs) - set(want)):
        g.find(3, "fail", f"package payload: the .apk set has {n} {pkgs[n].version}, which this refresh does not install")
    changed = set(upgraded) | set(removed)
    new = {n: pkgs[n] for n in want if n in pkgs}

    # the new database entries list exactly the verified packages' files, with their checksums
    for n, p in new.items():
        dbf = cand_db[n]["files"]
        pf = {path for path, e in p.files.items() if e["type"] != "d"}
        if set(dbf) != pf:
            g.find(3, "fail", f"package payload: the database lists other files for {n} than its .apk "
                              f"({sorted(set(dbf) ^ pf)[:5]})")
        for path, z in dbf.items():
            e = p.files.get(path)
            if e and e["type"] == "f" and z != apk.q1(e["sha1"]):
                g.find(3, "fail", f"package payload: the database's checksum of {path} is not the .apk's", path)
    for n in cand_db:
        if n not in want and n in base_db and cand_db[n]["entry"] != base_db[n]["entry"]:
            g.find(3, "fail", f"apk database: the entry of the unchanged package {n} changed")
    if base_c.get("/etc/apk/world") != cand_c.get("/etc/apk/world"):
        g.find(3, "fail", "apk database: /etc/apk/world changed")

    # which scripts and triggers ran
    ran = []
    for n, p in new.items():
        for s in ((".pre-upgrade", ".post-upgrade") if n in upgraded else (".pre-install", ".post-install")):
            if s in p.scripts:
                ran.append(f"{n} {s}")
    for n in removed:
        ran.append(f"{n} (deinstall scripts, if any)")
    touched = {p for p, *_ in entries}
    watched = {}
    for line in (base_c.get("/lib/apk/db/triggers", b"").decode().splitlines()):
        parts = line.split()
        if len(parts) > 1:
            owner = next((n for n, d in base_db.items() if d["entry"].find("C:" + parts[0]) >= 0), parts[0])
            watched[owner] = parts[1:]
    for n, p in new.items():
        if p.triggers:
            watched[n] = p.triggers
    for n, dirs in watched.items():
        if any(fnmatch.fnmatch(os.path.dirname(t), d) for t in touched for d in dirs):
            ran.append(f"{n} trigger")

    # the layer's entries
    old_files = {f for n in changed for f in base_db[n]["files"]}
    new_files = {f for p in new.values() for f in p.files}
    for path, e, _, m in entries:
        d, base = os.path.split(path)
        if path in NEVER_IN_LAYER:
            g.find(3, "fail", "apk database: the layer has " + path, path)
            continue
        if base == ".wh..wh..opq":
            g.find(3, "fail", "whiteout: an opaque directory", path)
            continue
        target = os.path.join(d, base[4:]) if base.startswith(".wh.") else path
        if protected(target):
            # the GeoIP files' parent directories come along in the layer, unchanged
            if not (e["type"] == "d" and target in (GEOIP_DIR, os.path.dirname(GEOIP_DIR)) and target in base_fs
                    and same(base_fs[target], e, ("type", "mode", "uid", "gid"))):
                g.find(3, "fail", "protected path", target)
            continue
        if base.startswith(".wh."):
            if not (target in old_files and target not in new_files):
                g.find(3, "fail", "whiteout: deletes what no upgraded or removed package's old version had", target)
            continue
        if e["type"] in ("c", "b", "p"):
            g.find(3, "fail", f"a device or fifo entry ({e['type']})", path)
        elif e["type"] == "d":
            b = base_fs.get(path)
            declared = next((p.files[path] for p in new.values() if path in p.files), None)
            if b is not None:
                if not same(b, e, ("type", "mode", "uid", "gid")):
                    g.find(3, "fail", f"directory entry: changes {path} ({oct(b.get('mode', 0))} {b.get('uid')}:{b.get('gid')} "
                                      f"-> {oct(e['mode'])} {e['uid']}:{e['gid']})", path)
            elif not (declared and same(declared, e, ("type", "mode", "uid", "gid"))):
                g.find(3, "fail", "directory entry: a new directory no verified package declares so", path)

    # GeoIP
    got = cand_fs.get(GEOIP, {}).get("sha256")
    if got != geoip["sha256"]:
        g.find(3, "fail", f"GeoIP: the database's sha256 is {got}, not the refresh's {geoip['sha256']}", GEOIP)
    lic = LICENSE_TEMPLATE.format(**geoip).encode()
    if cand_fs.get(LICENSE, {}).get("sha256") != hashlib.sha256(lic).hexdigest():
        g.find(3, "fail", "GeoIP: DBIP-LICENSE.txt is not our template", LICENSE)

    # the expected filesystem: the baseline, the old versions' files out, the new versions' in, the GeoIP files
    exp = copy.deepcopy(base_fs)
    for n in changed:
        for f in base_db[n]["files"]:
            exp.pop(f, None)
    for p in new.values():
        for path, e in p.files.items():
            if e["type"] == "d" and path in exp:
                continue
            exp[path] = dict(e)
    for path in (GEOIP, LICENSE):
        if path in base_fs:
            want_e = dict(base_fs[path])
            want_e["sha256"] = geoip["sha256"] if path == GEOIP else hashlib.sha256(lic).hexdigest()
            exp[path] = want_e
    # directories only an old version owned, empty now, go too
    owned_dirs = {d for n, x in base_db.items() if n not in changed for d in x["dirs"]} | \
                 {f for p in new.values() for f, e in p.files.items() if e["type"] == "d"}
    for d in sorted({d for n in changed for d in base_db[n]["dirs"]}, key=len, reverse=True):
        if d not in owned_dirs and d in exp and not any(q.startswith(d + "/") for q in exp):
            del exp[d]

    owners_new = {f: n for n, p in new.items() for f in p.files}
    owners_old = {f: n for n in changed for f in base_db[n]["files"]}
    owners_other = {f: n for n, x in base_db.items() if n not in changed for f in list(x["files"]) + list(x["dirs"])}
    unowned = []
    for path in sorted(set(exp) | set(cand_fs)):
        if path in DB_FILES or path in NEVER_IN_LAYER:
            continue
        a, e = cand_fs.get(path), exp.get(path)
        if a is not None and e is not None and same(a, e):
            continue
        what = "missing" if a is None else "left over" if e is None else "differs"
        if path in ACCOUNTS or path.rstrip("-") in ACCOUNTS:
            main = path.rstrip("-")
            if a is not None and path in ACCOUNTS and base_c.get(path) is not None and cand_c.get(path) is not None \
                    and accounts_rule(g, path, base_c[path], cand_c[path]) and ran:
                g.find(3, "manual", "reviewed rule: system accounts appended by a package script", path,
                       added=cand_c[path].decode().splitlines()[len(base_c[path].decode().splitlines()):])
                continue
            if path.endswith("-") and a is not None and base_c.get(main) is not None and cand_c.get(path) is not None \
                    and (cand_c[path] == base_c[main] or accounts_rule(g, main, base_c[main], cand_c[path])):
                continue  # the account tools' backup of an intermediate version: covered by the main file's finding
        if protected(path):
            g.find(3, "fail", f"protected path {what}", path)
        elif path in owners_new or path in owners_old:
            g.find(3, "fail", f"whole filesystem: {what}, owned by {owners_new.get(path) or owners_old.get(path)}, which this refresh changes", path)
        elif path in owners_other:
            g.find(3, "fail", f"whole filesystem: {what}, owned by the unchanged package {owners_other[path]}", path)
        elif ran:
            unowned.append(path)
        else:
            g.find(3, "fail", f"classification: {what}, unowned, and no script or trigger ran", path)
    attributed, unattributed = [], []
    busybox_dirs = watched.get("busybox", [])
    for path in unowned:
        e = cand_fs.get(path) or {}
        if e.get("type") == "l" and e.get("link") == "/bin/busybox" and any(fnmatch.fnmatch(os.path.dirname(path), d) for d in busybox_dirs):
            attributed.append({"path": path, "by": "busybox trigger (applet link)"})
        else:
            unattributed.append(path)
    if unowned:
        g.find(3, "manual", f"{len(unowned)} unowned paths while scripts or triggers ran", None,
               attributed=attributed, unattributed=unattributed)
    return {"upgraded": upgraded, "added": added, "removed": removed}, ran


def main(argv):
    if len(argv) != 8:
        print(__doc__, file=sys.stderr)
        return 2
    bref, cref, set_dir, arch, gsha, grel, gurl = argv[1:]
    keys = os.path.join(HERE, "keys", {"amd64": "x86_64", "arm64": "aarch64"}.get(arch, "?"))
    if not os.path.isdir(keys):
        print(f"no pinned keys for {arch}", file=sys.stderr)
        return 2
    g = Guard()
    out = {"baseline": bref, "candidate": cref}
    try:
        bm, cm = json.loads(crane("manifest", bref)), json.loads(crane("manifest", cref))
        bc, cc = json.loads(crane("config", bref)), json.loads(crane("config", cref))
        r = step2(g, bm, cm, cref)
        if r:
            _, tar, diffid = r
            out["diff_id"] = diffid
            step4(g, bc, cc, bref.split("@")[1], diffid, gsha, grel)
            out["packages"], out["scripts_ran"] = step3(g, bm, bref, tar, set_dir, keys,
                                                        {"sha256": gsha, "release": grel, "url": gurl})
    except apk.Refused as e:
        g.find(0, "fail", str(e))
    out["verdict"] = g.verdict()
    out["findings"] = g.findings
    print(json.dumps(out, indent=2, sort_keys=True))
    return {"pass": 0, "manual": 3, "fail": 1}[out["verdict"]]


if __name__ == "__main__":
    sys.exit(main(sys.argv))
