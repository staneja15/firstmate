#!/usr/bin/env bash
# Enter away mode and run the sub-supervisor daemon in a harness-tracked
# foreground process when one is not already alive.
#
# Usage: fm-afk-start.sh
#   Refuses with exit 3 and changes nothing while this home holds a standing
#   away-mode refusal (fm_afk_refuse_if_standing). Otherwise sets state/.afk
#   (mode preserved on refresh, see fm_afk_flag_write) unless
#   FM_AFK_STATE_PREPARED=1, checks state/.supervise-daemon.lock, and:
#     - prints "afk: daemon already running pid=<pid>" then exits 0 when that
#       lock is held by a live daemon (a REFRESH: no stale-artifact clear);
#     - otherwise clears prior-session delivery caches and per-task markers
#       (fm_afk_clear_stale_artifacts) for a direct, non-prepared start, then
#       execs bin/fm-supervise-daemon.sh in the foreground. A prepared start was
#       already cleared transactionally by bin/fm-afk-launch.sh.
#
# This file is sourceable: its BASH_SOURCE guard keeps main from running, while
# exposing the daemon-lock helpers and fm_afk_clear_stale_artifacts. Sourcing it
# enables nounset and errexit; callers that need different shell options must
# restore them explicitly.
#
# This is the COMMON daemon entry for every backend. HOW it becomes a tracked
# background process differs by harness/backend and is owned elsewhere:
#   - Harnesses with a native in-pane tracked-background tool (e.g. claude, grok)
#     run this directly via that tool, so the daemon inherits the captain pane's
#     env and auto-discovers it.
#   - Harnesses with NO native background mechanism (e.g. pi) run this THROUGH
#     bin/fm-afk-launch.sh, which creates a non-visible tracked terminal per
#     backend (herdr tab/workspace, tmux detached session) and passes the
#     captain pane in as FM_SUPERVISOR_TARGET so injection targets it, not the
#     daemon's own new pane.
# Do not wrap this in `nohup ... &`: Codex/herdr can reap fire-and-forget shell
# children after the tool call returns, while a tracked background terminal stays
# attached and has a real lifecycle.
set -eu

FM_AFK_START_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$FM_AFK_START_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
FM_AFK_STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
FM_AFK_LOCK="$FM_AFK_STATE/.supervise-daemon.lock"
FM_AFK_DAEMON="$FM_AFK_START_DIR/fm-supervise-daemon.sh"

# shellcheck source=bin/fm-wake-lib.sh
. "$FM_AFK_START_DIR/fm-wake-lib.sh"

fm_afk_start_usage() {
  sed -n '2,16p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
}

# STANDING AWAY-MODE REFUSAL. A non-blank config/afk-refuse in this home refuses
# every away and quiet entry, and its non-blank lines are the reason. It exists
# because a captain instruction to stay out of away mode lived only in a backlog
# task body, which the /afk path never reads, so nothing enforced it.
# bin/fm-afk-launch.sh gates `enter`, `start`, and `start-native` on it, and
# fm_afk_start_main gates the direct daemon entry, each before touching any
# state. `stop` and `reconcile` are never gated, so a home can always come back.
# Absent or blank means no refusal, so an accident that names no reason never
# disables away mode. Present but unreadable refuses: a refusal may be recorded
# there, and the only safe reading of a gate that cannot be read is closed.
# The printed reason is bounded because it lands in a live pane, and an
# over-long reason ends with an explicit truncation marker naming the file.
# docs/configuration.md "Standing away-mode refusal" owns the operator contract.
FM_AFK_REFUSE_MAX_LINES=20

fm_afk_refuse_file() {
  printf '%s/afk-refuse' "${FM_CONFIG_OVERRIDE:-$FM_HOME/config}"
}

# Print the refusal reason and return 0 when a refusal stands; return 1 when not.
fm_afk_refusal_reason() {
  local file reason total status=0
  file=$(fm_afk_refuse_file)
  [ -e "$file" ] || return 1
  # grep exits 1 for "no non-blank lines" (no refusal) but 2 for an I/O or
  # permission error on a file that is present, which must refuse.
  reason=$(grep -v '^[[:space:]]*$' "$file" 2>/dev/null) || status=$?
  if [ "$status" -ge 2 ]; then
    printf '%s exists but could not be read (grep exit %s); away mode stays off until it is made readable or removed\n' \
      "$file" "$status"
    return 0
  fi
  [ -n "$reason" ] || return 1
  total=$(printf '%s\n' "$reason" | wc -l | tr -d '[:space:]')
  printf '%s\n' "$reason" | head -n "$FM_AFK_REFUSE_MAX_LINES"
  [ "$total" -le "$FM_AFK_REFUSE_MAX_LINES" ] || \
    printf '... (reason truncated after %s of %s lines; read %s in full)\n' \
      "$FM_AFK_REFUSE_MAX_LINES" "$total" "$file"
}

# Return 0 when away or quiet mode may be entered; print the refusal on stderr
# and return 1 when a standing refusal holds.
fm_afk_refuse_if_standing() {
  local reason
  reason=$(fm_afk_refusal_reason) || return 0
  {
    printf 'afk: REFUSED - away and quiet mode are disabled in this home by %s\n' "$(fm_afk_refuse_file)"
    printf '%s\n' "$reason" | sed 's/^/afk:   /'
    printf 'afk: nothing was changed. Remove that file to re-enable away and quiet mode.\n'
    printf 'afk: normal per-wake supervision is unaffected and stays available.\n'
  } >&2
  return 1
}

