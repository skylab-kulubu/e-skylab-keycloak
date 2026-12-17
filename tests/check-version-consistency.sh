#!/usr/bin/env bash
set -Eeuo pipefail

SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
KEYCLOAK_DIR=$(cd -- "$SCRIPT_DIR/.." && pwd)

KEYCLOAK_VERSION=26.8.3
KEYCLOAK_IMAGE="quay.io/keycloak/keycloak:$KEYCLOAK_VERSION@sha256:d4b6ba7b426d96b94d4b47d631d6eaa435c86a4857785491522aec92c51bc222"
MAVEN_IMAGE='maven:3.9.11-eclipse-temurin-21@sha256:6fdc855a6ed81d288ca7ca37ac6ff5e9308b612485c0801d70b25a858c83d237'
NODE_IMAGE='node:22.22.1-bookworm-slim@sha256:4f77a690f2f8946ab16fe1e791a3ac0667ae1c3575c3e4d0d4589e9ed5bfaf3d'
POSTGRES_IMAGE='postgres:17.6-alpine@sha256:ef257d85f76e48da1c64832459b59fcaba1a4dac97bf5d7450c77753542eee94'
PERSISTENT_POSTGRES_IMAGE='postgres:18-alpine@sha256:77f585114c32fbca283dc835b0596f4e52b51b4c6662d7810b2f4084f60a1873'
RABBITMQ_IMAGE='rabbitmq:4.2-management-alpine@sha256:643139a7e9b4d7e2c1d6a06295d0296c3c58e5de7666a09630b4564a15c951cd'
MAILPIT_IMAGE='ghcr.io/axllent/mailpit:v1.28@sha256:c6cf0b06eb516a0b80a8a5251f945c131e6beb8396112964404f62856487f5bd'
KEYCLOAK_CI="$KEYCLOAK_DIR/.github/workflows/ci.yml"

fail() {
  printf 'version consistency failure: %s\n' "$1" >&2
  exit 1
}

dockerfile_image=$(sed -n 's/^ARG KEYCLOAK_IMAGE=//p' "$KEYCLOAK_DIR/Dockerfile")
[[ $dockerfile_image == "$KEYCLOAK_IMAGE" ]] \
  || fail 'Dockerfile Keycloak tag and digest are not the approved atomic reference'
if grep -q '^ARG KEYCLOAK_VERSION=' "$KEYCLOAK_DIR/Dockerfile"; then
  fail 'Dockerfile must not allow a version-only Keycloak override'
fi

for pom in "$KEYCLOAK_DIR/spi/pom.xml" "$KEYCLOAK_DIR/rabbitmq-provider/pom.xml"; do
  pom_version=$(sed -n 's:.*<keycloak.version>\([^<]*\)</keycloak.version>.*:\1:p' "$pom")
  [[ $pom_version == "$KEYCLOAK_VERSION" ]] \
    || fail "$pom does not use Keycloak $KEYCLOAK_VERSION"
done

grep -Fq 'x-keycloak-image: &keycloak-image ghcr.io/skylab-kulubu/e-skylab-keycloak@sha256:${KEYCLOAK_IMAGE_DIGEST:?' \
  "$KEYCLOAK_DIR/docker-compose.yml" \
  || fail 'production compose does not hardcode the approved repository and require a digest'
if grep -Eq 'KEYCLOAK_IMAGE_REPOSITORY' \
  "$KEYCLOAK_DIR/docker-compose.yml" \
  "$KEYCLOAK_DIR/docker-compose.bootstrap.yml" \
  "$KEYCLOAK_DIR/.env.example"; then
  fail 'production repository must not be operator-overridable'
fi
if grep -Eq 'KEYCLOAK_IMAGE_REF' \
  "$KEYCLOAK_DIR/docker-compose.yml" \
  "$KEYCLOAK_DIR/docker-compose.bootstrap.yml" \
  "$KEYCLOAK_DIR/.env.example" \
  "$KEYCLOAK_DIR/README.md"; then
  fail 'legacy tag-or-digest KEYCLOAK_IMAGE_REF must not remain'
fi
if grep -Eq '^[[:space:]]+build:' "$KEYCLOAK_DIR/docker-compose.yml"; then
  fail 'production compose must be pull-only; local builds belong in the override'
fi
grep -Fq "KEYCLOAK_IMAGE: \${KEYCLOAK_BASE_IMAGE_REF:-$KEYCLOAK_IMAGE}" \
  "$KEYCLOAK_DIR/docker-compose.build.yml" \
  || fail 'local build override does not use the approved atomic Keycloak base reference'

grep -Fqx "FROM $MAVEN_IMAGE AS providers" "$KEYCLOAK_DIR/Dockerfile" \
  || fail 'Maven builder image is not digest-pinned'
