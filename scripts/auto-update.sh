#!/bin/sh
# Track gnosis/gnosis_vpn releases and republish the OpenWrt package.
#
# Runs from cron (see /etc/cron.d/gnosis-feed). It only publishes when every
# check passes; a failure leaves the feed exactly as it was and exits non-zero.
#
#   auto-update.sh            normal run: no-op when already current
#   auto-update.sh --dry-run  resolve and download, build and test, publish nothing
#   auto-update.sh --force    rebuild even when the version matches
#   auto-update.sh --reuse    keep an existing build of that version, still test it
set -eu

# cron and systemd units may run without HOME, and gh keeps its token there.
HOME=${HOME:-/root}
export HOME

REPO=${REPO:-/root/owrt/feed/repo}
WORK=${WORK:-/root/owrt/work}
SDK=${SDK:-/root/owrt/openwrt-sdk-25.12.6-mediatek-filogic_gcc-14.3.0_musl.Linux-x86_64}
KEY=${KEY:-/root/owrt/feed/gnosis-openwrt.key.pem}
PKG=gnosisvpn
ARCH=aarch64_cortex-a53
FEEDREL=25.12
LOGFILE=${LOGFILE:-/var/log/gnosis-feed-update.log}
UPSTREAM=gnosis/gnosis_vpn

DRY=0
FORCE=0
REUSE=0
for a in "$@"; do
	case "$a" in
		--dry-run) DRY=1 ;;
		--force) FORCE=1 ;;
		--reuse) REUSE=1 ;;
		*) echo "unknown argument: $a" >&2; exit 2 ;;
	esac
done

mkdir -p "$WORK"
log() { printf '%s %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$*" | tee -a "$LOGFILE"; }
die() { log "FAIL: $*"; exit 1; }

APK=$SDK/staging_dir/host/bin/apk
[ -x "$APK" ] || die "apk not found in the SDK at $APK"
[ -d "$REPO/.git" ] || die "no git checkout at $REPO"
[ -f "$KEY" ] || die "signing key missing at $KEY"

# ---------------------------------------------------------------- upstream ---
# gh is authenticated on this host; the anonymous API is rate limited to 60/h
# per IP and a shared VPS IP runs out.
api() {
	if command -v gh >/dev/null 2>&1; then
		gh api "repos/$UPSTREAM/$1" 2>/dev/null && return 0
	fi
	curl -fsSL -H 'Accept: application/vnd.github+json' \
		${GITHUB_TOKEN:+-H "Authorization: Bearer $GITHUB_TOKEN"} \
		"https://api.github.com/repos/$UPSTREAM/$1"
}

json=$(api releases/latest) || die "cannot read the latest release"
tag=$(printf '%s' "$json" | jq -r '.tag_name // empty')
pre=$(printf '%s' "$json" | jq -r '.prerelease // false')
[ -n "$tag" ] || die "latest release has no tag"
case "$tag" in v[0-9]*) ;; *) die "unexpected tag: $tag" ;; esac
[ "$pre" = "true" ] && { log "latest is a prerelease ($tag), nothing to do"; exit 0; }

