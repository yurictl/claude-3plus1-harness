#!/usr/bin/env bash
set -euo pipefail

retry() {
  local n=0
  until "$@"; do n=$((n+1)); [ $n -ge 3 ] && return 1; done
}

retry deploy