grep -Fqx "ARG NODE_IMAGE=$NODE_IMAGE" "$KEYCLOAK_DIR/Dockerfile" \
  || fail 'Node builder image is not the approved atomic tag and digest'
grep -Fq "image: $NODE_IMAGE" "$SCRIPT_DIR/docker-compose.integration.yml" \
  || fail 'integration SkyNotify fixture image is not digest-pinned'
grep -Fqx 'COPY --from=providers --chown=keycloak:keycloak --chmod=0644 /build/spi/target/e-skylab-spi-1.31.0.jar /opt/keycloak/providers/e-skylab-spi-1.31.0.jar' "$KEYCLOAK_DIR/Dockerfile" \
  || fail 'optimized image does not install the pinned SKY LAB SPI version'
grep -Fqx 'COPY --from=theme --chown=keycloak:keycloak --chmod=0644 /build/theme/dist_keycloak/e-skylab-theme-2.0.1.jar /opt/keycloak/providers/e-skylab-theme-2.0.1.jar' "$KEYCLOAK_DIR/Dockerfile" \
  || fail 'optimized image does not install the one source-built SKY LAB theme'
if grep -Fq 'providers/e-skylab-theme-1.1.1.jar' "$KEYCLOAK_DIR/Dockerfile"; then
  fail 'optimized image still installs the source-less legacy theme'
fi
grep -Fqx 'COPY --from=theme --chown=keycloak:keycloak /build/theme/dist_welcome/e-skylab-welcome /opt/keycloak/themes/e-skylab-welcome' "$KEYCLOAK_DIR/Dockerfile" \
  || fail 'optimized image does not install the source-built landing page theme (e-skylab-welcome)'
grep -Fqx 'ENV KC_SPI_THEME__WELCOME_THEME=e-skylab-welcome' "$KEYCLOAK_DIR/Dockerfile" \
  || fail 'the image does not select the landing page theme for / (it would redirect to the Admin Console)'
# The password-less management interface (9000) listens only on the container's loopback; a compose file
# that publishes the port opens it to the container's interfaces itself.
grep -Fqx 'ENV KC_HTTP_MANAGEMENT_HOST=127.0.0.1' "$KEYCLOAK_DIR/Dockerfile" \
  || fail 'the image does not keep the management interface on the container loopback (KC_HTTP_MANAGEMENT_HOST)'
for compose_file in docker-compose.yml examples/docker-compose.yml tests/docker-compose.integration.yml; do
  if grep -Eq ':9000"$' "$KEYCLOAK_DIR/$compose_file"; then
    grep -Fqx '      KC_HTTP_MANAGEMENT_HOST: "0.0.0.0"' "$KEYCLOAK_DIR/$compose_file" \
      || fail "$compose_file publishes the management port but leaves it on the container loopback"
  fi
done

# The common-password denylist of the realm's passwordBlacklist policy (password-blacklists/README.md).
# Keycloak lower-cases the list and the password; every entry is at least the policy's length(8).
PASSWORD_DENYLIST=skylab-yaygin-parolalar.txt
password_denylist_file="$KEYCLOAK_DIR/password-blacklists/$PASSWORD_DENYLIST"
grep -Fqx "COPY password-blacklists/$PASSWORD_DENYLIST /opt/keycloak/password-blacklists/$PASSWORD_DENYLIST" "$KEYCLOAK_DIR/Dockerfile" \
  || fail 'the image does not ship the password denylist'
grep -Fqx 'ENV KC_SPI_PASSWORD_POLICY__PASSWORD_BLACKLIST__BLACKLISTS_PATH=/opt/keycloak/password-blacklists' "$KEYCLOAK_DIR/Dockerfile" \
  || fail 'the image does not point the passwordBlacklist policy at its denylist folder'
[[ $(jq -r .passwordPolicy "$KEYCLOAK_DIR/config/account-center-realm-security.json") == "length(8) and notUsername and notEmail and passwordBlacklist($PASSWORD_DENYLIST)" ]] \
  || fail 'the realm password policy is not length(8), notUsername, notEmail and the shipped denylist'
[[ -s $password_denylist_file && $(wc -c <"$password_denylist_file") -le 1048576 ]] \
  || fail 'the password denylist is missing, empty or larger than 1 MiB'
[[ $(wc -l <"$password_denylist_file") -ge 40000 ]] \
  || fail 'the password denylist has fewer than 40000 entries'
[[ $(tail -c 1 "$password_denylist_file" | od -An -c | tr -d ' ') == '\n' ]] \
  || fail 'the password denylist does not end with a line feed'
if LC_ALL=C grep -qn -e $'\r' -e '^$' -e '[A-Z]' "$password_denylist_file"; then
  fail 'the password denylist has a carriage return, an empty line or an upper-case ASCII letter'
