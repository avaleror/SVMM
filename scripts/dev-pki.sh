#!/usr/bin/env bash
# svmm-pki: the private CA, the server certificate and the agent certificates of SVMM.
# Needs only openssl. Installed by the package as `svmm-pki`.
set -euo pipefail

prog=svmm-pki
dir=${SVMM_PKI_DIR:-/etc/svmm/pki}
force=0
extra=()

usage() {
  cat <<USAGE
Usage:
  $prog init <server-addr> [options]     make the CA (if missing) and the certificate of the agent channel
  $prog web <web-addr> [options]         make a separate certificate for the web UI and the API (optional)
  $prog agent <host-id> [options]        make the certificate of one agent (one compute host)
  $prog help

Run them with sudo, on the SVMM primary: the keys are written to --dir and the CA key never leaves it.

init <server-addr>   (also: primary)
  The certificate of the agent channel, server to agent. The name the agents use in SVMM_SERVER_ADDR (for example svmm.example.com). The certificate
  also covers localhost and 127.0.0.1, and every --additional-server-addr (see below). Make it once, before the first start of the service.

web <web-addr>   (also: gui, api)
  By default the web UI uses server.crt too, so one certificate serves both. Use this when browsers
  should see another name than the agents (or when you have a certificate from a public or
  company CA: then no command is needed, just set WEB_TLS_CERT and WEB_TLS_KEY). It makes web.crt
  and web.key from the same CA, for <web-addr> (the name in the address bar), localhost and
  127.0.0.1, plus --additional-server-addr names. Then set in /etc/svmm/svmm.conf:
    WEB_TLS_CERT=<dir>/web.crt
    WEB_TLS_KEY=<dir>/web.key
  and restart svmm. Browsers will warn about it unless they trust ca.crt (a private CA).

agent <host-id>
  The name of the compute node: what `hostname` prints there (kvm1). The certificate is made for
  the agent id svma-<host-id> (svma-kvm1), which is the id the agent uses by default, so the agent
  needs no setting for it. If the agent runs with its own AGENT_ID (or -agent-id), give that id in
  full instead (it is used as it is when it starts with svma-), and set the same AGENT_ID on the node.
  The id is the identity: it is the certificate's common name, and the server refuses events under
  any other name. The certificate is not tied to an IP address or a machine: whoever holds the
  .crt and the .key can connect as that host from anywhere. The key is the secret that makes the host.

Options:
  --dir DIR                       where the files are kept (default /etc/svmm/pki)
  --force                         replace a certificate that exists. Without it the command refuses.
                                  The CA is never replaced: a new CA would invalidate every agent.
  --additional-server-addr ADDR   init and web only: one more name or IP the server certificate covers
                                  (for example lab.internal or 172.16.96.102). Repeat it, or give a
                                  comma separated list.
  -h, --help                      this text

Primary and replicas:
  Run init once, on the primary. Every server node (the primary, each replica, and the floating IP
  or DNS name that moves between them) must be in the one server certificate, because after a
  failover the agents reach whichever node is primary and check the certificate against the name
  or address they dialled. So give every one of them at init time:
    sudo $prog init svmm.example.com --additional-server-addr 10.0.0.11,10.0.0.12,10.0.0.100
  (the primary, a replica and the floating IP). A replica gets no certificate of its own: copy
  server.crt, server.key and ca.crt from DIR on the primary to DIR on the replica (server.key
  root:svmm 0640, the others 0644). The web UI follows the same rule when you move its address.
  To add a node or address later: run init again with --force and the full list, copy the files
  to every node and restart svmm there. Agent certificates stay valid, as long as the CA is the
  same one.

The CA key (ca.key):
  Whoever has it can sign any certificate: a fake host, or a server the agents would trust. It is
  readable by root only and never by the svmm service; never put it on an agent.
  - Always keep an offline backup of it (encrypted, not on a running machine). If it is lost, a
    new CA means a new certificate on every host.
  - Copy it to the replicas too (root:root 0600), so a promoted replica can run agent and
    init --force. This is the recommended setup: root on a replica already has server.key and
    the cluster cookie, so ca.key adds little to what it can do.
  - Or keep it on the primary and the backup only, so replicas cannot make identities; then put
    it back on the new primary from the backup before adding a host after a failover.

Files in DIR: ca.crt ca.key server.crt server.key [web.crt web.key] <agent-id>.crt <agent-id>.key
Permissions: keys are readable by root only, except server.key and web.key, which the service user (group svmm)
reads; the script sets that itself when it runs as root and the group svmm exists. Certificates are 0644.

Examples:
  sudo $prog init svmm.example.com --additional-server-addr 172.16.96.102
  sudo $prog agent kvm1
  sudo $prog agent svma-rack4-kvm2   # an agent that runs with AGENT_ID=svma-rack4-kvm2

There is no revocation and no renewal yet (certificates last 825 days).
USAGE
}

