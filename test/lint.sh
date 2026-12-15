#!/usr/bin/env bash
# Static checks. Runs the same way locally and in CI; only needs Docker and python3.
set -euo pipefail
cd "$(dirname "$0")/.."

# Floating tags (house rule: no digest pins).
HADOLINT_IMAGE=docker.io/hadolint/hadolint:latest-debian
SHELLCHECK_IMAGE=docker.io/koalaman/shellcheck-alpine:stable
status=0
run() { printf '\n== %s\n' "$1"; shift; if "$@"; then echo "ok"; else echo "FAILED"; status=1; fi; }

shell_scripts=(
  rootfs/usr/local/bin/vprint-entrypoint
  rootfs/usr/local/bin/vprint-healthcheck
  rootfs/usr/lib/cups/backend/vprint
  test/smoke.sh
  test/lint.sh
)

run "hadolint Dockerfile" docker run --rm -i "$HADOLINT_IMAGE" hadolint - <Dockerfile
# The files are streamed in rather than bind-mounted: in CI this script runs inside a job
# container whose paths the Docker daemon can't see.
# shellcheck disable=SC2329 # invoked via run
shellcheck_all() {
  # shellcheck disable=SC2016 # expanded by the container's shell
  tar -cf - "${shell_scripts[@]}" |
    docker run --rm -i "$SHELLCHECK_IMAGE" sh -c 'mkdir /w && cd /w && tar -xf - && shellcheck --severity=style "$@"' _ "${shell_scripts[@]}"
}
run "shellcheck" shellcheck_all
# shellcheck disable=SC2016 # expanded by the inner bash
run "scripts are executable" bash -c 'for f in "$@"; do [[ -x $f ]] || { echo "not executable: $f"; exit 1; }; done' _ "${shell_scripts[@]}"

# shellcheck disable=SC2329 # invoked via run
compose_check() {
  local f
  for f in docker-compose.yml examples/*/docker-compose.yml; do
    docker compose -f "$f" config -q || { echo "invalid: $f"; return 1; }
  done
}
run "docker compose config" compose_check

run "avahi service template is well-formed XML" python3 -c '
import sys, xml.dom.minidom
xml.dom.minidom.parse(sys.argv[1])' rootfs/etc/vprint/templates/vprint.service

exit $status
