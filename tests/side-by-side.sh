# shellcheck shell=bash
# Sourced by the ci.yml steps that run several stand-alone tests in one job. Each test starts its own
# Keycloak on its own port and mostly waits for it (and for the JVMs of the operator scripts), so a
# four-core runner runs a few at once.
#
#   source tests/side-by-side.sh
#   side_by_side NAME bash tests/NAME.sh     starts it; every output line gets "[NAME] " in front
#   side_by_side_wait                        waits for all and fails when one failed
#
# At most SIDE_BY_SIDE_JOBS (default 2: a runner has 4 CPUs, each test a Keycloak and a JVM per kcadm
# call) run at once, in the order given: the longest first. A failed test does not stop the others, so
# one run shows every failure.

SIDE_BY_SIDE_JOBS=${SIDE_BY_SIDE_JOBS:-2}
SIDE_BY_SIDE_DIR=$(mktemp -d "${TMPDIR:-/tmp}/side-by-side.XXXXXX")
SIDE_BY_SIDE_NAMES=()

side_by_side() {
  local name=$1
  shift
  while (($(jobs -rp | wc -l) >= SIDE_BY_SIDE_JOBS)); do
    sleep 1
  done
  SIDE_BY_SIDE_NAMES+=("$name")
  (
    set +e -o pipefail
    started=$SECONDS
    "$@" </dev/null 2>&1 | sed -u "s|^|[$name] |"
    status=$?
    printf '[%s] exit %s after %ds\n' "$name" "$status" $((SECONDS - started))
    printf '%s\n' "$status" >"$SIDE_BY_SIDE_DIR/$name"
  ) &
}

side_by_side_wait() {
  local name status failed=0
  wait
  for name in "${SIDE_BY_SIDE_NAMES[@]}"; do
    status=$(cat "$SIDE_BY_SIDE_DIR/$name" 2>/dev/null) || status='unknown'
    if [[ $status != 0 ]]; then
      printf 'side by side: %s failed (exit %s); its lines start with [%s]\n' "$name" "$status" "$name" >&2
      failed=1
    fi
  done
  rm -rf "$SIDE_BY_SIDE_DIR"
  return "$failed"
}
