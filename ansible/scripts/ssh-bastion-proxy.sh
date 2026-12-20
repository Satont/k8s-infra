#!/usr/bin/env bash
# HA SSH bastion ProxyCommand for Ansible private-only nodes.
# Tries each control-plane bastion in order and forwards via the first reachable one,
# removing any single-node SPOF on cp-1 during maintenance or outages.
#
# Probes the actual SSH protocol banner ("SSH-"), not just TCP connect, so
# transparent TUN/proxies that accept TCP locally before dialing upstream do not
# produce false positives when a bastion is down.
#
# Usage: ssh-bastion-proxy.sh <target_host> <target_port> <bastion_1> [bastion_2 ...]
set -euo pipefail

if [ "$#" -lt 3 ]; then
  echo "Usage: $0 <target_host> <target_port> <bastion_1> [bastion_2 ...]" >&2
  exit 2
fi

TARGET_HOST="$1"
TARGET_PORT="$2"
shift 2

BASTION_USER="${BASTION_USER:-root}"
PROBE_TIMEOUT="${BASTION_PROBE_TIMEOUT:-3}"

probe_ssh_banner() {
  local host="$1"
  if command -v timeout >/dev/null 2>&1; then
    timeout "$PROBE_TIMEOUT" bash -c '
      exec 3<>"/dev/tcp/$1/22" 2>/dev/null || exit 1
      IFS= read -r -n 4 -t "$2" banner <&3 || exit 1
      exec 3>&-
      [ "$banner" = "SSH-" ]
    ' _ "$host" "$PROBE_TIMEOUT" >/dev/null 2>&1
  elif command -v python3 >/dev/null 2>&1; then
    python3 -c '
import socket, sys
timeout = float(sys.argv[2])
try:
    with socket.create_connection((sys.argv[1], 22), timeout=timeout) as s:
        s.settimeout(timeout)
        sys.exit(0 if s.recv(4) == b"SSH-" else 1)
except Exception:
    sys.exit(1)
' "$host" "$PROBE_TIMEOUT" >/dev/null 2>&1
  else
    return 0
  fi
}

for bastion in "$@"; do
  if probe_ssh_banner "$bastion"; then
    exec ssh \
      -o BatchMode=yes \
      -o ConnectTimeout=5 \
      -o ServerAliveInterval=15 \
      -o ServerAliveCountMax=3 \
      -o StrictHostKeyChecking=accept-new \
      -W "${TARGET_HOST}:${TARGET_PORT}" \
      "${BASTION_USER}@${bastion}"
  fi
done

echo "ssh-bastion-proxy: no reachable SSH bastion among ($*)" >&2
exit 1