ver=${tag#v}
cur=$(sed -n 's/^PKG_VERSION:=//p' "$REPO/$PKG/Makefile")
currel=$(sed -n 's/^PKG_RELEASE:=//p' "$REPO/$PKG/Makefile")
[ -n "$cur" ] || die "cannot read PKG_VERSION from the Makefile"

# OpenWrt release numbers the package, not the recipe: a rebuild of the same
# upstream version has to move the number or no device will take it.
if [ "$ver" = "$cur" ]; then
	if [ "$FORCE" = 0 ]; then
		log "up to date: $ver-r$currel"
		exit 0
	fi
	rel=$((currel + 1))
else
	rel=1
fi
log "upstream $ver, feed $cur-r$currel: publishing $ver-r$rel"

# ------------------------------------------------------------------ source ---
deb=${PKG}_${ver}_arm64.deb
base="https://github.com/$UPSTREAM/releases/download/$tag"
cd "$WORK"
curl -fsSL --connect-timeout 15 --max-time 120 -o "$deb.sha256" "$base/$deb.sha256" \
	|| die "download failed: $deb.sha256"

# Hash first: the .sha256 is fetched over TLS from the same release, and the
# build below is pointless on a torn download. A cached .deb that matches the
# published hash is reused, so a retry or a rebuild costs no download.
want=$(awk 'NR==1 {print $1}' "$deb.sha256")
[ -n "$want" ] || die "empty .sha256"
if [ -f "$deb" ] && [ "$(sha256sum "$deb" | awk '{print $1}')" = "$want" ]; then
	log "using cached $deb"
else
	curl -fsSL --connect-timeout 15 --max-time 900 --retry 2 -o "$deb" "$base/$deb" \
		|| die "download failed: $deb"
fi
got=$(sha256sum "$deb" | awk '{print $1}')
[ -n "$want" ] || die "empty .sha256"
[ "$want" = "$got" ] || die "hash mismatch: want $want got $got"

# Optional stronger check: upstream also publishes a detached signature. Verify
# it when the release key is available locally.
GNUPGHOME=${GNUPGHOME:-/root/owrt/gnupg}
export GNUPGHOME
if [ -d "$GNUPGHOME" ]; then
	# A hanging signature download must not stall the run: fall back to hash only.
	if curl -fsSL --connect-timeout 10 --max-time 60 -o "$deb.asc" "$base/$deb.asc"; then
		gpg --quiet --verify "$deb.asc" "$deb" >/dev/null 2>&1 \
			|| die "release signature does not verify"
		log "release signature verified"
	else
		log "no .asc published for $tag, hash check only"
	fi
else
	log "no upstream key at $GNUPGHOME, hash check only"
fi

# -------------------------------------------------------------- build tree ---
sed -i \
	-e "s/^PKG_VERSION:=.*/PKG_VERSION:=$ver/" \
	-e "s/^PKG_RELEASE:=.*/PKG_RELEASE:=$rel/" \
	-e "s/^PKG_HASH:=.*/PKG_HASH:=$got/" \
	"$REPO/$PKG/Makefile"

# Keep the human-facing version claims honest: both files carry a marked block
# that this script rewrites, so the notice never names an old artefact.
set_block() { # file begin end content
	awk -v b="$2" -v e="$3" -v c="$4" '
		$0 == b { print; while ((getline line < c) > 0) print line; skip = 1; next }
		$0 == e { skip = 0 }
		!skip { print }
	' "$1" > "$1.new" && mv "$1.new" "$1"
}

cat > "$WORK/license-block.txt" <<EOF
The packaged binaries are the unmodified release artefacts published by
gnosis/gnosis_vpn for v$ver ($deb, sha256
$got), repacked for
apk without recompilation. The matching source tree for LGPL compliance is the
upstream v$ver tag of https://github.com/gnosis/gnosis_vpn-client.
EOF
set_block "$REPO/$PKG/files/LICENSE" '<!-- feed-version:start -->' '<!-- feed-version:end -->' "$WORK/license-block.txt"

cat > "$WORK/readme-block.txt" <<EOF
\`${PKG} ${ver}-r${rel}\` for \`$ARCH\`, OpenWrt 25.12, repacked from
upstream \`$tag\` (\`$deb\`, sha256
\`$got\`).
EOF
set_block "$REPO/README.md" '<!-- feed-version:start -->' '<!-- feed-version:end -->' "$WORK/readme-block.txt"

rm -rf "$SDK/package/$PKG"
cp -a "$REPO/$PKG" "$SDK/package/$PKG"

# No `make clean`: the build dir is versioned, so a new version starts fresh,
# and cleaning is what drags the whole target package graph (kernel modules
# included) back through a rebuild.
apkfile=$(ls "$SDK"/bin/packages/"$ARCH"/*/"${PKG}-${ver}-r${rel}.apk" 2>/dev/null | head -1 || true)
if [ "$REUSE" = 1 ] && [ -n "$apkfile" ]; then
	log "reusing $apkfile (tests still run)"
else
	buildlog=$WORK/build-$ver.log
	( cd "$SDK" && make "package/$PKG/compile" V=s ) > "$buildlog" 2>&1 \
		|| { tail -20 "$buildlog" >> "$LOGFILE"; die "build failed, see $buildlog"; }
	apkfile=$(ls "$SDK"/bin/packages/"$ARCH"/*/"${PKG}-${ver}-r${rel}.apk" 2>/dev/null | head -1)
	[ -n "$apkfile" ] || die "build produced no package"
	log "built $apkfile"
fi

# -------------------------------------------------------------------- tests ---
initf=$(find "$SDK"/build_dir/target-* -path "*${PKG}*/etc/init.d/gnosisvpn" 2>/dev/null | head -1)
[ -n "$initf" ] || die "installed tree missing"
pkgdir=${initf%/etc/init.d/gnosisvpn}

check_file() { [ -f "$pkgdir$1" ] || die "missing in package: $1"; }
check_exec() { [ -x "$pkgdir$1" ] || die "not executable in package: $1"; }

check_exec /etc/init.d/gnosisvpn
for s in gnosis-ctl gnosis-ns.sh gnosis-ns-watch.sh gnosis-ns-run.sh gnosis-ns-client.sh; do
	check_exec "/usr/bin/$s"
done
check_file /etc/config/gnosisvpn
check_file /etc/gnosisvpn/config.toml

# fw4 drop-in: must end with a newline, or fw4 glues the next rule onto the
# accept line and refuses to load inet fw4, which takes LAN internet down.
dropin=$pkgdir/usr/share/nftables.d/chain-pre/forward/10-gnosisvpn.nft
[ -f "$dropin" ] || die "missing fw4 drop-in"
[ "$(tail -c 1 "$dropin" | od -An -tx1 | tr -d ' \n')" = "0a" ] || die "fw4 drop-in has no trailing newline"

grep -q '^version = 7$' "$pkgdir/etc/gnosisvpn/config.toml" || die "config.toml is not v7"
grep -q '/etc/gnosisvpn/state' "$pkgdir/etc/init.d/gnosisvpn" || die "identity is not on persistent storage"

for b in gnosis_vpn-root gnosis_vpn-worker gnosis_vpn-ctl; do
	x="$pkgdir/usr/share/gnosisvpn/payload/$b.xz"
	[ -f "$x" ] || die "payload missing: $b.xz"
	xz -t "$x" || die "payload corrupt: $b.xz"
	xz -dc "$x" > "$WORK/$b.bin"
	head -c 4 "$WORK/$b.bin" | od -An -tx1 | tr -d ' \n' | grep -q '^7f454c46$' || die "$b is not an ELF"
	file "$WORK/$b.bin" | grep -q 'ARM aarch64' || die "$b is not aarch64"
	file "$WORK/$b.bin" | grep -q 'statically linked' || die "$b is not statically linked"
done
[ -f "$pkgdir/usr/share/gnosisvpn/payload/geoip.mmdb.xz" ] || die "geoip payload missing"

size=$(stat -c %s "$apkfile")
[ "$size" -gt 8000000 ] || die "package suspiciously small: $size bytes"
[ "$size" -lt 40000000 ] || die "package too large for a 44 MB overlay: $size bytes"
log "package checks passed ($size bytes)"

if [ "$DRY" = 1 ]; then
	log "dry run: not publishing"
	exit 0
fi

# ------------------------------------------------------------------ publish ---
feeddir=$REPO/docs/$FEEDREL/$ARCH
apkname=$(basename "$apkfile")
mkdir -p "$feeddir"
# Only the current package stays in the feed; older ones remain in git history.
find "$feeddir" -maxdepth 1 -name "${PKG}-*.apk" ! -name "$apkname" -delete
cp "$apkfile" "$feeddir/$apkname"

ndxout=$( cd "$feeddir" && "$APK" --allow-untrusted mkndx --arch "$ARCH" \
	--pkgname-spec '${name}-${version}.apk' \
	--sign-key "$KEY" -o packages.adb "$apkname" 2>&1 ) \
	|| die "index build failed: $ndxout"
# mkndx reports how many packages it took: a zero means the index does not
# cover the package that is sitting next to it, which is the failure that
# leaves a device with "package not found" after an update.
printf '%s\n' "$ndxout" | grep -q 'Index has [1-9][0-9]* package' \
	|| die "index did not take the package: $ndxout"

# The index is signed with $KEY, so the public key in the repo must be that
# key. A mismatch makes every device reject the repository, and that is not
# visible from the server side.
openssl pkey -in "$KEY" -pubout 2>/dev/null | openssl pkey -pubin -outform DER 2>/dev/null | sha256sum | cut -d" " -f1 > "$WORK/key-signing"
openssl pkey -pubin -in "$REPO/docs/gnosis-openwrt.pem" -outform DER 2>/dev/null | sha256sum | cut -d" " -f1 > "$WORK/key-published"
cmp -s "$WORK/key-signing" "$WORK/key-published" \
	|| die "signing key does not match docs/gnosis-openwrt.pem"

ndxsize=$(stat -c %s "$feeddir/packages.adb")
[ "$ndxsize" -gt 200 ] && [ "$ndxsize" -lt 65536 ] \
	|| die "index size out of range: $ndxsize bytes"
log "index signed ($ndxsize bytes)"

cd "$REPO"
git add -A
# Attributable to the account that owns the repo, not to a bot: a feed commit
# that GitHub cannot link to a user is indistinguishable from someone else
# pushing into the repo.
GIT_AUTHOR_NAME=${GIT_AUTHOR_NAME:-ivcained}
GIT_AUTHOR_EMAIL=${GIT_AUTHOR_EMAIL:-86070833+ivcained@users.noreply.github.com}
GIT_COMMITTER_NAME=$GIT_AUTHOR_NAME
GIT_COMMITTER_EMAIL=$GIT_AUTHOR_EMAIL
export GIT_AUTHOR_NAME GIT_AUTHOR_EMAIL GIT_COMMITTER_NAME GIT_COMMITTER_EMAIL

git commit -q -m "$PKG: $ver (repack of upstream $tag)" || die "nothing to commit"
git push -q origin main || die "push failed"

log "published $PKG $ver-r$rel"