fi
if LC_ALL=C awk 'length($0) < 8 { found = 1 } END { exit !found }' "$password_denylist_file"; then
  fail 'the password denylist has an entry shorter than the policy length(8)'
fi
[[ -z $(LC_ALL=C sort "$password_denylist_file" | uniq -d | head -n 1) ]] \
  || fail 'the password denylist has a duplicate entry'
for common_password in password123 12345678 qwertyuiop galatasaray skylab123 yildizskylab2025; do
  grep -Fqx "$common_password" "$password_denylist_file" \
    || fail "the password denylist lacks $common_password"
done

grep -Fq "image: $POSTGRES_IMAGE" "$SCRIPT_DIR/docker-compose.integration.yml" \
  || fail 'integration Compose does not use the approved digest-pinned PostgreSQL fixture image'
grep -Fqx "export LOGIN_BY_EMAIL_CODE_POSTGRES_IMAGE=$PERSISTENT_POSTGRES_IMAGE" "$SCRIPT_DIR/login-code-persistent.sh" \
  || fail 'persistent counter regression must use its approved PostgreSQL18 tag and digest'
grep -Fqx "export B12_PG_IMAGE=$PERSISTENT_POSTGRES_IMAGE" "$SCRIPT_DIR/existing-account-counter.sh" \
  || fail 'LINK counter regression must use the same approved PostgreSQL18 tag and digest'
grep -Fqx "export B12_PG_IMAGE=$PERSISTENT_POSTGRES_IMAGE" "$SCRIPT_DIR/after-sign-up.sh" \
  || fail 'native registration regression must use the approved PostgreSQL18 tag and digest'
grep -Fq '  first-login-and-sign-up:' "$KEYCLOAK_CI" \
  || fail 'native registration continuation must have its CI job (first-login-and-sign-up)'
grep -Fq 'bash tests/after-sign-up.sh' "$KEYCLOAK_CI" \
  || fail 'CI must run the native registration continuation contract'
grep -Fq '  email-code-and-account-link:' "$KEYCLOAK_CI" \
  || fail 'persistent counter regression must have its CI job (email-code-and-account-link)'
grep -Fq 'LOGIN_BY_EMAIL_CODE_TEST_PULL=never bash tests/login-code-persistent.sh' "$KEYCLOAK_CI" \
  || fail 'CI must run the persistent counter contract after caching its pinned images'
grep -Fq 'bash tests/existing-account-counter.sh' "$KEYCLOAK_CI" \
  || fail 'CI must run the separate LINK/callback counter contract'
if grep -Eq '^[[:space:]]+keycloak-db:|^[[:space:]]+image:[[:space:]]+postgres:' \
  "$KEYCLOAK_DIR/docker-compose.yml"; then
  fail 'production Compose must connect to the existing shared PostgreSQL service'
fi

grep -Fq "image: $RABBITMQ_IMAGE" "$SCRIPT_DIR/docker-compose.integration.yml" \
  || fail 'integration RabbitMQ image is not digest-pinned'

grep -Fq "image: $MAILPIT_IMAGE" "$SCRIPT_DIR/docker-compose.integration.yml" \
  || fail 'integration mail sink image is not digest-pinned'

grep -Fq 'pull_request:' "$KEYCLOAK_CI" \
  || fail 'Keycloak CI must run on pull requests'
grep -Fq 'branches: [main, production]' "$KEYCLOAK_CI" \
  || fail 'Keycloak CI must run on main and production pushes'

# The theme screenshot baselines are rendered and compared in the Playwright image of
# the pinned @playwright/test release; CI's theme job and the baseline script follow it
# (release.yml runs no tests: it promotes the candidate CI tested).
playwright_version=$(jq -r '.devDependencies["@playwright/test"]' "$KEYCLOAK_DIR/theme/package.json")
[[ $playwright_version =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] \
  || fail 'theme @playwright/test must be pinned to an exact version'
PLAYWRIGHT_IMAGE="mcr.microsoft.com/playwright:v${playwright_version}-jammy"
for workflow in "$KEYCLOAK_CI"; do
  grep -Fq "image: $PLAYWRIGHT_IMAGE" "$workflow" \
    || fail "$(basename -- "$workflow") theme job must run in $PLAYWRIGHT_IMAGE"
  if grep -Eo 'mcr\.microsoft\.com/playwright:[^[:space:]]+' "$workflow" | grep -Fvq "$PLAYWRIGHT_IMAGE"; then
    fail "$(basename -- "$workflow") references a Playwright image other than $PLAYWRIGHT_IMAGE"
  fi
done
grep -Fq 'playwright:v${playwright_version}-jammy' "$KEYCLOAK_DIR/theme/scripts/update-visual-baselines.sh" \
  || fail 'the baseline script must derive the Playwright image from the pinned @playwright/test version'

printf 'Keycloak and fixture image versions are consistent.\n'
