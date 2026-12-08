# shellcheck shell=bash
#
# kb update: moves this checkout to a newer release of KataBrain and the
# running brain and agent with it, or puts everything back.
#
#   ./kb update                 the newest release, after showing its note
#   ./kb update --to vX.Y.Z     a given release
#   ./kb update --check         what is available, changing nothing
#   ./kb update --routine-only  apply only a release labeled routine (the nightly job)
#   ./kb update schedule [HH:MM] / unschedule
#
# Releases of this repository are the only update path: Gbrain and OpenClaw
# never update themselves, and every pin moves together in versions.env.
#
# An update runs in three phases, each with the code of the release it
# belongs to: this checkout takes a backup and switches to the target; the
# target's kb starts everything and checks it; if that fails, the previous
# release's kb restores the backup and starts everything again. Gbrain's
# migrations only go forward, so restoring the backup is the only real undo.
# Every release keeps `kb update --continue STATE` and `kb update --rollback
# STATE` with these meanings, since an older release's kb hands over to them.

kb_cmd_update() {
  local to="" check=0 routine=0 yes=0
  case "${1:-}" in
    schedule) shift; kb_update_schedule "${1:-04:30}"; return ;;
    unschedule) kb_load_settings; kb_schedule_remove update; ok "nightly updates unscheduled"; return ;;
    --continue) shift; kb_update_continue "${1:-}"; return ;;
    --rollback) shift; kb_update_rollback "${1:-}"; return ;;
  esac
  while (( $# )); do
    case "$1" in
      --to) to="${2:-}"; shift 2 || die "--to needs a release tag" ;;
      --check) check=1; shift ;;
      --routine-only) routine=1; yes=1; shift ;;
      --yes) yes=1; shift ;;
      *) die "usage: ./kb update [--to TAG] [--check] [--routine-only] [--yes] | schedule [HH:MM] | unschedule" ;;
    esac
  done
  kb_update_start "$to" "$check" "$routine" "$yes"
}

kb_git() { git -C "$KB_ROOT" "$@"; }

# kb_release_field <ref> <key>: a field of release.env at that ref.
kb_release_field() {
  kb_git show "$1:release.env" 2>/dev/null | sed -n "s/^$2=//p" | head -n 1
}

kb_current_release() {
  kb_git describe --tags --exact-match HEAD 2>/dev/null || kb_git rev-parse --short HEAD
}

kb_newest_release() {
  kb_git tag -l 'v[0-9]*' --sort=-v:refname | grep -Ev -- '-(dev|rc|beta)' | head -n 1
}

kb_update_start() {
  local to="$1" check="$2" routine="$3" yes="$4"
  kb_brain_prepare
  kb_git rev-parse --git-dir >/dev/null 2>&1 || die "$KB_ROOT is not a git checkout; kb update follows releases of the repository"
  kb_git fetch --quiet --tags origin 2>/dev/null || warn "could not reach the repository; using the releases already fetched"

  local current target label note
  current="$(kb_current_release)"
  target="${to:-$(kb_newest_release)}"
  [[ -n "$target" ]] || { ok "no release published yet"; return 0; }
  kb_git rev-parse --verify --quiet "$target^{commit}" >/dev/null || die "no release $target"
  if [[ "$(kb_git rev-parse "$target^{commit}")" == "$(kb_git rev-parse HEAD)" ]]; then
    ok "already on $target"
    return 0
  fi
  # Forward only: without --to, a checkout that is not behind the newest
  # release (a newer release, or development past it) stays where it is.
  if [[ -z "$to" ]] && ! kb_git merge-base --is-ancestor HEAD "$target"; then
    ok "$current is not behind $target, the newest release"
    return 0
  fi
  # Gbrain's migrations only go forward, and a gateway older than its plugins
  # fails; neither pin may go back, even with --to.
  local pin pinned
  for pin in GBRAIN_VERSION OPENCLAW_VERSION; do
    pinned="$(kb_git show "$target:versions.env" 2>/dev/null | sed -n "s/^$pin=//p" | head -n 1)"
    if [[ -n "$pinned" ]] && kb_version_newer "${!pin}" "$pinned"; then
      die "$target pins $pin=$pinned, older than the ${!pin} running now; going back means restoring an older backup: ./kb restore"
    fi
  done
  label="$(kb_release_field "$target" KB_RELEASE_LABEL)"
  note="$(kb_release_field "$target" KB_RELEASE_NOTE)"
  [[ "$label" == routine ]] || label=attention
  step "Release $target ($label), from $current"
  say "  ${note:-no note}"
  printf '%s %s\n' "$target" "$label" > "$KB_CONFIG_DIR/update.available"
  if (( check )); then
    next "./kb update$([[ -n "$to" ]] && printf ' --to %s' "$to")"
    return 0
  fi
  if (( routine )) && [[ "$label" != routine ]]; then
    say "  needs your attention, so it is not applied unattended"
    next "./kb update  when you have read the note"
    return 0
  fi
  [[ -z "$(kb_git status --porcelain --untracked-files=no)" ]] ||
    die "this checkout has local changes; commit or stash them first (git -C $KB_ROOT status)"
  if (( ! yes )); then
    confirm "Update to $target (a backup is taken first)" || die "nothing changed"
  fi

  step "Backing up before the update"
  kb_self backup || die "the backup failed, so nothing was updated"
  local backup
  backup="$(cut -d' ' -f2- "$KB_CONFIG_DIR/backup.last")"

  local state="$KB_CONFIG_DIR/update.state"
  {
    printf 'FROM_REF=%s\n' "$(kb_git rev-parse HEAD)"
    printf 'FROM_BRANCH=%s\n' "$(kb_git symbolic-ref --short -q HEAD || true)"
    printf 'FROM=%s\n' "$current"
    printf 'TO=%s\n' "$target"
    printf 'BACKUP=%s\n' "$backup"
  } > "$state"

  step "Switching this checkout to $target"
  kb_git switch --quiet --detach "$target" || die "could not check out $target; nothing else changed"
  # From here on the target's own kb continues, so each release's steps run
  # with that release's code.
  exec "$KB_ROOT/kb" update --continue "$state"
}

