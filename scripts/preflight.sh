#!/usr/bin/env bash
# Checks that this machine can run the local Aira-FMS stack.
# Read-only: it changes nothing. Exit code 1 if a blocking check fails.
set -u

MIN_FREE_GB=25      # free disk on the data volume (images, Colima VM disk, volumes)
MIN_RAM_GB=8        # total RAM on the host
MIN_COLIMA_MEM_GB=6 # memory to give the Colima VM for the full stack

fail=0
ok()   { printf '  [ok]   %s\n' "$1"; }
warn() { printf '  [warn] %s\n' "$1"; }
bad()  { printf '  [FAIL] %s\n' "$1"; fail=1; }

echo "Aira-FMS local preflight"

# Disk (macOS data volume if present, else /)
vol="/System/Volumes/Data"; [ -d "$vol" ] || vol="/"
free_kb=$(df -k "$vol" | awk 'NR==2{print $4}')
free_gb=$(( free_kb / 1024 / 1024 ))
if [ "$free_gb" -ge "$MIN_FREE_GB" ]; then ok "free disk on $vol: ${free_gb} GB (need ${MIN_FREE_GB})"
else bad "free disk on $vol: ${free_gb} GB (need at least ${MIN_FREE_GB})"; fi

# RAM
if [ "$(uname)" = "Darwin" ]; then ram_gb=$(( $(sysctl -n hw.memsize) / 1073741824 ))
else ram_gb=$(( $(awk '/MemTotal/{print $2}' /proc/meminfo) / 1024 / 1024 )); fi
if [ "$ram_gb" -ge "$MIN_RAM_GB" ]; then ok "host RAM: ${ram_gb} GB (need ${MIN_RAM_GB})"
else bad "host RAM: ${ram_gb} GB (need at least ${MIN_RAM_GB})"; fi
[ "$ram_gb" -le 8 ] && warn "8 GB host: plan a lite profile (no ClamAV, no Keycloak) or free memory first; the lite profile is not written yet"

# Tools
for t in docker colima k3d kubectl helm git; do
  if command -v "$t" >/dev/null 2>&1; then ok "$t installed"; else warn "$t not installed"; fi
done

# Container runtime
if docker info >/dev/null 2>&1; then ok "docker daemon reachable"; else warn "docker daemon not running (start Colima: make colima-up)"; fi

[ "$fail" -eq 0 ] && echo "Preflight passed." || echo "Preflight FAILED: fix the items above before running 'make colima-up' and 'make cluster-up'."
exit "$fail"
