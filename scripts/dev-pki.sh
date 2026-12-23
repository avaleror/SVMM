#!/usr/bin/env bash
# svmm-pki: the private CAs of SVMM and their certificates: the agent channel (server and agents)
# and the cluster (primary and replicas).
# Needs only openssl. Installed by the package as `svmm-pki`.
set -euo pipefail

prog=svmm-pki
dir=${SVMM_PKI_DIR:-/etc/svmm/pki}
force=0
local=0
extra=()
node_extra=()

usage() {
  cat <<USAGE
Usage:
  $prog init <server-addr> [options]     make the CA (if missing) and the certificate of the agent channel
  $prog web <web-addr> [options]         make a separate certificate for the web UI and the API (optional)
  $prog agent <host-id> [options]        make the certificate of one agent (one compute host)
  $prog node <node-addr> [options]       make the cluster certificate of one SVMM server (primary or replica)
  $prog help

Run them with sudo, on the SVMM primary: the keys are written to --dir and the CA key never leaves it.

init <server-addr>   (also: primary)
  The certificate of the agent channel, server to agent. <server-addr> is what the agents use in
  SVMM_SERVER_ADDR: a DNS name (svmm.example.com) or, without DNS, an IP address (10.0.0.11); an IP
  is written as an IP entry, which clients that connect by IP require. The certificate also covers
  localhost and 127.0.0.1, and every --additional-server-addr (names or IPs, see below). Make it
  once, before the first start of the service.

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

node <node-addr>   (also: replica)
  The certificate a server node uses on the cluster link (Erlang distribution on CLUSTER_PORT,
  default 9100): primary and replicas encrypt it and accept only a node that shows a certificate of
  the cluster CA. That CA (cluster-ca.crt, cluster-ca.key) is made on the first use and is
  separate from the agents' CA: an agent's or the server's key cannot join the cluster.
  <node-addr> is the address the other nodes reach this one by, the host part of its node name:
  for the primary SERVER_IP (or DNS_CLUSTER_QUERY), for a replica its own address (the replica is
  replica@<its first IPv4 address> unless NODE_NAME says otherwise). The certificate also covers
  127.0.0.1, localhost, every --additional-node-addr and the FLOATING_IP of the configuration
  (read from the svmm.conf files here), because whichever node is promoted answers on it.
  The files are node-<node-addr>.crt and .key. --local installs them for this machine as
  node.crt and node.key (where svmm looks for them); otherwise copy them to the node, see the
  steps printed. With the default CLUSTER_TLS=auto, svmm turns cluster TLS on as soon as
  node.crt exists, so give every node its certificate, then restart them all.

Options:
  --dir DIR                       where the files are kept (default /etc/svmm/pki)
  --force                         replace a certificate that exists. Without it the command refuses.
                                  The CA is never replaced: a new CA would invalidate every agent.
  --additional-server-addr ADDR   init and web only: one more name or IP the server certificate covers
                                  (for example lab.internal or 172.16.96.102). Repeat it, or give a
                                  comma separated list.
  --additional-node-addr ADDR     node only: one more name or IP the node certificate covers (repeat it,
                                  or give a comma separated list)
  --local                         node only: also install the certificate for this machine
                                  (DIR/node.crt, node.key and cluster-ca.crt is already in DIR)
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

The cluster CA key (cluster-ca.key) follows the same rules as ca.key: root only, offline backup,
on the replicas too (so a promoted replica can add nodes), never on an agent.

Files in DIR: ca.crt ca.key server.crt server.key [web.crt web.key] <agent-id>.crt <agent-id>.key
              cluster-ca.crt cluster-ca.key node-<addr>.crt node-<addr>.key [node.crt node.key]
Permissions: keys are readable by root only, except server.key, web.key and node.key, which the service user (group svmm)
reads; the script sets that itself when it runs as root and the group svmm exists. Certificates are 0644.

Examples:
  sudo $prog init svmm.example.com --additional-server-addr 172.16.96.102
  sudo $prog agent kvm1
  sudo $prog agent svma-rack4-kvm2   # an agent that runs with AGENT_ID=svma-rack4-kvm2
  sudo $prog node 10.0.0.11 --local  # on the primary, for itself
  sudo $prog node 10.0.0.12          # on the primary, for a replica: then copy the files to it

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
  node | replica) cmd=node ;;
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
    --additional-node-addr | --additional_node_addr)
      [ $# -ge 2 ] || die "$1 needs a value"; node_extra+=("$2"); shift 2 ;;
    --additional-node-addr=* | --additional_node_addr=*) node_extra+=("${1#*=}"); shift ;;
    --local) local=1; shift ;;
    -h | --help) usage; exit 0 ;;
    -*) die "unknown option: $1" ;;
    *) [ -z "$name" ] || die "one name only (got '$name' and '$1')"; name=$1; shift ;;
  esac
