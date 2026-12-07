#!/usr/bin/env python3
"""Chart versions of releases (plan §6): <major>.<minor>.<upstream patch × M + N>.

  chart-version.py version UPSTREAM N        e.g. version 4.15.7 15 -> 4.15.7015
  chart-version.py check-order NEW [PUBLISHED ...]
                                             NEW must sort above every published version of its
                                             major.minor (SemVer precedence; other lines are ignored)
  chart-version.py headroom N                every minor line where N >= 0.9 x M (the daily alert)
  chart-version.py test                      the examples below, against tables of their own

  --table FILE     the multiplier table                          [distribution/chart-multiplier]

UPSTREAM is the chart version of charts/ingress-nginx (major.minor.patch), N the release number. Exit 0
ok, 1 refused (N >= M, no row for the minor, a version that does not sort above the published ones, or
an alert from headroom), 2 usage or a broken table.
"""
import os
import re
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
DEFAULT_TABLE = os.path.join(HERE, "..", "chart-multiplier")


class Refused(Exception):
    pass


class BadTable(Exception):
    pass


def parse_table(text):
    """minor -> [(first N, M), ...] in the order of first N; checks the table's rules."""
    rows = {}
    for lineno, line in enumerate(text.splitlines(), 1):
        line = line.split("#", 1)[0].strip()
        if not line:
            continue
        parts = line.split()
        if len(parts) != 3 or not re.fullmatch(r"\d+\.\d+", parts[0]) or not all(p.isdigit() for p in parts[1:]):
            raise BadTable(f"line {lineno}: expected '<major.minor> <M> <first N>', got {line!r}")
        minor, m, first = parts[0], int(parts[1]), int(parts[2])
        if m < 10 or str(m) != "1" + "0" * (len(str(m)) - 1):
            raise BadTable(f"line {lineno}: M {m} is not a power of ten")
        if first < 1:
            raise BadTable(f"line {lineno}: first N must be at least 1")
        prev = rows.setdefault(minor, [])
        if prev:
            pfirst, pm = prev[-1]
            if first <= pfirst:
                raise BadTable(f"line {lineno}: first N {first} does not follow {pfirst} of {minor}")
            if m <= pm:
                raise BadTable(f"line {lineno}: M {m} of {minor} is not above {pm} (M is never lowered)")
            if first > pm:
                raise BadTable(f"line {lineno}: N {pm}..{first - 1} of {minor} would be refused under M {pm}")
        prev.append((first, m))
    return rows


def multiplier(rows, minor, n):
    applicable = [m for first, m in rows.get(minor, []) if first <= n]
    if not applicable:
        raise Refused(f"no multiplier for chart minor {minor} at N {n} in the table")
    return applicable[-1]


def chart_version(rows, upstream, n):
    m = re.fullmatch(r"(\d+)\.(\d+)\.(\d+)", upstream)
    if not m:
        raise Refused(f"upstream chart version {upstream!r} is not major.minor.patch")
    if n < 1:
        raise Refused(f"N {n} is below 1")
    major, minor, patch = (int(x) for x in m.groups())
    mult = multiplier(rows, f"{major}.{minor}", n)
    if n >= mult:
        raise Refused(f"N {n} >= M {mult} for {major}.{minor}: the version would read as the next upstream "
                      f"patch; add a row with M {mult * 10} to the table")
    return f"{major}.{minor}.{patch * mult + n}"


SEMVER = re.compile(r"(\d+)\.(\d+)\.(\d+)(?:-([0-9A-Za-z.-]+))?(?:\+[0-9A-Za-z.-]+)?")


def semver_key(version):
    m = SEMVER.fullmatch(version.lstrip("v"))
    if not m:
        raise Refused(f"{version!r} is not a SemVer version")
    core = tuple(int(x) for x in m.groups()[:3])
    pre = m.group(4)
    if pre is None:
        return core, (1,)                      # a release sorts above its pre-releases
    ids = tuple((0, int(i), "") if i.isdigit() else (1, 0, i) for i in pre.split("."))
    return core, (0,) + ids


def check_order(new, published):
    key = semver_key(new)
    line = key[0][:2]
    blocking = [p for p in published if semver_key(p)[0][:2] == line and semver_key(p) >= key]
    if blocking:
        raise Refused(f"{new} does not sort above the published {', '.join(sorted(blocking, key=semver_key))}")


