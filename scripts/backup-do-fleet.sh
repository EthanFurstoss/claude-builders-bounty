#!/usr/bin/env bash
#
# backup-do-fleet.sh
# Backs up every DigitalOcean droplet in the fleet to ~/do-backup/<droplet-name>/
# BEFORE the fleet is destroyed. Run from your Mac. Requires SSH key access as
# root to each droplet.
#
# Design goal: NEVER report success unless the backup is actually complete and
# verifiable. A backup script that precedes a destroy is only useful if you can
# trust its final verdict — so every remote capture, every rsync, and every
# archive is checked, and the "safe to destroy" guidance prints ONLY on a
# fully clean run.
#
# Usage:   chmod +x backup-do-fleet.sh && ./backup-do-fleet.sh
#          ./backup-do-fleet.sh --check     # reachability preflight only, no data pulled
#
set -uo pipefail

BACKUP_ROOT="${BACKUP_ROOT:-$HOME/do-backup}"
RUN_TS="$(date +%Y%m%d-%H%M%S)"
LOG_FILE="$BACKUP_ROOT/backup-$RUN_TS.log"
SSH_OPTS="-o StrictHostKeyChecking=accept-new -o ConnectTimeout=10 -o BatchMode=yes"

# name:ip for every droplet in the account (as of 2026-07-13)
DROPLETS=(
  "mark-ceo:143.110.231.132"
  "cheryl-coo:143.198.104.162"
  "andy-manager-a:146.190.149.195"
  "bowie-manager-b:146.190.157.156"
  "isaac-improvement:64.23.164.201"
  "scott-scout:159.223.201.78"
  "OpenClaw1:146.190.137.15"
  "OpenClawOne:137.184.41.212"
)

CHECK_ONLY=0
[ "${1:-}" = "--check" ] && CHECK_ONLY=1

# Failures collected across the whole run. If this is non-empty at the end,
# the fleet is NOT safe to destroy.
FAILED=()

# ---------------------------------------------------------------------------
# Logging: everything goes to stdout AND the run log.
# ---------------------------------------------------------------------------
mkdir -p "$BACKUP_ROOT"
: > "$LOG_FILE"
log() { printf '%s\n' "$*" | tee -a "$LOG_FILE" >&2; }

# ---------------------------------------------------------------------------
# ssh exit codes: 255 == connection/transport failure (real problem).
# Any other non-zero == the *remote command* returned non-zero, which is fine
# for informational captures (e.g. `crontab -l` with no crontab returns 1).
# ---------------------------------------------------------------------------

# capture <name> <ip> <dest-file> <remote-cmd...>
# Runs a remote command, stores stdout in dest-file, and flags ONLY genuine
# connection failures (ssh 255). Returns non-zero on connection failure.
capture() {
  local name="$1" ip="$2" dest="$3"; shift 3
  local rc
  ssh $SSH_OPTS "root@$ip" "$*" > "$dest" 2>>"$LOG_FILE"
  rc=$?
  if [ $rc -eq 255 ]; then
    log "    ✗ connection failed while capturing $(basename "$dest")"
    FAILED+=("$name: capture $(basename "$dest") (ssh transport)")
    return 1
  fi
  return 0
}

# sync_dir <name> <ip> <remote-path> <dest> [extra rsync args...]
# rsync exit 0 == ok, 24 == files vanished during transfer (benign for live
# systems). Anything else is a real failure and is flagged.
sync_dir() {
  local name="$1" ip="$2" remote="$3" dest="$4"; shift 4
  local rc
  mkdir -p "$dest"
  rsync -az -e "ssh $SSH_OPTS" "$@" "root@$ip:$remote" "$dest" >>"$LOG_FILE" 2>&1
  rc=$?
  if [ $rc -eq 0 ] || [ $rc -eq 24 ]; then
    return 0
  fi
  log "    ✗ rsync $remote failed (exit $rc)"
  FAILED+=("$name: rsync $remote (exit $rc)")
  return 1
}

