#!/usr/bin/env bash
# Pull deploy: run from cron on a host GitHub cannot reach. For every line of
# ~/.pull-deploy/sites it fetches a build branch (published by build-branch.yml)
# and, when it changed, updates the target folder. See README.md, "Pull deploy".
#
# ~/.pull-deploy/sites, one site per line (# starts a comment):
#   OWNER/REPO  BRANCH  TARGET_DIR  [COMMAND...]
#   Raphtildai/portfolio-react  deploy  repositories/portfolio-react/build
#   Raphtildai/some-node-app    deploy  apps/some-node-app  mkdir -p tmp && touch tmp/restart.txt
# TARGET_DIR is relative to the home folder. COMMAND (optional) runs in TARGET_DIR
# after each update, e.g. to restart a Passenger app.
#
# ~/.pull-deploy/token (optional, chmod 600): a read-only GitHub token, needed for
# private repositories. It is passed to git through a credential helper, never on a
# command line. Whitespace in the file (a pasted line break, a browser terminal's
# carriage return) is ignored.
#
# What an update does: files in the new build are written, files the previous build
# had and the new one does not are removed, and every other file in TARGET_DIR
# (.well-known/, .env, uploads, files from before the first pull) is left alone.
# Git's own data lives in ~/.pull-deploy/repos, outside the web root.
set -uo pipefail

DIR="${PULL_DEPLOY_DIR:-$HOME/.pull-deploy}"
BASE="${PULL_DEPLOY_GIT_BASE:-https://github.com}"   # overridable for testing
SITES="$DIR/sites"
LOG="$DIR/log"
mkdir -p "$DIR/repos"

# Shared hosts (CloudLinux) count every thread toward the account's process limit, and git
# would start one thread per CPU core (dozens on a shared server) to fetch, check out and
# pack. Alongside the account's running apps that can exhaust the limit, so: one thread,
# low priority, no automatic gc.
git() {
  nice -n 15 git -c pack.threads=1 -c index.threads=1 -c core.preloadIndex=false \
    -c checkout.workers=1 -c gc.auto=0 -c pack.windowMemory=64m "$@"
}

log() { printf '%s %s\n' "$(date '+%F %T')" "$*" >> "$LOG"; }

# One run at a time: cron may start the next before a slow fetch finishes.
exec 9>"$DIR/lock"
flock -n 9 || exit 0

[ -f "$SITES" ] || { log "no $SITES"; exit 0; }

# The token is read by the credential helper at fetch time, so it never appears in ps.
creds=()
if [ -s "$DIR/token" ]; then
  creds=(-c "credential.helper=" -c "credential.helper=!f() { echo username=x-access-token; printf 'password=%s\n' \"\$(tr -d '[:space:]' < '$DIR/token')\"; }; f")
fi

status=0
while read -r repo branch target cmd; do
  case "$repo" in ""|\#*) continue ;; esac
  if [ -z "${branch:-}" ] || [ -z "${target:-}" ]; then
    log "skipped malformed line: $repo $branch $target"; status=1; continue
  fi
  case "${target%/}" in
    ""|.|..|/*|*..*|public_html)
      log "$repo: refusing target '$target' (give the site a folder of its own, relative to home)"; status=1; continue ;;
  esac

  gitdir="$DIR/repos/${repo//\//__}--$branch.git"
  work="$HOME/${target%/}"
  [ -d "$gitdir" ] || git init -q --bare "$gitdir"

  if ! out=$(GIT_TERMINAL_PROMPT=0 git "${creds[@]}" --git-dir="$gitdir" fetch -q --depth 1 --no-tags \
        "$BASE/$repo.git" "+refs/heads/$branch:refs/heads/$branch" 2>&1); then
    log "$repo: fetch of $branch failed: $(printf '%s' "$out" | tr '\n' ' ' | sed 's/x-access-token:[^@]*@/***@/g')"
    status=1; continue
  fi

  new=$(git --git-dir="$gitdir" rev-parse "refs/heads/$branch")
  old=$(cat "$gitdir/deployed" 2>/dev/null || true)
  [ "$new" = "$old" ] && continue

  mkdir -p "$work"
  # The index (kept in $gitdir) remembers what the last build put there, so files dropped
  # from the build are removed and untracked files are never touched.
  if ! out=$(git --git-dir="$gitdir" --work-tree="$work" read-tree --reset -u "$new" 2>&1); then
    log "$repo: update of $target failed: $(printf '%s' "$out" | tr '\n' ' ')"; status=1; continue
  fi
  printf '%s\n' "$new" > "$gitdir/deployed"
  log "$repo: deployed $(git --git-dir="$gitdir" log -1 --format=%s "$new") to $target"

  if [ -n "${cmd:-}" ]; then
    if out=$(cd "$work" && bash -c "$cmd" 2>&1); then
      log "$repo: ran: $cmd"
    else
      log "$repo: command failed: $cmd: $(printf '%s' "$out" | tr '\n' ' ' | cut -c1-500)"; status=1
    fi
  fi
  # Old builds are unreachable after a force push; drop them so the folder stays small.
  git --git-dir="$gitdir" reflog expire --expire=now --all 2>/dev/null
  git --git-dir="$gitdir" gc -q --prune=now 2>/dev/null
done < "$SITES"

# Keep the log short.
if [ -f "$LOG" ] && [ "$(wc -l < "$LOG")" -gt 1000 ]; then
  tail -n 500 "$LOG" > "$LOG.tmp" && mv "$LOG.tmp" "$LOG"
fi
exit $status
