#!/bin/bash
# test111: offline decoder self-test for the GP100HAL 0xf7a37 PTOP engine-table emulation.
# Read-only/offline: no RM client/IOConnect, no GPU registers.
set -uo pipefail
ROOT="${ROOT:-$(cd "$(dirname "$0")/.." && pwd)}"
exec /usr/bin/python3 "$ROOT/scripts/ptop_decode_test.py"
