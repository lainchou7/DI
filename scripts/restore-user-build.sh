#!/bin/bash
# Launched by development mode while it is terminating. Waiting here prevents the restored
# normal mode from seeing the still-alive development process and immediately exiting.
set -euo pipefail

if [[ "$#" -ne 1 || ! -d "$1" ]]; then
    exit 2
fi

sleep 0.7
/usr/bin/open -n "$1"
