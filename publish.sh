#!/bin/bash
# Rebuilds the public site and uploads it to GitHub Pages: every 15 minutes on the Mac, or
# on demand from an Android phone (phone/setup.sh adds a home-screen button for it).
#
#   ./publish.sh              (a launch agent runs this every 15 minutes, see below)
#   DRY_RUN=1 ./publish.sh    builds everything and shows what would be committed and
#                             published, but changes no branch and pushes nothing
#
# BasketNews refuses requests from GitHub's servers, so the data has to be fetched
# here. Steps: take the publish lock, take any edits made on GitHub, run export.py, commit
# the recorded lineups / injury log to main, and publish ./site as a single fresh commit on
# the gh-pages branch, which GitHub Pages serves.
#
# Mac and phone can both run this, so publishing is guarded on GitHub itself:
# - The lock is a `publish-lock` branch, taken with an atomic compare-and-swap push
#   (--force-with-lease: only if it does not exist, or still holds the expired lock we saw).
#   Its commit says who holds it and until when (LOCK_MINUTES). Another device finding a
#   valid lock skips its run without downloading anything; an expired lock is taken over.
# - Before each push the lock must still be ours; gh-pages is pushed with a lease on the
#   commit seen at the start, so an older build can never replace a newer one.
# - History files merge by content (tools/merge_history.py via .gitattributes) and a run that
#   died mid-rebase is cleaned up first, so a leftover local commit cannot jam later runs.
# - A build that fails validation publishes only api/health.json on top of the current site.
#
# Background job:
#   install:  launchctl bootstrap gui/$(id -u) ~/Library/LaunchAgents/com.viliusjaz.fantasy-tracker.plist
#   remove:   launchctl bootout gui/$(id -u)/com.viliusjaz.fantasy-tracker
#   log:      ~/Library/Logs/fantasy-tracker.log
set -euo pipefail
cd "$(dirname "$0")"
# keep the caller's PATH (Termux on Android has its own); launchd on the Mac gives a minimal one
export PATH="/usr/local/bin:/opt/homebrew/bin:$PATH:/usr/bin:/bin:/usr/sbin:/sbin"

LOCK_REF=refs/heads/publish-lock
LOCK_MINUTES=10
EXPORT_CMD=${FT_EXPORT:-python3 export.py}   # tests put a stand-in here
DRY_RUN=${DRY_RUN:-}
LOCK_SHA=""
TMP="$(mktemp -d)"

say() { echo "$(date '+%H:%M:%S') [PUBLISH] $*"; }

device() {
  case "${PREFIX:-}" in
    *com.termux*) echo phone ;;
    *) if [ "$(uname)" = Darwin ]; then echo mac; else echo other; fi ;;
  esac
}

clock_of() {  # epoch seconds -> 13:38 (BSD date on the Mac, GNU / toybox date on Termux)
  date -r "$1" '+%H:%M' 2>/dev/null || date -d "@$1" '+%H:%M' 2>/dev/null || echo "$1"
}

cleanup() {
  release_lock
  rm -rf "$TMP"
}

acquire_lock() {
  local now current expect holder until lock_tree
  now=$(date +%s)
  current=$(git ls-remote origin "$LOCK_REF" | cut -f1)
  expect=""
  if [ -n "$current" ]; then
    git fetch -q origin "+$LOCK_REF:refs/ft/lock-seen"
    holder=$(git log -1 --format=%s refs/ft/lock-seen)
    until=$(echo "$holder" | sed -n 's/.* until \([0-9][0-9]*\).*/\1/p')
    holder=$(echo "$holder" | sed -n 's/^publish lock: \([^ ]*\) until.*/\1/p')
    if [ "${until:-0}" -gt "$now" ]; then
      say "skipped: ${holder:-another device} is publishing (lock until $(clock_of "$until"))"
      exit 0
    fi
    say "taking over an expired lock of ${holder:-another device} (it ended $(clock_of "${until:-0}"))"
    expect=$current
  fi
  lock_tree=$(git hash-object -w -t tree /dev/null)
  until=$((now + LOCK_MINUTES * 60))
  LOCK_SHA=$(git commit-tree "$lock_tree" -m "publish lock: $(device) until $until")
  if ! git push -q --force-with-lease="$LOCK_REF:$expect" origin "$LOCK_SHA:$LOCK_REF" 2>/dev/null; then
    LOCK_SHA=""
    say "skipped: another device took the lock a moment ago"
    exit 0
  fi
}

