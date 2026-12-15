#!/usr/bin/env bash
# Coverage builds without the optimizer, so postOp burns more gas than in production.
# Raise the charged overhead to match, so the "paymaster is made whole" checks still hold.
set -euo pipefail
POSTOP_OVERHEAD_GAS=40000 OVERHEAD_TOLERANCE_GAS=40000 \
  forge coverage --ir-minimum --no-match-coverage "(test|script|lib)" "$@"