# ---------------------------------------------------------------------------
# Reachability preflight for the WHOLE fleet up front, so you learn about a
# dead key/host before waiting through seven good backups.
# ---------------------------------------------------------------------------
log "=== DigitalOcean fleet backup -> $BACKUP_ROOT ==="
log "    run $RUN_TS  |  log: $LOG_FILE"
log ""
log "▶ Preflight: checking SSH reachability for all ${#DROPLETS[@]} droplets..."
UNREACHABLE=()
for entry in "${DROPLETS[@]}"; do
  NAME="${entry%%:*}"; IP="${entry##*:}"
  if ssh $SSH_OPTS "root@$IP" "true" 2>>"$LOG_FILE"; then
    log "    ✓ $NAME ($IP)"
  else
    log "    ✗ $NAME ($IP) — unreachable"
    UNREACHABLE+=("$NAME ($IP)")
  fi
done

if [ ${#UNREACHABLE[@]} -gt 0 ]; then
  log ""
  log "⚠ ${#UNREACHABLE[@]} droplet(s) unreachable. Fix SSH/network before backing up:"
  for u in "${UNREACHABLE[@]}"; do log "    - $u"; done
  # Unreachable hosts are hard failures for the run's verdict.
  for u in "${UNREACHABLE[@]}"; do FAILED+=("$u: unreachable (preflight)"); done
fi

if [ "$CHECK_ONLY" -eq 1 ]; then
  log ""
  if [ ${#UNREACHABLE[@]} -eq 0 ]; then
    log "✓ Preflight OK — all droplets reachable."
    exit 0
  else
    exit 1
  fi
fi

# ---------------------------------------------------------------------------
# Per-droplet backup.
# ---------------------------------------------------------------------------
for entry in "${DROPLETS[@]}"; do
  NAME="${entry%%:*}"
  IP="${entry##*:}"
  DEST="$BACKUP_ROOT/$NAME"

  log ""
  log "──────────────────────────────────────────────"
  log "▶ $NAME ($IP)"
  log "──────────────────────────────────────────────"

  # Skip hosts that failed preflight — they're already recorded as failures.
  if printf '%s\n' "${UNREACHABLE[@]:-}" | grep -qxF "$NAME ($IP)"; then
    log "  ✗ Skipping — failed reachability preflight."
    continue
  fi

  mkdir -p "$DEST/system-info"

  # 1. System state snapshots (for rebuilding later)
  log "  • Capturing system state..."
  capture "$NAME" "$IP" "$DEST/system-info/packages.txt"          "dpkg --get-selections"
  capture "$NAME" "$IP" "$DEST/system-info/crontab-root.txt"      "crontab -l 2>/dev/null || true"
  capture "$NAME" "$IP" "$DEST/system-info/services-enabled.txt"  "systemctl list-unit-files --state=enabled"
  capture "$NAME" "$IP" "$DEST/system-info/host-info.txt"         "cat /etc/os-release; echo; uname -a; echo; df -h"
  capture "$NAME" "$IP" "$DEST/system-info/listening-ports.txt"   "ss -tlnp || true"

  # 2. Docker inventory + volume export (if docker exists)
  if ssh $SSH_OPTS "root@$IP" "command -v docker >/dev/null 2>&1"; then
    log "  • Docker found — exporting container inventory and volumes..."
    capture "$NAME" "$IP" "$DEST/system-info/docker-containers.txt" \
      "docker ps -a --format '{{.Names}}\t{{.Image}}\t{{.Status}}'"
    capture "$NAME" "$IP" "$DEST/system-info/docker-volumes.txt" "docker volume ls -q"
    mkdir -p "$DEST/docker-volumes"

    while IFS= read -r vol; do
      [ -z "$vol" ] && continue
      log "    - volume: $vol"
      archive="$DEST/docker-volumes/${vol}.tar.gz"
      # Stream the volume as a gzipped tar over ssh.
      ssh $SSH_OPTS "root@$IP" \
        "docker run --rm -v ${vol}:/vol:ro alpine tar -czf - -C /vol ." \
        > "$archive" 2>>"$LOG_FILE"
      rc=$?
      # Verify: ssh succeeded AND the archive is a valid, non-empty gzip stream.
      if [ $rc -ne 0 ]; then
        log "      ✗ export failed (ssh/docker exit $rc)"
        FAILED+=("$NAME: docker volume $vol (exit $rc)")
      elif [ ! -s "$archive" ]; then
        log "      ✗ export produced an empty archive"
        FAILED+=("$NAME: docker volume $vol (empty archive)")
      elif ! gzip -t "$archive" 2>>"$LOG_FILE"; then
        log "      ✗ archive is corrupt (failed gzip integrity check)"
        FAILED+=("$NAME: docker volume $vol (corrupt archive)")
      else
        log "      ✓ $vol ($(du -h "$archive" | cut -f1))"
      fi
    done < "$DEST/system-info/docker-volumes.txt"
  fi

  # 3. File sync — the actual data. EVERY path is checked, not just /root.
  log "  • Rsyncing /root ..."
  sync_dir "$NAME" "$IP" "/root/" "$DEST/root/" \
    --exclude='.cache' --exclude='.npm' --exclude='node_modules'

  log "  • Rsyncing /home ..."
  sync_dir "$NAME" "$IP" "/home/" "$DEST/home/" \
    --exclude='.cache' --exclude='node_modules'

  log "  • Rsyncing /etc ..."
  sync_dir "$NAME" "$IP" "/etc/" "$DEST/etc/"

  log "  • Rsyncing /opt ..."
  sync_dir "$NAME" "$IP" "/opt/" "$DEST/opt/"

  log "  • Rsyncing /srv ..."
  sync_dir "$NAME" "$IP" "/srv/" "$DEST/srv/"

  # 4. Per-droplet manifest + size summary (aids independent verification).
  ( cd "$DEST" && find . -type f -printf '%s\t%p\n' 2>/dev/null | sort ) \
    > "$DEST/MANIFEST.txt"
  FILE_COUNT=$(grep -c . "$DEST/MANIFEST.txt" 2>/dev/null || echo 0)
  SIZE=$(du -sh "$DEST" 2>/dev/null | cut -f1)
  log "  ✓ $NAME backed up ($SIZE, $FILE_COUNT files)"
done

# ---------------------------------------------------------------------------
# Verdict.
# ---------------------------------------------------------------------------
log ""
log "=============================================="
log "BACKUP COMPLETE"
log "=============================================="
du -sh "$BACKUP_ROOT"/*/ 2>/dev/null | tee -a "$LOG_FILE" >&2
log ""

if [ ${#FAILED[@]} -gt 0 ]; then
  log "⚠ ${#FAILED[@]} FAILURE(S) — do NOT destroy any droplet until resolved:"
  printf '   %s\n' "${FAILED[@]}" | tee -a "$LOG_FILE" >&2
  log ""
  log "Re-run the script after fixing; it is safe to run repeatedly (rsync is incremental)."
  exit 1
fi

log "✓ All ${#DROPLETS[@]} droplets backed up — every step verified, no failures."
log ""
log "VERIFY MANUALLY before destroying anything (do not trust this message alone):"
log "  • Spot-check real data landed:"
log "      ls -la ~/do-backup/mark-ceo/root/"
log "      find ~/do-backup/mark-ceo -maxdepth 3 -iname '*openclaw*'"
log "  • Confirm each droplet's manifest is non-trivial:"
log "      for d in ~/do-backup/*/; do printf '%s: ' \"\$d\"; wc -l < \"\$d/MANIFEST.txt\"; done"
log "  • Confirm docker volume archives are all valid gzip:"
log "      find ~/do-backup -name '*.tar.gz' -exec gzip -t {} \\; && echo 'all archives OK'"
log ""
log "ONLY after those checks pass, destroy in the DO dashboard:"
log "  each droplet -> Destroy -> 'Destroy this Droplet'"
log "  (Destroy, not power off — powered-off droplets still bill at full rate.)"
exit 0
