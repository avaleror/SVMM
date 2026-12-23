#!/usr/bin/env bash
# Development helper. Production does not need it: run the release (bin/svmm), which reads
# the same settings from the environment or svmm.conf and refuses to start when they are wrong.
#
#   scripts/svmm_server.sh dev      run from the source: iex --name ... -S mix phx.server
#   scripts/svmm_server.sh build    build the release (_build/prod/rel/svmm) and write the SBOM
#   scripts/svmm_server.sh sbom     write the SBOM (bom.cdx.json)
#
# `dev` fills what is missing with development values: SERVER_IP 127.0.0.1, cookie svmm_dev,
# name primary@<SERVER_IP> (replica@<this machine's IP> for NODE_ROLE=replica).
set -euo pipefail

SCRIPT_DIR=$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")
ROOT="$SCRIPT_DIR/.."

die() { echo "svmm_server: $*" >&2; exit 1; }

# A value from the environment, else from the configuration files, every one that exists, the
# later overriding the earlier (the same files and order as the application).
setting() {
  local key=$1 val="${!1:-}" b f v
  if [ -z "$val" ]; then
    for b in /usr/etc/svmm/svmm.conf /etc/svmm.conf /etc/svmm/svmm.conf ./svmm.conf; do
      for f in "$b" "$b".d/*.conf; do
        if [ -f "$f" ]; then
          v=$(sed -n "s/^[[:space:]]*$key[[:space:]]*=[[:space:]]*//p" "$f" | tail -1 | tr -d "\"'")
          # The placeholders of the shipped defaults (REPLACE_WITH_A_SECRET) count as unset here:
          # from source the development defaults apply (svmm_dev cookie, dev secret key).
          case $v in REPLACE_WITH*) v="" ;; esac
          [ -n "$v" ] && val=$v
        fi
      done
    done
  fi
  printf '%s' "$val"
}

local_ip() {
  if command -v ip >/dev/null 2>&1; then
    ip -4 route get 1.1.1.1 2>/dev/null | sed -n 's/.* src \([0-9.]*\).*/\1/p' | head -1
  else
    ipconfig getifaddr en0 2>/dev/null || true
  fi
}

dev() {
  cd "$ROOT"  # where the application looks for ./svmm.conf
  # Environment first, then ./svmm.conf or /etc/svmm.conf (what the application reads), then a
  # development default.
  local role addr cookie name
  role=$(setting NODE_ROLE); role=${role:-primary}
  addr=$(setting DNS_CLUSTER_QUERY); [ -n "$addr" ] || addr=$(setting SERVER_IP); addr=${addr:-127.0.0.1}
  cookie=$(setting ERLANG_COOKIE); cookie=${cookie:-svmm_dev}
  name=$(setting NODE_NAME)
  if [ -z "$name" ]; then
    if [ "$role" = replica ]; then name="replica@$(local_ip || true)"; [ "$name" != "replica@" ] || name="replica@127.0.0.1"
    else name="primary@$addr"; fi
  fi
  export NODE_ROLE=$role DNS_CLUSTER_QUERY=$addr ERLANG_COOKIE=$cookie NODE_NAME=$name
  echo "svmm_server: $NODE_ROLE $NODE_NAME, primary at $DNS_CLUSTER_QUERY" >&2
  cd "$ROOT"
  exec iex --name "$NODE_NAME" --erl "-kernel inet_dist_listen_min 9100 inet_dist_listen_max 9155" -S mix phx.server "$@"
}

sbom() {
  cd "$ROOT"
  if command -v syft >/dev/null 2>&1; then
    syft dir:. -o cyclonedx-json=bom.cdx.json
    echo "SBOM written to $ROOT/bom.cdx.json (via syft)"
  elif command -v mix_sbom >/dev/null 2>&1; then
    mix_sbom cyclonedx . --output bom.cdx.json --force
    echo "SBOM written to $ROOT/bom.cdx.json (via mix_sbom)"
  else
    echo "Notice: install syft or mix_sbom (mix escript.install hex sbom) to generate bom.cdx.json" >&2
  fi
}

case "${1:-}" in
  dev) shift; dev "$@" ;;
  build)
    cd "$ROOT"
    MIX_ENV=prod mix deps.get --only prod
    MIX_ENV=prod mix compile
    (cd apps/svmm_web && MIX_ENV=prod mix assets.deploy)
    MIX_ENV=prod mix release --overwrite
    sbom
    echo "Release: $ROOT/_build/prod/rel/svmm/bin/svmm start"
    ;;
  sbom) sbom ;;
  *) sed -n '2,11p' "$0" | sed 's/^# \{0,1\}//'; exit 1 ;;
esac