done

if [ -z "$name" ]; then
  case $cmd in
    node) die "node needs the address of the node, for example: $prog node 10.0.0.12 (see $prog help)" ;;
    *) die "$cmd needs a name (see $prog help)" ;;
  esac
fi
if [ "$cmd" != node ]; then
  [ ${#node_extra[@]} -eq 0 ] || die "--additional-node-addr belongs to the node command"
  [ "$local" = 0 ] || die "--local belongs to the node command"
else
  [ ${#extra[@]} -eq 0 ] || die "the node command takes --additional-node-addr, not --additional-server-addr"
fi
command -v openssl >/dev/null 2>&1 || die "openssl is not installed"
case $name in *[!A-Za-z0-9._-]*) die "'$name' has characters that are not allowed in a name" ;; esac
if [ "$cmd" = host ]; then
  [ ${#extra[@]} -eq 0 ] || die "--additional-server-addr belongs to the init and web commands"
  case $name in svma-*) agent_id=$name ;; *) agent_id=svma-$name ;; esac
  case $agent_id in *[!A-Za-z0-9._-]*) die "'$agent_id' has characters that are not allowed" ;; esac
  case $agent_id in ca | server | node | cluster-ca | node-*) die "'$agent_id' is reserved" ;; esac
fi

mkdir -p "$dir"
umask 077
cd "$dir"
dir=$(pwd -P)

is_ip() { [[ $1 =~ ^[0-9]+(\.[0-9]+){3}$ ]] || [[ $1 == *:* ]]; }

# The value of KEY in the svmm configuration of this machine (the same files and order as svmm).
conf_value() {
  local files=() b d f
  for b in ${SVMM_PKI_CONF:-/usr/etc/svmm/svmm.conf /etc/svmm.conf /etc/svmm/svmm.conf}; do
    if [ -f "$b" ]; then files+=("$b"); fi
    for d in "$b".d/*.conf; do if [ -f "$d" ]; then files+=("$d"); fi; done
  done
  for f in ${files[@]+"${files[@]}"}; do
    sed -n "s/^[[:space:]]*$1[[:space:]]*=[[:space:]]*//p" "$f" 2>/dev/null || true
  done | tail -1 | sed 's/[[:space:]]*#.*$//' | tr -d "\"' "
}

# --- node: the cluster CA and the certificate of one server node ---
if [ "$cmd" = node ]; then
  target=node-$name
  if [ "$force" = 0 ] && { [ -e "$target.crt" ] || [ -e "$target.key" ]; }; then
    die "$dir/$target.crt exists; use --force to replace it (the node keeps the old one until you install the new one)"
  fi
  if [ "$local" = 1 ] && [ "$force" = 0 ] && { [ -e node.crt ] || [ -e node.key ]; }; then
    die "$dir/node.crt exists: this machine has a cluster certificate already; use --force to replace it"
  fi
  if [ ! -f cluster-ca.key ]; then
    if [ -f cluster-ca.crt ]; then
      die "$dir/cluster-ca.crt is here but cluster-ca.key is not. Node certificates are made where the cluster CA key is (the primary), then copied to the node; or put cluster-ca.key back here from its backup"
    fi
    openssl ecparam -name prime256v1 -genkey -noout -out cluster-ca.key
    openssl req -new -x509 -key cluster-ca.key -sha256 -days 3650 -subj "/CN=SVMM cluster CA" \
      -addext "basicConstraints=critical,CA:TRUE" -addext "keyUsage=critical,keyCertSign,cRLSign" \
      -out cluster-ca.crt
    echo "created the cluster CA ($dir/cluster-ca.crt), separate from the agents' CA"
  fi

  floating=$(conf_value FLOATING_IP)
  names=()
  add_name() {
    local a=$1 n
    [ -n "$a" ] || return 0
    case $a in *[!A-Za-z0-9._:-]*) die "'$a' is not a name or an address" ;; esac
    for n in ${names[@]+"${names[@]}"}; do [ "$n" = "$a" ] && return 0; done
    names+=("$a")
  }
  add_name "$name"
  for list in ${node_extra[@]+"${node_extra[@]}"}; do
    IFS=, read -r -a items <<<"$list"
    for a in "${items[@]}"; do add_name "$a"; done
  done
  [ -z "$floating" ] || add_name "$floating"
  add_name 127.0.0.1
  add_name localhost
  san=""
  for a in "${names[@]}"; do
    if is_ip "$a"; then san="$san,IP:$a"; else san="$san,DNS:$a"; fi
  done
  san=${san#,}

  ext=$(mktemp)
  trap 'rm -f "$ext" "$target.csr" cluster-ca.srl' EXIT
  printf 'basicConstraints=CA:FALSE\nkeyUsage=digitalSignature\nextendedKeyUsage=serverAuth,clientAuth\nsubjectAltName=%s\n' "$san" >"$ext"
  openssl ecparam -name prime256v1 -genkey -noout -out "$target.key"
  openssl req -new -key "$target.key" -subj "/CN=$name" -out "$target.csr"
  openssl x509 -req -in "$target.csr" -CA cluster-ca.crt -CAkey cluster-ca.key -CAcreateserial \
    -sha256 -days 825 -extfile "$ext" -out "$target.crt" 2>/dev/null
  chmod 600 "$target.key" cluster-ca.key
  chmod 644 "$target.crt" cluster-ca.crt
  echo "issued $dir/$target.crt for the node $name (covers: ${names[*]})"
  [ -z "$floating" ] || echo "  FLOATING_IP=$floating (from the configuration here) is included: the node that is primary answers on it"
  [ -n "$floating" ] || echo "  no FLOATING_IP in the configuration here; if you use one, add it with --additional-node-addr"

  group=${SVMM_PKI_GROUP:-}
  if [ -z "$group" ] && [ "$dir" = /etc/svmm/pki ] && getent group svmm >/dev/null 2>&1; then group=svmm; fi

  if [ "$local" = 1 ]; then
    cp -f "$target.crt" node.crt
    cp -f "$target.key" node.key
    chmod 644 node.crt
    chmod 600 node.key
    if [ -n "$group" ] && [ "$(id -u)" = 0 ]; then
      chgrp "$group" node.key
      chmod 640 node.key
      echo "installed for this machine: $dir/node.crt, $dir/node.key (readable by the group $group), $dir/cluster-ca.crt"
    else
      echo "installed for this machine: $dir/node.crt, $dir/node.key, $dir/cluster-ca.crt"
      [ -z "$group" ] || echo "not root: run 'chgrp $group $dir/node.key && chmod 640 $dir/node.key' so the service can read it"
    fi
    cat <<NEXT

Next:
  - with CLUSTER_TLS=auto (the default) svmm uses TLS on the cluster link from its next start.
    Every node of the cluster must: a node with TLS and a node without cannot reach each other.
    For each replica run here: sudo $prog node <replica-addr>, and install it there (the command
    prints how), then restart svmm on every node: sudo systemctl restart svmm
  - check the log of each node: journalctl -u svmm -b | grep 'Cluster link'
  - back up $dir/cluster-ca.key offline, with ca.key; never put it on an agent
NEXT
  else
    cat <<NEXT

Install it on the node $name (as root there):
  1. Copy these three files to the node (the key is secret: use scp or similar, never email):
       $dir/$target.crt   $dir/$target.key   $dir/cluster-ca.crt
  2. On the node (the package made the svmm group):
       sudo install -d -m 0755 /etc/svmm/pki
       sudo install -m 0644 $target.crt /etc/svmm/pki/node.crt
       sudo install -m 0640 -g svmm $target.key /etc/svmm/pki/node.key
       sudo install -m 0644 cluster-ca.crt /etc/svmm/pki/cluster-ca.crt
     If this node may be promoted to primary and should add nodes then, copy cluster-ca.key too:
       sudo install -m 0600 cluster-ca.key /etc/svmm/pki/cluster-ca.key
  3. Leave CLUSTER_TLS unset (auto) or set CLUSTER_TLS=on in the node's /etc/svmm/svmm.conf.
  4. sudo systemctl restart svmm on the node, then check its log:
       journalctl -u svmm -b | grep 'Cluster link'
     "Cluster link: TLS" means it is on; a replica that cannot reach the primary logs why, and
     what to do, every minute until it joins.
  5. Delete the copies of the key from temporary places once installed.
The primary must use cluster TLS too (sudo $prog node <primary-addr> --local, on the primary): a
node with TLS and a node without cannot reach each other.
NEXT
  fi
  exit 0
fi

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
  # An IP address must be an IP entry: clients that dial an IP check only those (OpenSSL, Go).
  if is_ip "$name"; then san="IP:$name,DNS:localhost,IP:127.0.0.1"; else san="DNS:$name,DNS:localhost,IP:127.0.0.1"; fi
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