still_locked() {
  [ -z "$DRY_RUN" ] || return 0
  if [ "$(git ls-remote origin "$LOCK_REF" | cut -f1)" != "$LOCK_SHA" ]; then
    say "lost the publish lock (the run took over $LOCK_MINUTES minutes); nothing pushed"
    LOCK_SHA=""
    exit 1
  fi
}

release_lock() {
  if [ -n "$LOCK_SHA" ]; then
    git push -q --force-with-lease="$LOCK_REF:$LOCK_SHA" origin ":$LOCK_REF" 2>/dev/null || true
    LOCK_SHA=""
  fi
}

push_main() {
  if git push -q origin main 2>/dev/null; then
    return 0
  fi
  say "main changed on GitHub meanwhile; merging and pushing again"
  git pull -q --rebase --autostash origin main
  still_locked
  git push -q origin main
}

# The last good site with only api/health.json replaced: visitors keep the previous data,
# and the failure is visible without hiding when the data was last good.
# "-p <commit>" for a new site commit: the site now on GitHub, when this device has it and it is
# from today. A linked commit lets the push carry only the files that changed (about 0.2 MB
# instead of the whole 3 MB site: unrelated commits make git send everything). The chain starts
# over every day, so GitHub does not keep every version of every page for good.
pages_parent() {
  local seen=$1
  if [ -n "$seen" ] && git cat-file -e "$seen^{commit}" 2>/dev/null \
     && [ "$(git log -1 --format=%cd --date=format:%Y-%m-%d "$seen")" = "$(date +%Y-%m-%d)" ]; then
    printf -- '-p %s' "$seen"
  fi
}

publish_health_only() {
  local seen=$1 tree commit
  [ -f var/health.json ] && [ -n "$seen" ] || return 0
  git fetch -q origin "+refs/heads/gh-pages:refs/ft/pages-seen" || return 0
  [ "$(git rev-parse refs/ft/pages-seen)" = "$seen" ] || return 0
  export GIT_INDEX_FILE="$TMP/health-index"
  git read-tree refs/ft/pages-seen
  git update-index --add --cacheinfo "100644,$(git hash-object -w var/health.json),api/health.json"
  tree="$(git write-tree)"
  unset GIT_INDEX_FILE
  # shellcheck disable=SC2046
  commit="$(git commit-tree "$tree" $(pages_parent "$seen") -m "Site $(date '+%Y-%m-%d %H:%M') (build failed: health only)")"
  still_locked
  if git push -q --force-with-lease="refs/heads/gh-pages:$seen" origin "$commit:refs/heads/gh-pages"; then
    git update-ref refs/heads/gh-pages "$commit"
    say "published health.json only (the site itself is unchanged)"
  fi
}

# New files in data/ that a run wrote but never committed (it lost the lock, or failed after the
# build) and that another device has pushed since: git will not pull over them, and every later
# run stopped there (Nov 26 - Dec 11). GitHub's copy wins; the build rewrites what it needs to.
drop_pushed_leftovers() {
  local f
  git fetch -q origin main || return 0
  git ls-files --others --exclude-standard -z -- data | while IFS= read -r -d '' f; do
    if git cat-file -e "origin/main:$f" 2>/dev/null; then
      say "dropping $f: written here but never committed, and GitHub has it"
      rm -f -- "$f"
    fi
  done
}

lap() {  # how long each step took, for the summary at the end of a run
  local now
  now=$(date +%s)
  TIMES="$TIMES $1 $((now - LAP))s,"
  LAP=$now
}