die() { echo "$prog: $*" >&2; exit 1; }

[ $# -ge 1 ] || { usage; exit 1; }
cmd=$1
shift
case $cmd in
  -h | --help | help) usage; exit 0 ;;
  init | primary) cmd=server ;;
  web | gui | api) cmd=web ;;
  agent) cmd=host ;;
  *) usage >&2; die "unknown command: $cmd" ;;
esac

name=""
while [ $# -gt 0 ]; do
  case $1 in
    --dir) [ $# -ge 2 ] || die "--dir needs a value"; dir=$2; shift 2 ;;
    --dir=*) dir=${1#*=}; shift ;;
    --force) force=1; shift ;;
    --additional-server-addr | --additional_server_addr)
      [ $# -ge 2 ] || die "$1 needs a value"; extra+=("$2"); shift 2 ;;
    --additional-server-addr=* | --additional_server_addr=*) extra+=("${1#*=}"); shift ;;
    -h | --help) usage; exit 0 ;;
    -*) die "unknown option: $1" ;;
    *) [ -z "$name" ] || die "one name only (got '$name' and '$1')"; name=$1; shift ;;
  esac
done

[ -n "$name" ] || die "$cmd needs a name (see $prog help)"
command -v openssl >/dev/null 2>&1 || die "openssl is not installed"
case $name in *[!A-Za-z0-9._-]*) die "'$name' has characters that are not allowed in a name" ;; esac
if [ "$cmd" = host ]; then
  [ ${#extra[@]} -eq 0 ] || die "--additional-server-addr belongs to the init and web commands"
  case $name in svma-*) agent_id=$name ;; *) agent_id=svma-$name ;; esac
  case $agent_id in *[!A-Za-z0-9._-]*) die "'$agent_id' has characters that are not allowed" ;; esac
  case $agent_id in ca | server) die "'$agent_id' is reserved" ;; esac
fi

mkdir -p "$dir"
umask 077
cd "$dir"
dir=$(pwd -P)

# Refuse early, before anything is made.
target=$cmd
[ "$cmd" = host ] && target=$agent_id
if [ "$force" = 0 ] && { [ -e "$target.crt" ] || [ -e "$target.key" ]; }; then
  die "$dir/$target.crt exists; use --force to replace it${cmd:+ (the old one stops working when it is replaced)}"
fi

if [ ! -f ca.key ]; then
  [ "$cmd" != server ] || [ ! -f ca.crt ] || die "ca.crt is here but ca.key is not: run this on the server that made the CA"
  [ "$cmd" = server ] || die "there is no CA in $dir; run '$prog init <server-addr>' first"
  openssl ecparam -name prime256v1 -genkey -noout -out ca.key
  openssl req -new -x509 -key ca.key -sha256 -days 3650 -subj "/CN=SVMM private CA" \
    -addext "basicConstraints=critical,CA:TRUE" -addext "keyUsage=critical,keyCertSign,cRLSign" \
    -out ca.crt
  echo "created the CA ($dir/ca.crt)"
fi

ext=$(mktemp)
trap 'rm -f "$ext" "$target.csr" ca.srl' EXIT