def headroom(rows, n):
    return [f"{minor}: N {n} >= 0.9 x M {multiplier(rows, minor, n)}"
            for minor in sorted(rows) if any(first <= n for first, _ in rows[minor])
            and n * 10 >= multiplier(rows, minor, n) * 9]


# (table, call, expected): expected is the result, or Refused / BadTable
T1 = "4.15 1000 1\n4.16 1000 1\n"
T2 = "4.15 1000 1\n4.15 10000 1000\n"
EXAMPLES = [
    (T1, ("version", "4.15.7", 15), "4.15.7015"),
    (T1, ("version", "4.15.8", 16), "4.15.8016"),               # an upstream patch change
    (T1, ("order", "4.15.8016", ["4.15.7015", "4.15.7-xbp.14", "4.16.80"]), None),
    (T1, ("order", "4.15.7015", ["4.15.7-xbp.14"]), None),       # the private chart sorts below
    (T1, ("version", "4.15.7", 999), "4.15.7999"),              # N = M - 1
    (T1, ("version", "4.15.7", 1000), Refused),                 # N = M is refused
    (T1, ("version", "4.16.0", 80), "4.16.80"),
    (T1, ("version", "4.17.0", 80), Refused),                   # no row for the minor
    (T1, ("order", "4.15.7016", ["4.15.8016"]), Refused),       # an older upstream patch after a newer one
    (T1, ("order", "4.15.7015", ["4.15.7015"]), Refused),       # the same version again
    (T2, ("version", "4.15.7", 999), "4.15.7999"),              # an M transition
    (T2, ("version", "4.15.7", 1000), "4.15.71000"),
    (T2, ("order", "4.15.71000", ["4.15.7999"]), None),
    (T1, ("headroom", 899), []),
    (T1, ("headroom", 900), ["4.15: N 900 >= 0.9 x M 1000", "4.16: N 900 >= 0.9 x M 1000"]),
    (T2, ("headroom", 1000), []),
    ("4.15 1500 1\n", ("version", "4.15.7", 1), BadTable),      # M not a power of ten
    ("4.15 1000 1\n4.15 100 50\n", ("version", "4.15.7", 1), BadTable),   # M lowered
    ("4.15 1000 1\n4.15 10000 1200\n", ("version", "4.15.7", 1), BadTable),  # a gap: N 1000..1199
]


def run(rows, call):
    if call[0] == "version":
        return chart_version(rows, call[1], call[2])
    if call[0] == "order":
        return check_order(call[1], call[2])
    return headroom(rows, call[1])


def self_test():
    failed = 0
    for table, call, expected in EXAMPLES:
        try:
            got = run(parse_table(table), call)
        except (Refused, BadTable) as e:
            got = type(e)
        ok = got == expected
        failed += not ok
        print(f"{'ok  ' if ok else 'FAIL'} {call!r}: {getattr(got, '__name__', got)!r}"
              + ("" if ok else f" (expected {getattr(expected, '__name__', expected)!r})"))
    print(f"{len(EXAMPLES) - failed} of {len(EXAMPLES)} examples pass")
    return 1 if failed else 0


def main(argv):
    table = DEFAULT_TABLE
    if "--table" in argv:
        i = argv.index("--table")
        table = argv[i + 1]
        argv = argv[:i] + argv[i + 2:]
    if not argv or argv[0] in ("-h", "--help"):
        print(__doc__.strip())
        return 0 if argv else 2
    cmd, args = argv[0], argv[1:]
    if cmd == "test" and not args:
        return self_test()
    try:
        rows = parse_table(open(table, encoding="utf-8").read())
        if cmd == "version" and len(args) == 2 and args[1].isdigit():
            print(chart_version(rows, args[0], int(args[1])))
        elif cmd == "check-order" and args:
            check_order(args[0], args[1:])
            print(f"{args[0]} sorts above every published version of its line")
        elif cmd == "headroom" and len(args) == 1 and args[0].isdigit():
            alerts = headroom(rows, int(args[0]))
            for a in alerts:
                print(f"ALERT: {a}")
            return 1 if alerts else 0
        else:
            print(__doc__.strip(), file=sys.stderr)
            return 2
    except Refused as e:
        print(f"refused: {e}", file=sys.stderr)
        return 1
    except (BadTable, OSError) as e:
        print(f"ERROR: {table}: {e}", file=sys.stderr)
        return 2
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
