---
title: "Deploy"
summary: "how"
status: active
updated: "2026-12-05"
---
# Deploy

The retry wrapper:

<!-- quoted from scripts/deploy.sh -->
```bash
retry() {
  local n=0
  until "$@"; do n=$((n+1)); [ $n -ge 3 ] && return 1; done
}
```
