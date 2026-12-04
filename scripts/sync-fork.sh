#!/bin/sh
# Keep the ivcained/gnosis_vpn-client fork level with upstream.
#
# The fork exists only to carry the OpenWrt packaging branch, so it should
# never accumulate drift: `main` is a plain mirror of gnosis/gnosis_vpn-client
# and the packaging branch is rebased onto upstream's main. Both pushes come
# from this host with the owner's GitHub token, so the fork's activity reads
# as the owner's, not a bot's.
#
# Run daily from cron, or by hand:
#   /root/owrt/feed/repo/scripts/sync-fork.sh
#   /root/owrt/feed/repo/scripts/sync-fork.sh --dry-run
#
# Exit codes: 0 synced or already current, 1 a real failure (conflict, push
# refused, unexpected diff). Nothing is force-pushed unless the branch still
# touches only packaging/.

set -eu

HOME=${HOME:-/root}
export HOME

WORK=${WORK:-/root/owrt/sync-fork}
FORK=${FORK:-https://github.com/ivcained/gnosis_vpn-client.git}
UPSTREAM=${UPSTREAM:-https://github.com/gnosis/gnosis_vpn-client.git}
BASE=${BASE:-main}
BRANCH=${BRANCH:-feat/openwrt-packaging}
OWNERPATH=${OWNERPATH:-packaging/}
LOGFILE=${LOGFILE:-/var/log/gnosis-fork-sync.log}
DRY=0
[ "${1:-}" = "--dry-run" ] && DRY=1

log() { printf '%s %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$*" | tee -a "$LOGFILE"; }
die() { log "FAIL: $*"; exit 1; }
short() { git rev-parse --short "$1"; }

# gh keeps the token in $HOME; without it the push is anonymous and refused.
git config --global --get-all credential."https://github.com".helper >/dev/null 2>&1 \
	|| git config --global credential."https://github.com".helper '!gh auth git-credential'

if [ ! -d "$WORK/.git" ]; then
	rm -rf "$WORK"
	git clone --quiet "$FORK" "$WORK" || die "clone failed"
fi
cd "$WORK"

git config user.name ivcained
git config user.email 86070833+ivcained@users.noreply.github.com
git remote get-url upstream >/dev/null 2>&1 || git remote add upstream "$UPSTREAM"

git fetch --quiet --prune origin || die "fetch origin failed"
git fetch --quiet --prune upstream || die "fetch upstream failed"

target=$(git rev-parse "upstream/$BASE")

# ------------------------------------------------------------------ main ---
git checkout --quiet "$BASE" || die "checkout $BASE failed"
main_before=$(git rev-parse HEAD)

if [ "$main_before" = "$target" ]; then
	log "$BASE already at upstream $(short "$target")"
else
	# Fast-forward only. A local commit on $BASE means someone worked in the
	# fork directly; refusing is right, because silently resetting would throw
	# that work away and cascading merges would make the mirror diverge.
	git merge --quiet --ff-only "upstream/$BASE" \
		|| die "$BASE has local commits; fix by hand (git log upstream/$BASE..$BASE)"
	if [ "$DRY" = 1 ]; then
		log "dry-run: would fast-forward $BASE $(short "$main_before")..$(short "$target")"
		git reset --quiet --hard "$main_before"
	else
		git push --quiet origin "$BASE" || die "push $BASE failed"
		log "$BASE fast-forwarded $(short "$main_before")..$(short "$target")"
	fi
fi

# --------------------------------------------------------------- branch ---
git rev-parse --verify --quiet "origin/$BRANCH" >/dev/null \
	|| { log "no $BRANCH on the fork; nothing else to do"; exit 0; }

git checkout --quiet -B "$BRANCH" "origin/$BRANCH" || die "checkout $BRANCH failed"
branch_before=$(git rev-parse HEAD)

# An orphaned branch has no merge base and cannot be rebased; that is a
# rewrite-by-hand situation, not something a cron job should guess at.
base=$(git merge-base HEAD "$target" 2>/dev/null) \
	|| die "$BRANCH shares no history with upstream/$BASE; rebuild it by hand"

if [ "$base" = "$target" ]; then
	log "$BRANCH already rebased onto $(short "$target")"
	exit 0
fi

git rebase --quiet --onto "$target" "$base" "$BRANCH" \
	|| { git rebase --abort 2>/dev/null || true; die "rebase of $BRANCH onto $(short "$target") conflicted; resolve by hand"; }

# The branch is a packaging patch and nothing else. If a rebase ever drags in
# upstream files, stop: a force-push would rewrite someone else's work.
if git diff --name-only "$target"...HEAD | grep -qv "^$OWNERPATH"; then
	log "branch touches files outside $OWNERPATH:"
	git diff --name-only "$target"...HEAD | grep -v "^$OWNERPATH" | tee -a "$LOGFILE"
	git checkout --quiet "$base" 2>/dev/null || true
	die "refusing to force-push $BRANCH"
fi

git merge-base --is-ancestor "$target" HEAD \
	|| die "rebase did not land on $(short "$target")"

if [ "$DRY" = 1 ]; then
	log "dry-run: would force-push $BRANCH $(short "$branch_before")..$(git rev-parse --short HEAD) onto $(short "$target")"
	exit 0
fi

git push --quiet --force-with-lease origin "$BRANCH" || die "force-push $BRANCH failed"
log "$BRANCH rebased onto $(short "$target"): $(short "$branch_before")..$(git rev-parse --short HEAD)"