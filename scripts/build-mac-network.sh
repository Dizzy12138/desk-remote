#!/bin/bash
set -euo pipefail
exec "$(dirname "$0")/build-desktop-network.sh" macos
