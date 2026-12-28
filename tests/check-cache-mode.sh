#!/usr/bin/env bash
# The cache mode and health check this repository ships (docs/cluster-and-health.md):
#   - nothing here turns the cluster cache off: with KC_CACHE=local a start-first deploy leaves two
#     Keycloaks that do not know each other's sign-ins, codes and handoffs;
#   - docker-compose.yml has the readiness health check, equal to the two-node test's and to the one
#     the document gives for the running service;
#   - the image has no HEALTHCHECK of its own: it would become the running service's with the next
#     release, before that service's cache is a cluster.
# It reads only this repository. The setting of a running service is not in it and is not checked:
# a release does not wait for that switch.
set -Eeuo pipefail

SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
REPOSITORY_ROOT=$(cd -- "$SCRIPT_DIR/.." && pwd)
DOCUMENT="$REPOSITORY_ROOT/docs/cluster-and-health.md"

fail() {
  printf 'cache mode validation failure: %s\n' "$1" >&2
  exit 1
}

# KC_CACHE=local, KC_CACHE: "local", KC_CACHE: ${X:-local}, ENV KC_CACHE local, --cache=local,
# --cache local and conf's cache=local.
LOCAL_CACHE='(KC_CACHE["'\'']?[[:space:]]*[:=[:space:]][[:space:]]*["'\'']?(\$\{[A-Za-z_]+:?-)?|--cache["'\'']?[=,[:space:]][[:space:]]*["'\'']?|^[[:space:]]*cache[[:space:]]*=[[:space:]]*)local([^A-Za-z0-9_-]|$)'

while IFS= read -r sample; do
  grep -Eq -- "$LOCAL_CACHE" <<<"$sample" || fail "the pattern misses: $sample"
done <<'SAMPLES'
KC_CACHE=local
      KC_CACHE: local
      KC_CACHE: "local"
      - "KC_CACHE=local"
      KC_CACHE: ${KEYCLOAK_CACHE:-local}
ENV KC_CACHE local
RUN /opt/keycloak/bin/kc.sh build --cache=local
command: ["start", "--cache", "local"]
cache=local
SAMPLES
while IFS= read -r sample; do
  if grep -Eq -- "$LOCAL_CACHE" <<<"$sample"; then fail "the pattern refuses: $sample"; fi
done <<'SAMPLES'
KC_CACHE=ispn
KC_CACHE_EMBEDDED_NETWORK_BIND_ADDRESS=match-address:10.0.1.*
npm_config_cache=/tmp/local
type=local,dest=/tmp/cache
SAMPLES

# Every tracked file but the documents and the contract scripts under tests/ (each starts one
# throwaway Keycloak of its own, some with --cache=local).
while IFS= read -r -d '' file; do
  case $file in
    docs/* | *.md | tests/*.sh) continue ;;
  esac
  [[ -f $REPOSITORY_ROOT/$file ]] || continue
  if hit=$(grep -InE -- "$LOCAL_CACHE" "$REPOSITORY_ROOT/$file"); then
    fail "$file turns the cluster cache off (line ${hit%%:*})"
  fi
done < <(git -C "$REPOSITORY_ROOT" ls-files -z)

if grep -Eiq '^[[:space:]]*HEALTHCHECK' "$REPOSITORY_ROOT/Dockerfile"; then
  fail 'the image must not carry a HEALTHCHECK: the service that runs it decides'
fi

health_command() {
  sed -nE 's/^[[:space:]]*"?[Tt]est"?: (\["CMD-SHELL", ".*"\]),?$/\1/p' "$1" | grep -F '/health/ready' | jq -r '.[1]'
}
command=$(health_command "$REPOSITORY_ROOT/docker-compose.yml")
[[ -n $command && $command != *$'\n'* ]] || fail 'docker-compose.yml needs one readiness health check for keycloak'
# The image binds the management port to loopback, where Quarkus answers 400 to a request without a local Host.
[[ $command == *'\r\nHost: localhost\r\n\r\n'* ]] || fail 'the health check must send Host: localhost'
for file in tests/docker-compose.cluster.yml docs/cluster-and-health.md; do
  [[ $(health_command "$REPOSITORY_ROOT/$file") == "$command" ]] \
    || fail "$file has another health check command than docker-compose.yml"
done
grep -Fq 'KC_CACHE_EMBEDDED_NETWORK_BIND_ADDRESS' "$DOCUMENT" || fail 'the document lost the cluster bind address'

printf 'The repository ships the cluster cache and one readiness health check.\n'
