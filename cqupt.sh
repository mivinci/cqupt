#!/bin/bash

set -e

script_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
if ! command -v python3 >/dev/null 2>&1; then
    printf '%s\n' 'Python 3.9 or later is required.' >&2
    exit 1
fi
if [ "$#" -eq 0 ]; then
    read -r -p "Account: " account
    read -r -p "ISP [cmcc/telecom/unicom/xyw, default cmcc]: " isp
    set -- "$account" --isp "${isp:-cmcc}"
fi
exec python3 "$script_dir/cqupt.py" "$@"
