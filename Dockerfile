# syntax=docker/dockerfile:1.7

ARG KEYCLOAK_IMAGE=quay.io/keycloak/keycloak:26.8.3@sha256:d4b6ba7b426d96b94d4b47d631d6eaa435c86a4857785491522aec92c51bc222
ARG NODE_IMAGE=node:22.22.1-bookworm-slim@sha256:4f77a690f2f8946ab16fe1e791a3ac0667ae1c3575c3e4d0d4589e9ed5bfaf3d

FROM ${NODE_IMAGE} AS node-runtime

# A Maven repository Maven reads before Maven Central, read-only (maven.repo.local.tail, Maven 3.9):
# CI passes the one it restored from the Actions cache as the build context maven-repository
# (.github/actions/maven-repository), so the image build fetches nothing Central answers 429 for;
# without that context this stage is empty and everything comes from Central as before.
FROM scratch AS maven-repository

FROM maven:3.10.2-eclipse-temurin-27@sha256:f290c21ed5f807f94c4d9cb4bfd7d73fa2be3b3905ee508130352935eea0e23f AS providers

ENV MAVEN_ARGS=-Dmaven.repo.local.tail=/maven-repository
WORKDIR /build/spi
COPY spi/pom.xml ./pom.xml
RUN --mount=type=cache,target=/root/.m2 --mount=type=bind,from=maven-repository,target=/maven-repository mvn --batch-mode --no-transfer-progress dependency:go-offline
COPY spi/src ./src
# Planner tests compile the same reconciler source used by the runtime operator.
COPY config/ReconcileJson.java ../config/ReconcileJson.java
RUN --mount=type=cache,target=/root/.m2 --mount=type=bind,from=maven-repository,target=/maven-repository mvn --batch-mode --no-transfer-progress verify

WORKDIR /build/rabbitmq-provider
COPY rabbitmq-provider/pom.xml ./pom.xml
RUN --mount=type=cache,target=/root/.m2 --mount=type=bind,from=maven-repository,target=/maven-repository mvn --batch-mode --no-transfer-progress dependency:go-offline
COPY rabbitmq-provider/src ./src
# The event contract: AsyncApiContractTest publishes every example of it.
COPY rabbitmq-provider/asyncapi.json ./asyncapi.json
RUN --mount=type=cache,target=/root/.m2 --mount=type=bind,from=maven-repository,target=/maven-repository mvn --batch-mode --no-transfer-progress verify

FROM maven:3.10.2-eclipse-temurin-27@sha256:f290c21ed5f807f94c4d9cb4bfd7d73fa2be3b3905ee508130352935eea0e23f AS theme

COPY --from=node-runtime /usr/local/ /usr/local/
# keycloakify's mvn uses /root/.m2 and the maven-repository tail instead of its own empty repository.
ENV KEYCLOAKIFY_USE_DEFAULT_MAVEN_REPO=true \
    MAVEN_ARGS=-Dmaven.repo.local.tail=/maven-repository
WORKDIR /build/theme
COPY theme/package.json theme/package-lock.json ./
RUN --mount=type=cache,target=/root/.npm npm ci --ignore-scripts
COPY theme/index.html theme/tsconfig.json theme/vite.config.ts theme/vitest.config.ts ./
COPY theme/scripts ./scripts
COPY theme/src ./src
RUN --mount=type=cache,target=/root/.m2 --mount=type=bind,from=maven-repository,target=/maven-repository \
    npm test && npm run build-keycloak-theme && \
    test "$(find dist_keycloak -maxdepth 1 -type f -name '*.jar' | wc -l | tr -d ' ')" = 1 && \
    test -f dist_keycloak/e-skylab-theme-2.0.1.jar
# The landing page at / (Keycloak's welcome page), rendered from src/welcome with the same tokens,
# typeface and chrome as the login theme. A folder theme: Keycloak reads it at run time.
RUN npm run build-welcome-theme && \
    test -f dist_welcome/e-skylab-welcome/welcome/theme.properties && \
    test -f dist_welcome/e-skylab-welcome/welcome/index.ftl && \
    test -f dist_welcome/e-skylab-welcome/welcome/resources/welcome.css

FROM ${KEYCLOAK_IMAGE} AS builder

ENV KC_DB=postgres \
    KC_HEALTH_ENABLED=true \
    KC_METRICS_ENABLED=true \
    KC_FEATURES=account-api:v1,account:v3,par:v1,passkeys:v1,web-authn:v1

COPY --from=providers --chown=keycloak:keycloak --chmod=0644 /build/spi/target/e-skylab-spi-1.31.0.jar /opt/keycloak/providers/e-skylab-spi-1.31.0.jar
COPY --from=providers --chown=keycloak:keycloak --chmod=0644 /build/rabbitmq-provider/target/keycloak-to-rabbit-3.6.1.jar /opt/keycloak/providers/keycloak-to-rabbit-3.6.1.jar
COPY --from=theme --chown=keycloak:keycloak --chmod=0644 /build/theme/dist_keycloak/e-skylab-theme-2.0.1.jar /opt/keycloak/providers/e-skylab-theme-2.0.1.jar
COPY --from=theme --chown=keycloak:keycloak /build/theme/dist_welcome/e-skylab-welcome /opt/keycloak/themes/e-skylab-welcome

# Keep provider mtimes stable across Docker implementations. Keycloak records them
# while augmenting the optimized image and checks them again at runtime.
RUN touch -m --date=@1789833600 /opt/keycloak/providers/*.jar && \
    /opt/keycloak/bin/kc.sh build

FROM ${KEYCLOAK_IMAGE}

COPY --from=builder /opt/keycloak/ /opt/keycloak/
COPY --chown=keycloak:keycloak --chmod=0555 config /opt/keycloak/config

# / shows the e-SKY LAB landing page instead of redirecting to the Admin Console (a run-time option).
ENV KC_SPI_THEME__WELCOME_THEME=e-skylab-welcome

# The management interface (port 9000: /health, /metrics) has no password, so it listens only on the
# container's loopback: whoever reads it (release tools, the RabbitMQ watch, restore drills) reads
# 127.0.0.1:9000 from inside the container, and nothing on a shared Docker network reaches it. A run-time
# option (http-management-host, inherited from http-host when unset). Compose files that publish the
# port for local runs and tests set KC_HTTP_MANAGEMENT_HOST=0.0.0.0.
ENV KC_HTTP_MANAGEMENT_HOST=127.0.0.1

# The realm's passwordBlacklist policy (config/account-center-realm-security.json) reads this list;
# password-blacklists/README.md has its sources. Outside data/, so a volume there cannot hide it.
# Keycloak rejects a realm policy that names a missing list, and an image without the list cannot
# parse a realm that has one: drop passwordBlacklist from the realm before rolling back past it.
# No --chmod: BuildKit gives the parent folder it creates the same mode, and a 0444 folder
# cannot be entered by the keycloak user ("Password denylist ... not found!").
COPY password-blacklists/skylab-yaygin-parolalar.txt /opt/keycloak/password-blacklists/skylab-yaygin-parolalar.txt
ENV KC_SPI_PASSWORD_POLICY__PASSWORD_BLACKLIST__BLACKLISTS_PATH=/opt/keycloak/password-blacklists

ENTRYPOINT ["/opt/keycloak/bin/kc.sh"]
CMD ["start", "--optimized"]