# Call only before a fresh daemon can produce state, never on a live refresh:
# timing is what proves these caches and episode clocks belong to a prior session.
# Durable wake-queue rows and classification positions must remain intact for
# replay and catch-all reconciliation by bin/fm-supervise-daemon.sh.
# .agents/skills/afk/SKILL.md "Stale-artifact lifecycle" owns the session contract.
fm_afk_clear_stale_artifacts() {  # <state-dir>
  local state=$1
  rm -f "$state/.subsuper-escalations" \
        "$state/.subsuper-escalations.since" \
        "$state/.subsuper-inject-wedged" \
        "$state/.subsuper-unknown-acked" \
        "$state"/.subsuper-stale-* \
        "$state"/.subsuper-reported-stale-* \
        "$state"/.subsuper-dialog-* \
        "$state"/.subsuper-paused-* \
        "$state"/.subsuper-pause-until-due-* 2>/dev/null
}

daemon_lock_owner() {
  local owner
  if [ -L "$FM_AFK_LOCK" ]; then
    owner=$(readlink "$FM_AFK_LOCK" 2>/dev/null) || return 1
    [ -n "$owner" ] || return 1
    case "$owner" in
      /*) printf '%s\n' "$owner" ;;
      *) printf '%s/%s\n' "$(dirname "$FM_AFK_LOCK")" "$owner" ;;
    esac
    return 0
  fi
  [ -d "$FM_AFK_LOCK" ] || return 1
  printf '%s\n' "$FM_AFK_LOCK"
}

daemon_pid_matches() {
  local pid=$1 owner=$2 identity current command
  identity=$(cat "$owner/pid-identity" 2>/dev/null || true)
  if [ -n "$identity" ]; then
    current=$(fm_pid_identity "$pid") || return 1
    [ "$current" = "$identity" ]
    return
  fi
  command=$(ps -p "$pid" -o command= 2>/dev/null || true)
  case "$command" in
    *"$FM_AFK_DAEMON"*|*"fm-supervise-daemon.sh"*) return 0 ;;
  esac
  return 1
}

daemon_lock_pid() {
  local owner
  owner=$(daemon_lock_owner) || return 1
  cat "$owner/pid" 2>/dev/null || true
}

daemon_lock_held_by_live_daemon() {
  local owner pid
  owner=$(daemon_lock_owner) || return 1
  pid=$(cat "$owner/pid" 2>/dev/null || true)
  fm_pid_alive "$pid" || return 1
  daemon_pid_matches "$pid" "$owner"
}

fm_afk_flag_write() {  # <state-dir> [mode]
  local state=$1 requested_mode=${2:-} lock="$1/.cursor-park-owner.lock" \
    pending attempt=0 status=1 mode
  mkdir -p "$state" || return 1
  [ ! -d "$state/.afk" ] || return 1
  # An explicit mode is a caller's deliberate request (a fresh /afk or /quiet
  # entry). Omitted means "just refresh" (an already-running daemon, or
  # recovery re-entering generically) and PRESERVES whatever mode is already
  # on disk via fm_afk_mode - which itself falls back to "away" when nothing
  # is on disk yet, so a genuinely fresh unspecified entry still defaults
  # away. This is what keeps a refresh from silently flipping a captain's
  # quiet mode back to away underneath them (kunchenguid/firstmate#2356).
  case "$requested_mode" in
    away|quiet) mode=$requested_mode ;;
    *) mode=$(fm_afk_mode "$state") ;;
  esac
  pending=$(mktemp "$state/.afk.pending.XXXXXX") || return 1
  { printf '%s\n' "$mode"; date '+%s'; } > "$pending" || { rm -f "$pending"; return 1; }
  while [ "$attempt" -lt 50 ]; do
    attempt=$((attempt + 1))
    if fm_lock_try_acquire "$lock"; then
      mv "$pending" "$state/.afk" && status=0
      fm_lock_release "$lock"
      rm -f "$pending" 2>/dev/null || true
      return "$status"
    fi
    [ "$attempt" -lt 50 ] && sleep 0.1
  done
  rm -f "$pending" 2>/dev/null || true
  return 1
}

fm_afk_start_main() {
  case "${1:-}" in
    '' ) ;;
    -h|--help) fm_afk_start_usage; return 0 ;;
    * ) echo "usage: $(basename "${BASH_SOURCE[1]:-fm-afk-start.sh}")" >&2; return 2 ;;
  esac

  # Before ANY mutation, including the state/.afk write below.
  fm_afk_refuse_if_standing || return 3

  mkdir -p "$FM_AFK_STATE"
  if [ "${FM_AFK_STATE_PREPARED:-0}" = 1 ]; then
    [ -f "$FM_AFK_STATE/.afk" ] || { echo "afk: launcher-prepared state is missing" >&2; return 1; }
  else
    fm_afk_flag_write "$FM_AFK_STATE" || { echo "afk: failed to write away-mode flag" >&2; return 1; }
  fi

  local pid
  pid=$(daemon_lock_pid 2>/dev/null || true)
  if daemon_lock_held_by_live_daemon; then
    echo "afk: daemon already running pid=$pid"
    return 0
  fi

  if fm_pid_alive "$pid" && [ -n "$pid" ]; then
    fm_lock_remove_path "$FM_AFK_LOCK" 2>/dev/null || true
  fi

  # Clear prior-session state before the new daemon can observe or produce it.
  if [ "${FM_AFK_STATE_PREPARED:-0}" != 1 ]; then
    fm_afk_clear_stale_artifacts "$FM_AFK_STATE"
  fi

  echo "afk: starting supervise daemon in foreground; keep this command as a tracked background session"
  exec "$FM_AFK_DAEMON"
}

# Run only when executed, not when sourced (tests source fm_afk_clear_stale_artifacts
# and the lock helpers directly).
if [ "${BASH_SOURCE[0]}" = "${0}" ]; then
  fm_afk_start_main "$@"
fi
