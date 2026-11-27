#!/usr/bin/env bash
# Démonte le lab WireGuard (les clés sont conservées).
# Usage : sudo ./down.sh
set -euo pipefail

NS_C=client
NS_S=server

if [[ $EUID -ne 0 ]]; then
    echo "Lance ce script avec sudo : sudo $0" >&2
    exit 1
fi

ip netns del "$NS_C" 2>/dev/null || true
ip netns del "$NS_S" 2>/dev/null || true

echo "Lab démonté."
