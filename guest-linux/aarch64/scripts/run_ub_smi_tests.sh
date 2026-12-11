#!/usr/bin/env bash
set -euo pipefail

guest_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
tools_dir="$guest_dir/../../ub_misc"
if [[ ! -f "$tools_dir/tests/test_ub_smi.py" ]]; then
  echo 'ub-smi: run git submodule update --init -- ub_misc from the repository root' >&2
  exit 1
fi
python3 -m unittest discover -s "$tools_dir/tests" -p test_ub_smi.py -v "$@"
exec python3 -m unittest discover -s "$guest_dir/tests" -p test_ub_smi_guest.py -v "$@"
