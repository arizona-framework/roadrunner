#!/usr/bin/env bash
#
# Pull Docker images that are not here yet, with a few tries. The scripts that
# run a client from an image call this before their first case, so that a
# registry that fails once does not look like a case that failed.
#
# Usage:
#   ./scripts/pull_image.sh IMAGE...
#
# PULL_TRIES (4) and PULL_PAUSE (10, in seconds, longer with each try) set how
# often and how far apart.
#
# Exit codes:
#   0  — every image is here
#   2  — one could not be downloaded, or there is no Docker

set -euo pipefail

TRIES="${PULL_TRIES:-4}"
PAUSE="${PULL_PAUSE:-10}"

command -v docker >/dev/null 2>&1 || {
    echo "error: docker is not installed" >&2
    exit 2
}

for image in "$@"; do
    try=1
    until docker image inspect "$image" >/dev/null 2>&1 ||
        docker pull --quiet "$image" >/dev/null; do
        if [ "$try" -ge "$TRIES" ]; then
            echo "error: the image $image could not be downloaded, tried $try times." >&2
            echo "This says nothing about Roadrunner." >&2
            exit 2
        fi
        echo "could not download $image, trying again" >&2
        sleep $((PAUSE * try))
        try=$((try + 1))
    done
done
