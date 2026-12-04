#!/usr/bin/env bash
# The RabbitMQ event contract (ADR-0071, 2026-12-04 addendum): rabbitmq-provider/asyncapi.json is a
# valid AsyncAPI 3 document, every message has an example, every example is valid against its
# headers and payload schemas and is a CloudEvent by the platform's rule (specversion 1.0, an
# absolute source, a reverse-DNS type under com.yildizskylab., an RFC 3339 time, a dataschema).
# The provider's AsyncApiContractTest (the image build) publishes every example byte for byte, so
# what Keycloak publishes is checked against the schemas through them. Needs Node and npm (ci.yml's
# static job sets them up); the checker's packages are pinned in its lockfile. tests/asyncapi is a
# byte-for-byte copy of e-skylab's tools/asyncapi (updated with it). The next step of the static
# job checks this asyncapi.json against its consumers' contracts (e-skylab's event-contract action).
set -Eeuo pipefail

SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
REPOSITORY_ROOT=$(cd -- "$SCRIPT_DIR/.." && pwd)

npm ci --prefix "$SCRIPT_DIR/asyncapi" --ignore-scripts --no-audit --no-fund --loglevel=error
node "$SCRIPT_DIR/asyncapi/check.cjs" "$REPOSITORY_ROOT/rabbitmq-provider/asyncapi.json"
