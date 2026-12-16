#!/usr/bin/env bash

wireguard_port="${WIREGUARD_PORT:-51820}"
wireguard_mtu="${WIREGUARD_MTU:-1280}"

if [ ! -f /etc/wireguard/wg0.conf ]; then
  server_private="$(wg genkey)"
  server_public=$(echo -n "${server_private}" | wg pubkey)

  cat >/etc/wireguard/wg0.conf <<EOF
[Interface]
PrivateKey = $server_private
Address = 10.0.0.254/32
ListenPort = $wireguard_port
MTU = $wireguard_mtu
SaveConfig = false
EOF

  if [[ ${DOMAIN} && ${PEERS} ]]; then
    count=${PEERS//[a-z]/}
    for peer_number in $(seq $count); do
      peer_private="$(wg genkey)"
      peer_public=$(echo -n "${peer_private}" | wg pubkey)

      cat >/etc/wireguard/peer$peer_number.conf <<EOF
[Interface]
PrivateKey = $peer_private
Address = 10.0.0.$peer_number/32
MTU = $wireguard_mtu
SaveConfig = false

[Peer]
PublicKey = $server_public
Endpoint = $DOMAIN:$wireguard_port
AllowedIPs = 10.0.0.254/32
PersistentKeepalive = 10
EOF

      cat >>/etc/wireguard/wg0.conf <<EOF

[Peer]
PublicKey = $peer_public
AllowedIPs = 10.0.0.$peer_number/32
EOF
    done
  fi
fi

mkdir -p /etc/haproxy

cat >/etc/haproxy/haproxy.cfg <<HAPROXYCFG
global
    log stdout format raw local0
    maxconn ${HAPROXY_MAXCONN:-512}
    user haproxy
    group haproxy
    chroot /

defaults
    mode tcp
    log global
    option tcplog
    timeout connect 5s
    timeout client  1h
    timeout server  1h
    timeout tunnel  24h

HAPROXYCFG

cat >>/etc/haproxy/haproxy.cfg <<'HAPROXYRESOLVER'
resolvers container_dns
    parse-resolv-conf
    hold valid 10s
    timeout resolve 1s
    timeout retry 1s

HAPROXYRESOLVER

IFS=',' read -ra SERVICE <<<"$SERVICES"
for serv in "${SERVICE[@]}"; do
  [ -z "$serv" ] && continue

  service_parts=(${serv//\:/ })
  peer_number=${service_parts[0]//[a-z]/}
  service_hostname=${service_parts[1]}
  container_port=${service_parts[2]}
  expose_port_as=${service_parts[3]}

  if [[ ${DOMAIN} && ${PEERS} ]]; then
    target_host="10.0.0.$peer_number"
    target_port="$expose_port_as"
  else
    target_host="$service_hostname"
    target_port="$container_port"
  fi

  cat >>/etc/haproxy/haproxy.cfg <<HAPROXYSRV
frontend svc_${expose_port_as}
    bind :${expose_port_as}
    default_backend svc_${expose_port_as}_back

backend svc_${expose_port_as}_back
    server ${service_parts[0]} ${target_host}:${target_port} check inter 10s fall 5 rise 1 init-state fully-up init-addr last,libc,none resolvers container_dns
HAPROXYSRV
done

# Compose starts containers concurrently, so give backend hostnames a moment
# to appear in DNS before starting HAProxy.
for host in $(awk '/^    server / { sub(/:[0-9]+$/, "", $3); print $3 }' /etc/haproxy/haproxy.cfg); do
  for _ in $(seq "${HAPROXY_DNS_WAIT:-10}"); do
    getent hosts "$host" >/dev/null 2>&1 && break
    sleep 1
  done
done

if ! haproxy -c -f /etc/haproxy/haproxy.cfg; then
  echo "$(date): Invalid HAProxy configuration, aborting"
  exit 1
fi

echo "$(date): Starting Wireguard"
# Run wg-quick through bash explicitly instead of relying on its #! shebang.
# On hosts with Ubuntu's apparmor_restrict_unprivileged_userns=1 and rootless
# Docker, executing the script directly makes later execve() calls (readlink,
# etc.) fail with EACCES, which crash-loops the container.
WG_QUICK="$(command -v wg-quick)"
bash "$WG_QUICK" up wg0

echo "$(date): Starting HAProxy"
haproxy -W -db -f /etc/haproxy/haproxy.cfg &
haproxy_pid=$!

finish() {
  echo "$(date): Shutting down Wireguard"
  kill "$haproxy_pid" 2>/dev/null
  timeout 5 bash "$WG_QUICK" down wg0

  exit 0
}

trap finish TERM INT QUIT

wg

while :; do
  if [ $(timeout 5 wg | wc -l) == 0 ]; then
    exit 1
  fi

  if ! kill -0 "$haproxy_pid" 2>/dev/null; then
    echo "$(date): HAProxy exited unexpectedly, restarting container"
    exit 1
  fi

  sleep 10
done
