#!/usr/bin/env bash
# Experimental native WARP proxies on host loopback. No boot-time services.
set -euo pipefail
export PATH=/usr/sbin:/usr/bin:/sbin:/bin
die() { echo "$*" >&2; exit 1; }
help_text() {
  cat <<'EOF'
sudo bash warp-proxy.sh ID trial    # stops automatically after 180 seconds
sudo bash warp-proxy.sh ID start    # until stopped or rebooted
sudo bash warp-proxy.sh ID status|test|test-remote|logs|stop
sudo bash warp-proxy.sh ID cli COMMAND [ARGS ...]
sudo bash warp-proxy.sh ID remove   # delete inactive proxy's local registration
sudo bash warp-proxy.sh list
bash warp-proxy.sh tmux             # compact, cached 30s, no sudo
ID 1 uses 127.0.0.1:1081, ID 2 uses 1082, etc. Use IDs 1..64455.
Starting a proxy automatically accepts Cloudflare's terms. Each ID keeps
a separate registration. All local users can access the loopback proxy.
The service denies AF_INET6 sockets. For IPv4 destinations use curl -4
with socks5:// (local DNS). Test checks this path. Test-remote checks
socks5h:// (proxy DNS) and fails if the trace reports IPv6.
EOF
}
select_id() {
  [[ $1 =~ ^[1-9][0-9]{0,4}$ ]] && (( $1 <= 64455 )) || die "Expected ID 1..64455."
  id=$1
  port=$((1080 + id))
  unit=warp-local-proxy-$id.service
  state=/var/lib/warp-local-proxy-$id
  marker=/run/warp-local-proxy-$id.ready
}
case ${1:-} in
  -h|--help|'') help_text; exit ;;
  list|tmux) (( $# == 1 )) || die "Use $1 without an ID."; action=$1 ;;
  *) (( $# >= 2 )) || die "Expected ID and command. See --help."
     select_id "$1"; action=$2
     case $action in
       cli) (( $# >= 3 )) || die "Specify a warp-cli command." ;;
       trial|start|stop|status|test|test-remote|logs|remove) (( $# == 2 )) || die "Unexpected arguments." ;;
       *) die "Unknown command. See --help." ;;
     esac ;;
esac
[[ $action == tmux || $EUID == 0 ]] || die "Use sudo."
cd /
[[ -d /run/systemd/system ]] || die "Requires systemd."
if [[ $action == logs ]]; then exec journalctl -u "$unit" -n 100 --no-pager; fi
if [[ $action == stop ]]; then exec systemctl stop "$unit"; fi
if [[ $action == remove ]]; then
  exec 9>"/run/warp-local-proxy-$id.lock"
  flock -n 9 || die "Proxy $id is busy."
  [[ -d $state && ! -L $state && $(realpath -e -- "$state") == "$state" ]] ||
    die "No regular proxy directory for ID $id."
  status=$(systemctl show "$unit" -p ActiveState --value) || die "Cannot verify service state."
  [[ $status == inactive ]] || die "Proxy $id is $status. Only inactive proxies can be removed."
  awk -v path="$state" '$5 == path || index($5,path "/") == 1 {exit 1}' /proc/self/mountinfo ||
    die "Cannot safely remove a directory containing mounts."
  rm -rf --one-file-system -- "$state"
  echo "Removed local registration and settings for proxy $id."
  exit 0
fi

# This function runs only after unshare. Never change the host's mounts.
bootstrap() {
  set -euo pipefail
  [[ $(readlink /proc/self/ns/mnt) != "$1" ]] || exit 1
  local dns
  dns=$(cat /etc/resolv.conf)
  mount --make-rprivate /
  mount -t tmpfs -o mode=755,nosuid,nodev,size=64M tmpfs /run
  mount -t tmpfs -o mode=1777,nosuid,nodev,size=32M tmpfs /tmp
  mount -t tmpfs -o mode=755,nosuid,nodev,size=32M tmpfs /var/log
  mkdir -m 700 /run/upper /run/work /run/saved
  mount -t overlay overlay -o lowerdir=/etc,upperdir=/run/upper,workdir=/run/work /etc
  rm -f /etc/resolv.conf
  printf '%s\n' "$dns" > /etc/resolv.conf
  mount --bind "$2" /run/saved
  mount -t tmpfs -o mode=755,nosuid,nodev,size=16M tmpfs /var/lib
  mkdir /var/lib/dbus
  ln -s /etc/machine-id /var/lib/dbus/machine-id
  mkdir -m 700 /var/lib/cloudflare-warp
  mount --bind /run/saved /var/lib/cloudflare-warp
  mkdir -p /run/dbus /run/cloudflare-warp /var/log/cloudflare-warp
  dbus-daemon --system --fork --nopidfile
  touch "$3"
  exec setpriv --bounding-set=-sys_admin,-net_admin,-net_raw --no-new-privs warp-svc
}
get_pid() { systemctl show "$unit" -p MainPID --value; }
private_mounts() {
  [[ $pid =~ ^[1-9][0-9]*$ && -f /proc/$pid/root$marker &&
     ! /proc/$pid/ns/mnt -ef /proc/self/ns/mnt &&
     /proc/$pid/ns/net -ef /proc/self/ns/net &&
     /proc/$pid/root/var/lib/cloudflare-warp -ef $state ]]
}
cli() {
  local limit=$1
  shift
  private_mounts || return 1
  timeout -k 2 "$limit" nsenter -t "$pid" -m -r -- env -i PATH="$PATH" HOME=/tmp LANG=C \
    bash -c '[[ -f $1 ]] || exit 1; shift; exec setpriv --bounding-set=-sys_admin,-net_admin,-net_raw --no-new-privs warp-cli --accept-tos "$@"' _ "$marker" "$@"
}
listener() { ss -H -lntp "sport = :$port"; }
owns_listener() {
  local sockets
  sockets=$(listener) || return 1
  [[ $sockets != *$'\n'* && $sockets == *"pid=$pid,"* ]] &&
    awk -v endpoint="127.0.0.1:$port" '$4 == endpoint {ok=1} END {exit !ok}' <<<"$sockets"
}
test_proxy() {
  local response addr scheme=socks5
  [[ $action != test-remote ]] || scheme=socks5h
  if [[ $action != tmux ]]; then private_mounts && owns_listener || return 1; fi
  response=$(curl -q -4fsS --noproxy '' --proxy "$scheme://127.0.0.1:$port" \
    --connect-timeout 5 --max-time "${probe_limit:-12}" https://www.cloudflare.com/cdn-cgi/trace) || return 1
  grep -Eq '^warp=(on|plus)$' <<<"$response" || return 1
  addr=$(sed -n 's/^ip=//p' <<<"$response")
  if [[ ! $addr =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]]; then
    echo "Expected IPv4, trace returned ${addr:-no address} via $scheme." >&2
    return 1
  fi
  printf '%s\n' "$addr"
}
proxy_row() {
  local service ip=- pid probe_limit=6
  select_id "$1"
  service=$(systemctl is-active "$unit" 2>/dev/null || :)
  if [[ $service == active ]]; then
    if [[ $action == list ]]; then pid=$(get_pid 2>/dev/null || :); fi
    ip=$(test_proxy 2>/dev/null) || ip=unverified
  fi
  printf '%s %s %s %s\n' "$id" "$port" "${service:-unknown}" "$ip"
}
proxy_rows() {
  local dir n count=0
  for dir in /var/lib/warp-local-proxy-*; do
    n=${dir#/var/lib/warp-local-proxy-}
    [[ -d $dir && ! -L $dir && $n =~ ^[1-9][0-9]{0,4}$ ]] && (( n <= 64455 )) || continue
    proxy_row "$n" &
    count=$((count+1))
    if (( count % 8 == 0 )); then wait; fi
  done
  wait
}
if [[ $action == list ]]; then
  printf '%-6s %-20s %-14s %s\n' ID ENDPOINT SERVICE EGRESS
  proxy_rows | sort -n | while read -r n p service ip; do
    printf '%-6s %-20s %-14s %s\n' "$n" "127.0.0.1:$p" "$service" "$ip"
  done
  exit 0
fi
if [[ $action == tmux ]]; then
  umask 077
  cache=${XDG_RUNTIME_DIR:-$HOME/.cache}/warp-proxy
  mkdir -p -- "$cache"
  exec 8>"$cache/status.lock"
  flock -x 8
  if [[ -f $cache/status ]] && read -r stamp line < "$cache/status" &&
     [[ $stamp =~ ^[0-9]+$ ]] && (( EPOCHSECONDS >= stamp && EPOCHSECONDS - stamp < 30 )); then
    echo "$line"
    exit 0
  fi
  line=$(proxy_rows | sort -n | awk '
    $3 == "active" {
      ip = ($4 == "unverified" ? "?" : $4)
      printf "%s[%s] %s:%s", (n++ ? " | " : "WARP "), $1, $2, ip
    }
    END { if (!n) printf "WARP off" }')
  printf '%s %s\n' "$EPOCHSECONDS" "$line" > "$cache/status"
  echo "$line"
  exit 0
fi
if [[ $action == status || $action == test || $action == test-remote || $action == cli ]]; then
  pid=$(get_pid)
  private_mounts || die "Proxy $id unavailable."
  if [[ $action == cli ]]; then
    shift 2
    cli 30 "$@"
  elif [[ $action == status ]]; then
    cli 8 status
    listener
  else
    test_proxy || die "WARP IPv4 egress not verified at 127.0.0.1:$port."
  fi
  exit
fi
for bin in warp-svc warp-cli systemd-run nsenter unshare setpriv flock curl ss dbus-daemon timeout mount base64; do
  command -v "$bin" >/dev/null || die "Missing $bin"
done
[[ ! -e $marker && ! -L $state && /var/run -ef /run ]] || die "Unexpected host paths."
exec 9>"/run/warp-local-proxy-$id.lock"
flock -n 9 || die "Startup already in progress."
[[ $(systemctl show "$unit" -p LoadState --value) == not-found ]] || die "$unit already exists."
busy=$(listener)
[[ -z $busy ]] || die "TCP port $port is already in use. Choose another ID."
install -d -m 700 -o root -g root "$state"
limits=()
if [[ $action == trial ]]; then limits=(-p RuntimeMaxSec=180s); fi
program=$( { declare -f bootstrap; echo 'bootstrap "$@"'; } | base64 -w0)
systemd-run --collect --unit="$unit" -p Type=exec -p TimeoutStopSec=8s \
  -p 'RestrictAddressFamilies=~AF_INET6' \
  -p 'CapabilityBoundingSet=~CAP_NET_ADMIN CAP_NET_RAW CAP_NET_BIND_SERVICE' \
  -p NoNewPrivileges=yes -p ProtectKernelTunables=yes -p PrivateDevices=yes \
  "${limits[@]}" "$(command -v unshare)" --mount --propagation private -- \
  /bin/bash -c "source <(echo $program | base64 -d)" _ \
  "$(readlink /proc/self/ns/mnt)" "$state" "$marker"
pid=$(get_pid)
cleanup() {
  echo "Startup failed. Check sudo bash warp-proxy.sh $id logs" >&2
  if [[ $(get_pid) == "$pid" ]]; then systemctl stop "$unit" || :; fi
}
trap cleanup EXIT
trap 'exit 130' INT TERM HUP
for ((i=0;i<60;i++)); do
  if cli 3 status >/dev/null 2>&1; then break; fi
  [[ -d /proc/$pid ]] || break
  sleep .25
done
cli 5 status
if ! cli 10 registration show >/dev/null 2>&1; then
  [[ ! -f $state/.registered ]] || die "Cannot verify saved registration. Refusing to replace it."
  cli 40 registration new
fi
touch "$state/.registered"
cli 10 mode proxy
port_help=$(cli 5 proxy port --help)
if grep -Eq '^[[:space:]]+set[[:space:]]' <<<"$port_help"; then
  cli 10 proxy port set "$port"
else
  cli 10 proxy port "$port"
fi
cli 12 connect
for ((i=0;i<25;i++)); do
  if ip=$(test_proxy 2>/dev/null); then
    echo "socks5://127.0.0.1:$port  IPv4 egress $ip (curl -4, local DNS)"
    if [[ $action == trial ]]; then echo "Automatic stop 180 seconds after service launch."; fi
    trap - EXIT INT TERM HUP
    exit
  fi
  sleep 1
done
cli 5 status || :
listener
die "Could not verify the private loopback listener and WARP egress."