main() {
  local log="$HOME/Library/Logs/fantasy-tracker.log" pages_seen tree commit fetch_pid=""
  T0=$(date +%s) LAP=$(date +%s) TIMES=""
  if [ -f "$log" ] && [ "$(wc -c < "$log")" -gt 1000000 ]; then : > "$log"; fi  # keep the log small
  echo "=== $(date '+%Y-%m-%d %H:%M:%S') $(device)${DRY_RUN:+ (dry run)}"
  trap cleanup EXIT

  # A run killed in the middle of a rebase would otherwise make every later pull fail.
  if [ -d "$(git rev-parse --git-path rebase-merge)" ] || [ -d "$(git rev-parse --git-path rebase-apply)" ]; then
    say "cleaning up an unfinished rebase from an earlier run"
    git rebase --abort || true
  fi
  git config merge.ft-history.name "JSON history merge (tools/merge_history.py)"
  git config merge.ft-history.driver "python3 tools/merge_history.py %O %A %B %P"
  # Uploads: buffer them so git can send one again when GitHub asks (with the 1 MB default a push
  # failed with "unable to rewind rpc post data" and then hung for 16 hours), and give up on a
  # transfer that stays under 1 KB/s for a minute: one run fails instead of blocking every later one.
  git config http.postBuffer 524288000
  git config http.lowSpeedLimit 1000
  git config http.lowSpeedTime 60

  if [ -z "$DRY_RUN" ]; then
    acquire_lock
    drop_pushed_leftovers
    git pull -q --rebase --autostash origin main
  fi
  pages_seen=$(git ls-remote origin refs/heads/gh-pages | cut -f1)
  # A device that has not seen the site another one published last (the phone, after the Mac)
  # cannot tell which files GitHub already has, and would upload the whole site (about 6 MB).
  # Fetching that site while the pages are built lets the push carry only what changed.
  if [ -z "$DRY_RUN" ] && [ -n "$pages_seen" ] && ! git cat-file -e "$pages_seen^{commit}" 2>/dev/null; then
    git fetch -q --no-tags origin "+refs/heads/gh-pages:refs/ft/pages-seen" 2>/dev/null &
    fetch_pid=$!
  fi
  lap sync

  export FT_DEVICE="${FT_DEVICE:-$(device)}"
  if ! $EXPORT_CMD; then
    say "build failed; the site stays as it was"
    if [ -n "$fetch_pid" ]; then kill "$fetch_pid" 2>/dev/null || true; wait "$fetch_pid" 2>/dev/null || true; fi
    if [ -z "$DRY_RUN" ]; then publish_health_only "$pages_seen"; fi
    exit 1
  fi
  lap build

  # The site goes up first, the history (data/) right after: the new pages do not wait
  # for the history commit. If that push fails, the commit stays local and goes up with
  # the next run.

  # site/ -> gh-pages without touching the working tree: build the commit from a
  # throwaway index, linked to the site on GitHub (see pages_parent).
  export GIT_INDEX_FILE="$TMP/index"
  git --work-tree=site add -A
  tree="$(git write-tree)"
  unset GIT_INDEX_FILE
  if [ -n "$DRY_RUN" ]; then
    echo "would publish site tree $tree ($(git ls-tree -r "$tree" | wc -l | tr -d ' ') files)"
    echo "would commit:"
    git status --short -- data leagues.json
    exit 0
  fi
  if [ -n "$fetch_pid" ]; then wait "$fetch_pid" || true; fi  # without it the push still works, just bigger
  # shellcheck disable=SC2046  # "-p <commit>" or nothing, as separate words
  commit="$(git commit-tree "$tree" $(pages_parent "$pages_seen") -m "Site $(date '+%Y-%m-%d %H:%M')")"
  still_locked
  git push -q --force-with-lease="refs/heads/gh-pages:$pages_seen" origin "$commit:refs/heads/gh-pages"
  git update-ref refs/heads/gh-pages "$commit"
  say "published $commit"
  lap upload

  git add data leagues.json
  if ! git diff --cached --quiet; then
    git commit -q -m "Record lineups and injuries"
  fi
  still_locked
  push_main
  lap history
  say "took $(( $(date +%s) - T0 ))s:${TIMES%,}"
}

# on one line, so bash has read it before `git pull` may rewrite this file
main "$@"; exit
