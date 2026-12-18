#!/usr/bin/env bash
# Makes a private CA, a server certificate and one certificate per agent, for trying out the
# TLS of the agent channel by hand. Needs only openssl.
#
#   scripts/dev-pki.sh <dir> <server-name> [agent-id ...]
#
#   scripts/dev-pki.sh /tmp/svmm-pki lab.local svma-kvm1 svma-kvm2
#
# Writes into <dir>:  ca.crt ca.key  server.crt server.key  <agent-id>.crt <agent-id>.key
# The agent id must be the one the agent runs with (-agent-id, default svma-<hostname>): the
# common name of its certificate IS its identity, and the server refuses any other.
#
# Keep ca.key private and off the agents. This is a stopgap until `svmm pki` exists
# (see TODO.md section 7): there is no revocation and no renewal.
set -euo pipefail

if [ $# -lt 2 ]; then
  sed -n '2,15p' "$0" | sed 's/^# \{0,1\}//'
  exit 1
fi

dir=$1
server_name=$2
shift 2

mkdir -p "$dir"
umask 077
cd "$dir"

if [ ! -f ca.key ]; then
  openssl ecparam -name prime256v1 -genkey -noout -out ca.key
  openssl req -new -x509 -key ca.key -sha256 -days 3650 -subj "/CN=SVMM private CA" \
    -addext "basicConstraints=critical,CA:TRUE" -addext "keyUsage=critical,keyCertSign,cRLSign" \
    -out ca.crt
  echo "created the CA"
fi

issue() { # name subject extensions-file
  local name=$1 cn=$2 ext=$3
  openssl ecparam -name prime256v1 -genkey -noout -out "$name.key"
  openssl req -new -key "$name.key" -subj "/CN=$cn" -out "$name.csr"
  openssl x509 -req -in "$name.csr" -CA ca.crt -CAkey ca.key -CAcreateserial \
    -sha256 -days 825 -extfile "$ext" -out "$name.crt" 2>/dev/null
  rm -f "$name.csr"
  echo "issued $name.crt (CN=$cn)"
}

ext=$(mktemp)
trap 'rm -f "$ext"' EXIT

san="DNS:$server_name,DNS:localhost,IP:127.0.0.1"
printf 'basicConstraints=CA:FALSE\nkeyUsage=digitalSignature\nextendedKeyUsage=serverAuth\nsubjectAltName=%s\n' "$san" >"$ext"
issue server "$server_name" "$ext"

for agent in "$@"; do
  printf 'basicConstraints=CA:FALSE\nkeyUsage=digitalSignature\nextendedKeyUsage=clientAuth\n' >"$ext"
  issue "$agent" "$agent" "$ext"
done

rm -f ca.srl
chmod 600 ./*.key
# Certificates are public: the service user (svmm, through the group) and the agents must read them.
chmod 644 ./*.crt
