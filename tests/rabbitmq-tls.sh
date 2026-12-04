#!/bin/sh
# The integration broker's entrypoint (tests/docker-compose.integration.yml): before RabbitMQ
# starts, a throwaway CA and a server certificate for the name rabbitmq (its only subject
# alternative name, the name Keycloak's KK_TO_RMQ_URL uses) in the rabbitmq-tls volume, for the
# TLS listener of rabbitmq-tls.conf. Keycloak mounts the same volume and trusts ca.crt
# (KK_TO_RMQ_CA_CERT_FILE, keycloak-to-rabbit 3.5.0); the server key is readable by RabbitMQ only
# and the CA key is deleted. Then the image's own entrypoint starts the broker.
set -eu
TLS_DIR=/etc/rabbitmq/tls
if [ ! -s "$TLS_DIR/server.crt" ]; then
  work=$(mktemp -d)
  cat >"$work/openssl.cnf" <<'CNF'
[req]
distinguished_name = dn
prompt = no
[dn]
CN = rabbitmq
[ca]
basicConstraints = critical,CA:TRUE
keyUsage = critical,keyCertSign,cRLSign
subjectKeyIdentifier = hash
[server]
basicConstraints = critical,CA:FALSE
keyUsage = critical,digitalSignature
extendedKeyUsage = serverAuth
subjectAltName = DNS:rabbitmq
authorityKeyIdentifier = keyid
CNF
  openssl req -x509 -config "$work/openssl.cnf" -extensions ca -newkey ec -pkeyopt ec_paramgen_curve:P-256 \
    -nodes -days 2 -subj '/CN=e-skylab-keycloak integration CA' -keyout "$work/ca.key" -out "$work/ca.crt"
  openssl req -new -config "$work/openssl.cnf" -newkey ec -pkeyopt ec_paramgen_curve:P-256 \
    -nodes -subj '/CN=rabbitmq' -keyout "$work/server.key" -out "$work/server.csr"
  openssl x509 -req -in "$work/server.csr" -CA "$work/ca.crt" -CAkey "$work/ca.key" -CAcreateserial \
    -days 2 -extfile "$work/openssl.cnf" -extensions server -out "$work/server.crt"
  openssl verify -CAfile "$work/ca.crt" "$work/server.crt" >/dev/null
  install -m 0644 "$work/ca.crt" "$TLS_DIR/ca.crt"
  install -m 0600 -o rabbitmq -g rabbitmq "$work/server.key" "$TLS_DIR/server.key"
  install -m 0644 "$work/server.crt" "$TLS_DIR/server.crt"
  rm -rf "$work"
fi
exec docker-entrypoint.sh "$@"