if [ "$cmd" != host ]; then
  is_ip() { [[ $1 =~ ^[0-9]+(\.[0-9]+){3}$ ]] || [[ $1 == *:* ]]; }
  san="DNS:$name,DNS:localhost,IP:127.0.0.1"
  for list in ${extra[@]+"${extra[@]}"}; do
    IFS=, read -r -a items <<<"$list"
    for a in "${items[@]}"; do
      [ -n "$a" ] || continue
      case $a in *[!A-Za-z0-9._:-]*) die "'$a' is not a name or an address" ;; esac
      if is_ip "$a"; then san="$san,IP:$a"; else san="$san,DNS:$a"; fi
    done
  done
  printf 'basicConstraints=CA:FALSE\nkeyUsage=digitalSignature\nextendedKeyUsage=serverAuth\nsubjectAltName=%s\n' "$san" >"$ext"
  cn=$name
else
  printf 'basicConstraints=CA:FALSE\nkeyUsage=digitalSignature\nextendedKeyUsage=clientAuth\n' >"$ext"
  cn=$agent_id
fi

openssl ecparam -name prime256v1 -genkey -noout -out "$target.key"
openssl req -new -key "$target.key" -subj "/CN=$cn" -out "$target.csr"
openssl x509 -req -in "$target.csr" -CA ca.crt -CAkey ca.key -CAcreateserial \
  -sha256 -days 825 -extfile "$ext" -out "$target.crt" 2>/dev/null
chmod 600 "$target.key"
chmod 644 "$target.crt" ca.crt

if [ "$cmd" != host ]; then
  echo "issued $dir/$target.crt (CN=$cn; names: ${san//DNS:/}${san:+)}" | sed 's/IP://g'
  # The service user reads the key of the server and of the web UI, and no other.
  group=${SVMM_PKI_GROUP:-}
  if [ -z "$group" ] && [ "$dir" = /etc/svmm/pki ] && getent group svmm >/dev/null 2>&1; then group=svmm; fi
  if [ -n "$group" ] && [ "$(id -u)" = 0 ]; then
    chgrp "$group" "$target.key"
    chmod 640 "$target.key"
    echo "$target.key is readable by the group $group; ca.key stays readable by root only"
  elif [ -n "$group" ]; then
    echo "not root: run 'chgrp $group $dir/$target.key && chmod 640 $dir/$target.key' so the service can read it"
  fi
  if [ "$cmd" = web ]; then
    cat <<NEXT

Next: in /etc/svmm/svmm.conf set
  WEB_TLS_CERT=$dir/web.crt
  WEB_TLS_KEY=$dir/web.key
then restart the service: sudo systemctl restart svmm
(the agent channel keeps server.crt; browsers need to trust $dir/ca.crt or accept the warning)
NEXT
  else
    cat <<NEXT

Next:
  - start or restart the service: sudo systemctl restart svmm
  - back up $dir/ca.key offline, and copy it to the replicas (root only, 0600); never to an agent
  - add every compute node with: sudo $prog agent <host-id>
  - the web UI uses this certificate too; for another one: sudo $prog web <web-addr>
NEXT
  fi
else
  echo "issued $dir/$agent_id.crt for the host $name (agent id and CN: $agent_id)"
  cat <<NEXT

Put these on the host that runs the agent $agent_id (as root there), then restart the agent:
  1. Copy the three files to the host (the key is secret: use scp or similar, never email):
       $dir/$agent_id.crt   $dir/$agent_id.key   $dir/ca.crt
  2. On the host:
       sudo install -d -m 0755 /etc/svmm-agent/pki
       sudo install -m 0644 $agent_id.crt /etc/svmm-agent/pki/agent.crt
       sudo install -m 0600 $agent_id.key /etc/svmm-agent/pki/agent.key
       sudo install -m 0644 ca.crt        /etc/svmm-agent/pki/ca.crt
  3. In /etc/svmm-agent/agent.conf set SVMM_SERVER_ADDR=<server-addr>:1139 (the name given to
     '$prog init'). The agent id is $agent_id: that is what an agent on a host called
     "${agent_id#svma-}" uses by default; if the host is named otherwise, set AGENT_ID=$agent_id there
  4. sudo systemctl enable --now svmm-agent
  5. Delete the copies of the key from the server's and your own temporary places once installed.
     The server needs no restart: the agent connects with this certificate.
NEXT
fi