kb_update_state() { sed -n "s/^$2=//p" "$1" | head -n 1; }

kb_update_continue() {
  local state="$1"
  [[ -f "$state" ]] || die "no update in progress"
  local target
  target="$(kb_update_state "$state" TO)"
  step "Starting KataBrain $target"
  # The settings as the previous release wrote them: this release may add keys
  # that release refuses to read, and a rollback runs its code.
  cp -p "$KB_SETTINGS" "$KB_CONFIG_DIR/settings.before-update" 2>/dev/null || true
  # v0.3.0 replaced AlphaClaw: kb up starts a fresh agent in place of an
  # AlphaClaw one, now that the backup above holds it (and a rollback restores it).
  if KB_REPLACE_LEGACY_AGENT=1 kb_self up && kb_update_verify; then
    kb_self client refresh || warn "could not refresh the terminals' skills: ./kb client refresh"
    rm -f "$state" "$KB_CONFIG_DIR/update.available" "$KB_CONFIG_DIR/update.failed" "$KB_CONFIG_DIR/settings.before-update"
    printf '%s %s\n' "$(date +%s)" "$target" > "$KB_CONFIG_DIR/update.last"
    ok "updated to $target"
    next "./kb status"
    return 0
  fi
  warn "the update to $target failed; putting the previous release back"
  if [[ -f "$KB_CONFIG_DIR/settings.before-update" ]]; then
    mv "$KB_CONFIG_DIR/settings.before-update" "$KB_SETTINGS"
  fi
  local from_ref from_branch
  from_ref="$(kb_update_state "$state" FROM_REF)" from_branch="$(kb_update_state "$state" FROM_BRANCH)"
  if [[ -n "$from_branch" ]]; then kb_git switch --quiet "$from_branch" || from_branch=""; fi
  if [[ -z "$from_branch" ]]; then
    kb_git switch --quiet --detach "$from_ref" ||
      die "could not check out the previous release ($from_ref); run: git -C $KB_ROOT switch --detach $from_ref && ./kb update --rollback $state"
  fi
  exec "$KB_ROOT/kb" update --rollback "$state"
}

# After `kb up`: the brain healthy and its self-check able to run, and the
# agent's too. A degraded finding is reported, not treated as failure: right
# after a start, doctor may still be waiting for the first sync.
kb_update_verify() {
  kb_brain_prepare
  [[ "$(kb_brain_health)" == healthy ]] || { warn "the brain is not healthy"; return 1; }
  local rc=0
  kb_compose exec -T gbrain gbrain-selfcheck >/dev/null 2>&1 || rc=$?
  (( rc == 0 || rc == 1 )) || { warn "the brain's self-check could not run (exit $rc)"; return 1; }
  if kb_agent_enabled; then
    rc=0
    kb_compose exec -T agent agent-selfcheck >/dev/null 2>&1 || rc=$?
    (( rc == 0 || rc == 1 )) || { warn "the agent's self-check could not run (exit $rc)"; return 1; }
  fi
  ok "brain healthy and self-checks running"
}

kb_update_rollback() {
  local state="$1"
  [[ -f "$state" ]] || die "no update to roll back"
  local backup from target
  backup="$(kb_update_state "$state" BACKUP)" from="$(kb_update_state "$state" FROM)" target="$(kb_update_state "$state" TO)"
  step "Rolling back to $from"
  kb_brain_prepare
  kb_backup_exists "$backup" || die "the pre-update backup $backup is missing; restore another one with ./kb restore"
  kb_self restore --yes "$backup" || die "restoring $backup failed; try it by hand: ./kb restore $backup"
  kb_self up || die "the previous release did not start after the restore; ./kb doctor"
  rm -f "$state"
  printf '%s %s\n' "$(date +%s)" "$target" > "$KB_CONFIG_DIR/update.failed"
  ok "rolled back to $from with the backup taken before the update"
  warn "the update to $target did not work here; the state it left is in the safety backup restore took"
  next "./kb doctor"
  return 1
}

kb_update_schedule() {
  local at="$1" hour minute
  [[ "$at" =~ ^([01]?[0-9]|2[0-3]):([0-5][0-9])$ ]] || die "the time must be HH:MM"
  hour=$(( 10#${at%%:*} )) minute=$(( 10#${at##*:} ))
  kb_load_settings
  if [[ "$(uname -s)" == Darwin ]]; then
    kb_schedule_launchd update \
      "<key>StartCalendarInterval</key><dict><key>Hour</key><integer>$hour</integer><key>Minute</key><integer>$minute</integer></dict>" \
      update --routine-only
  else
    command -v systemctl >/dev/null && systemctl --user show-environment >/dev/null 2>&1 ||
      die "no systemd user session here; run $KB_ROOT/kb update --routine-only nightly from your scheduler of choice"
    kb_schedule_systemd update "OnCalendar=*-*-* $(printf '%02d:%02d' "$hour" "$minute"):00" update --routine-only
  fi
  ok "routine releases applied every night at $(printf '%02d:%02d' "$hour" "$minute"); attention releases wait for you"
  next "./kb update --check"
}
