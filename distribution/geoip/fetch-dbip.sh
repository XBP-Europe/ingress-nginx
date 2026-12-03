#!/usr/bin/env bash
# Download the current DB-IP "IP to Country Lite" database (MMDB) for the controller's GeoIP2 module.
#
#   distribution/geoip/fetch-dbip.sh OUTDIR
#
# Writes OUTDIR/GeoLite2-Country.mmdb (the file name the controller looks for with
# --maxmind-edition-ids=GeoLite2-Country; DB-IP uses the same record layout: country.iso_code …),
# OUTDIR/DBIP-LICENSE.txt and OUTDIR/dbip.env (DBIP_RELEASE, DBIP_URL, DBIP_SHA1, DBIP_SHA256).
#
# The database changes monthly, so it cannot be pinned in the repo like the other sources. Instead:
# month, link and SHA1 come from DB-IP's download page (HTTPS), the unpacked file must match that SHA1,
# carry the MaxMind DB metadata marker, be a country database and have a plausible size. The sha256 is
# recorded in the image (label). Lookups are tested in the image (geoip/check-lookup.sh).
# License: CC BY 4.0 — pages that use the data must credit DB-IP (https://db-ip.com).
{  # parsed as a whole before it runs: bash reads a script while executing it, and editing a running
   # script made it execute shifted code
set -euo pipefail
OUT="${1:?usage: distribution/geoip/fetch-dbip.sh OUTDIR}"
PAGE=https://db-ip.com/db/download/ip-to-country-lite
die() { echo "ERROR: $*" >&2; exit 1; }
mkdir -p "$OUT"
tmp="$(mktemp -d "$OUT/.fetch.XXXXXX")"; trap 'rm -rf "$tmp"' EXIT

curl -fsS --max-time 60 --retry 2 -A ingress-nginx-distribution "$PAGE" -o "$tmp/page.html" || die "cannot load $PAGE"
# The page has one card per format; take release, SHA1 and link from the MMDB card only.
read -r release url sha1 < <(python3 - "$tmp/page.html" <<'PY'
import re, sys
h = open(sys.argv[1], encoding="utf-8", errors="replace").read()
m = re.search(r"<dd>MMDB</dd>(.*?)</div>\s*</div>", h, re.S)
if not m: sys.exit("no MMDB card on the page")
card = m.group(1)
rel = re.search(r"<dt>Release</dt>\s*<dd>([A-Za-z]+ \d{4})</dd>", card)
sha = re.search(r"<dt>SHA1SUM</dt>\s*<dd[^>]*>([0-9a-f]{40})</dd>", card)
url = re.search(r"href='(https://download\.db-ip\.com/free/dbip-country-lite-(\d{4})-(\d{2})\.mmdb\.gz)'", card)
if not (rel and sha and url): sys.exit("MMDB card without release, SHA1 or link")
import datetime
month = datetime.datetime.strptime(rel.group(1), "%B %Y").strftime("%Y-%m")
if month != f"{url.group(2)}-{url.group(3)}": sys.exit(f"release {month} does not match the link {url.group(1)}")
print(month, url.group(1), sha.group(1))
PY
) || die "cannot read the MMDB release from $PAGE (page layout changed?)"
echo "DB-IP Country Lite $release: $url (SHA1 $sha1)"

curl -fsS --max-time 300 --retry 2 -A ingress-nginx-distribution "$url" -o "$tmp/db.mmdb.gz" || die "cannot download $url"
gunzip -c "$tmp/db.mmdb.gz" > "$tmp/db.mmdb" || die "not a gzip file: $url"
got="$(sha1sum "$tmp/db.mmdb" | cut -d' ' -f1)"
[ "$got" = "$sha1" ] || die "SHA1 mismatch: page $sha1, file $got"
python3 - "$tmp/db.mmdb" <<'PY' || die "not a plausible DB-IP country database"
import os, sys
p = sys.argv[1]; size = os.path.getsize(p)
if not 2 << 20 <= size <= 64 << 20: sys.exit(f"size {size} bytes outside 2-64 MB")
tail = open(p, "rb").read()[-128 * 1024:]
i = tail.rfind(b"\xab\xcd\xefMaxMind.com")
if i < 0: sys.exit("no MaxMind DB metadata marker")
if b"Country" not in tail[i:] or b"DBIP" not in tail[i:].upper(): sys.exit("metadata is not a DB-IP country database")
PY
sha256="$(sha256sum "$tmp/db.mmdb" | cut -d' ' -f1)"

install -m 0644 "$tmp/db.mmdb" "$OUT/GeoLite2-Country.mmdb"
cat > "$OUT/DBIP-LICENSE.txt" <<EOF
GeoLite2-Country.mmdb in this directory is DB-IP "IP to Country Lite", release $release
($url, sha256 $sha256), renamed for the ingress-nginx GeoIP2 integration.
IP Geolocation by DB-IP (https://db-ip.com), licensed under the Creative Commons Attribution 4.0
International License (https://creativecommons.org/licenses/by/4.0/).
EOF
chmod 0644 "$OUT/DBIP-LICENSE.txt"
printf 'DBIP_RELEASE=%s\nDBIP_URL=%s\nDBIP_SHA1=%s\nDBIP_SHA256=%s\n' "$release" "$url" "$sha1" "$sha256" > "$OUT/dbip.env"
echo "ok: $OUT/GeoLite2-Country.mmdb ($(stat -c %s "$OUT/GeoLite2-Country.mmdb") bytes, sha256 $sha256)"
exit
}
