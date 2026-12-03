#!/usr/bin/env bash
set -euo pipefail

guest_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
exec python3 -m unittest discover -s "$guest_dir/tests" -p test_ub_smi.py -v "$@"
