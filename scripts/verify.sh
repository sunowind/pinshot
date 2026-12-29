#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
root=$PWD
scripts/bootstrap.sh
export PATH="$root/.local-tools:$PATH"
blood pkg fetch
blood --frozen check
blood --frozen lint
blood --frozen test
scripts/build.sh app
