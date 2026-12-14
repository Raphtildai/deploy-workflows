#!/usr/bin/env bash
# Process watchdog for a cPanel account, run from cron every minute. No terminal needed:
# it is installed and triggered from cPanel's File Manager and Cron Jobs pages.
#
# Every run:
#   - ends deploy and git processes stuck for over 10 minutes (pull-deploy.sh, git)
#   - when the account runs many threads (over RESCUE_WARN, default 35; cPanel accounts often allow 50), writes the list of
#     processes to ~/rescue-snapshots.txt, at most every 10 minutes, to show what uses them
#
# Rescue on demand: create an empty file named RESCUE in the home folder (File Manager ›
# + File). Within a minute every process of the account is stopped (apps, deploys, terminal
# sessions; never this script), the list is saved first, and the file is removed.
# Node apps under Passenger start again on their next visit.
#
# Cron (cPanel › Cron Jobs, "Once Per Minute"):
#   * * * * * bash $HOME/rescue.sh >/dev/null 2>&1
#
# Log: ~/rescue-log.txt   Process lists: ~/rescue-snapshots.txt
# RESCUE_DRY_RUN=1 lists what would be stopped without stopping anything.
set -u

WARN="${RESCUE_WARN:-35}"
STUCK_SEC="${RESCUE_STUCK_SEC:-600}"
TRIGGER="$HOME/RESCUE"
LOG="$HOME/rescue-log.txt"
SNAP="$HOME/rescue-snapshots.txt"
DRY="${RESCUE_DRY_RUN:-}"
did=$([ -n "$DRY" ] && echo "would stop" || echo "stopped")
me=$(id -un)

log() { printf '%s %s\n' "$(date '+%F %T')" "$*" >> "$LOG"; }

snapshot() {
  {
    echo "== $(date '+%F %T') $1"
    ps -u "$me" -o pid=,etimes=,nlwp=,rss=,args= --sort=-nlwp 2>/dev/null |
      awk '{ printf "pid %-7s up %6ss  threads %-4s mem %6.0fMB  ", $1, $2, $3, $4/1024; $1=$2=$3=$4=""; print substr($0, 5, 160) }' | head -40
    echo
  } >> "$SNAP"
}

# This script and the cron shell that started it are never stopped.
protected=" $$ $PPID "

stop() { # stop PID... : TERM, then KILL whatever is left after 5 seconds
  [ $# -gt 0 ] || return 0
  if [ -n "$DRY" ]; then log "dry run: would stop $*"; return 0; fi
  kill -TERM "$@" 2>/dev/null
  sleep 5
  kill -KILL "$@" 2>/dev/null
  return 0
}

threads=$(ps -L -u "$me" --no-headers 2>/dev/null | wc -l)

# 1. Rescue on demand.
if [ -e "$TRIGGER" ]; then
  rm -f "$TRIGGER"
  snapshot "RESCUE requested ($threads threads)"
  pids=$(ps -u "$me" -o pid= | awk -v p="$protected" 'index(p, " " $1 " ") == 0 { print $1 }')
  # shellcheck disable=SC2086
  stop $pids
  log "RESCUE: $did $(echo $pids | wc -w) processes ($threads threads before). Apps restart on their next visit."
  exit 0
fi

# 2. Stuck deploys.
stuck=$(ps -u "$me" -o pid=,etimes=,args= |
  awk -v s="$STUCK_SEC" -v p="$protected" 'index(p, " " $1 " ") == 0 && $2 > s && ($3 ~ /(^|\/)git$/ || $0 ~ /pull-deploy\.sh/) && $0 !~ /credential-cache--daemon/ { print $1 }')
if [ -n "$stuck" ]; then
  snapshot "stuck deploy ($threads threads)"
  # shellcheck disable=SC2086
  stop $stuck
  log "$did stuck deploy processes: $(echo $stuck)"
fi

# 3. Record what is running when the account is busy.
if [ "$threads" -gt "$WARN" ]; then
  last=$(stat -c %Y "$SNAP" 2>/dev/null || echo 0)
  if [ $(( $(date +%s) - last )) -ge 600 ]; then
    snapshot "busy: $threads threads"
    log "busy: $threads threads (list saved to rescue-snapshots.txt)"
  fi
fi

# Keep the files short.
for f in "$LOG" "$SNAP"; do
  if [ -f "$f" ] && [ "$(wc -l < "$f")" -gt 2000 ]; then tail -n 1000 "$f" > "$f.tmp" && mv "$f.tmp" "$f"; fi
done
exit 0
