#!/usr/bin/env bash
# Shared memory headroom for the watchers. Source it, never run it.
# pingu_headroom_mb prints the lower of host MemAvailable and the headroom left under the
# MemoryMax of the Pingu server's systemd unit (limit minus working set, where the working set is
# memory.current without inactive file cache), in MB. With no MemoryMax set it is MemAvailable.
# pingu_cgroup_headroom_mb prints the cgroup figure alone, or nothing when there is no limit.
# Overridable (env): PINGU_SERVER_UNIT (default pingu-server.service) PINGU_SERVER_CGROUP_DIR (a cgroup v2 directory)

pingu_server_cgroup_dir() {
  if [ -n "${PINGU_SERVER_CGROUP_DIR:-}" ]; then printf '%s\n' "$PINGU_SERVER_CGROUP_DIR"; return; fi
  local unit="${PINGU_SERVER_UNIT:-pingu-server.service}" cg
  cg=$(systemctl --user show -p ControlGroup --value "$unit" 2>/dev/null)
  [ -n "$cg" ] && [ -d "/sys/fs/cgroup$cg" ] && printf '%s\n' "/sys/fs/cgroup$cg"
}

pingu_cgroup_headroom_mb() {
  local dir max cur inactive
  dir=$(pingu_server_cgroup_dir) || return 0
  [ -n "$dir" ] || return 0
  max=$(cat "$dir/memory.max" 2>/dev/null) || return 0
  [[ "$max" =~ ^[0-9]+$ ]] || return 0
  cur=$(cat "$dir/memory.current" 2>/dev/null) || return 0
  inactive=$(awk '$1 == "inactive_file" { print $2 }' "$dir/memory.stat" 2>/dev/null)
  awk -v max="$max" -v cur="$cur" -v ina="${inactive:-0}" 'BEGIN { h = max - (cur - ina); if (h < 0) h = 0; printf "%d\n", h / 1048576 }'
}

pingu_headroom_mb() {
  local host cg
  host=$(awk '/^MemAvailable/ { printf "%d", $2 / 1024 }' /proc/meminfo)
  cg=$(pingu_cgroup_headroom_mb)
  if [ -n "$cg" ] && [ "$cg" -lt "$host" ]; then printf '%s\n' "$cg"; else printf '%s\n' "$host"; fi
}
