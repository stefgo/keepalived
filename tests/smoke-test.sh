#!/bin/bash
#
# Checks an image before it is published: configuration, check, status and a
# failover between two containers. Runs in GitHub Actions, and locally:
#
#   tests/smoke-test.sh <image>
#
# Uses a Docker network of its own and removes everything afterwards.

set -euo pipefail

IMAGE=${1:?usage: $0 <image>}
NAME=keepalived-smoke-$$
SUBNET=172.31.253
VIP=$SUBNET.100
SAMPLES=$(cd "$(dirname "$0")/../samples" && pwd)

step() {
  echo
  echo "==> $*"
}

fail() {
  echo "FAILED: $*" >&2
  for node in a b; do
    echo "--- log of node $node" >&2
    docker logs "$NAME-$node" >&2 2>&1 || true
  done
  exit 1
}

cleanup() {
  docker rm -f "$NAME-a" "$NAME-b" "$NAME-dns" >/dev/null 2>&1 || true
  docker network rm "$NAME" >/dev/null 2>&1 || true
}
trap cleanup EXIT

# No "head" or "grep -q" behind a pipe: they stop reading early, and with
# pipefail the broken pipe would count as a failure.

# wait_for DESCRIPTION COMMAND... -> repeats COMMAND for up to 30 seconds
wait_for() {
  local what=$1
  shift
  for _ in $(seq 60); do
    if "$@" >/dev/null 2>&1; then
      echo "$what"
      return
    fi
    sleep 0.5
  done
  fail "$what: not within 30 seconds"
}

holds_vip() { docker exec "$NAME-$1" ip -4 addr show dev eth0 | grep -F "$VIP/"; }
lacks_vip() { ! holds_vip "$1"; }
healthy() { [ "$(docker inspect -f '{{.State.Health.Status}}' "$NAME-$1")" = healthy ]; }
status() { docker exec "$NAME-$1" entrypoint.sh status; }
# rated NODE SCRIPT RESULT -> keepalived itself gives SCRIPT that result
rated() { status "$1" | grep -E "^ +$2 +$3 "; }

common=(-e VRRP_INTERFACE=eth0 -e VRRP_1_NAME=VI_TEST -e VRRP_1_VIRTUAL_ROUTER_ID=51
  -e VRRP_1_VIRTUAL_IPS="$VIP/24" -e VRRP_1_AUTH_PASS=secret77)

step "Versions"
docker run --rm --entrypoint keepalived "$IMAGE" --version 2>&1 | sed -n 1p

step "The configuration is printed without the password"
config=$(docker run --rm "${common[@]}" "$IMAGE" config 2>&1) || fail "config: $config"
grep -F "$VIP/24" <<< "$config" || fail "config lacks the virtual address: $config"
! grep -F secret77 <<< "$config" || fail "config shows the password"

step "A container without an instance refuses to start"
if output=$(docker run --rm "$IMAGE" 2>&1); then
  fail "the container started: $output"
fi
grep "no VRRP instance configured" <<< "$output" || fail "unexpected message: $output"

# Every command with the result keepalived gives it. check has to agree; run by
# a shell, "chain" would succeed. "pipe" succeeds without checking anything.
names=(true false chain shell quoted pipe port noport ping wrongopt nopath blanks quotedprog
  escaped backslash empty)
commands=(
  "/bin/true"
  "/bin/false"
  "/usr/bin/test 1 = 1 && true"
  "/bin/sh -c 'true && true'"
  "/usr/bin/test 'a  b' = 'a  b'"
  "/bin/echo x | grep y"
  "/usr/bin/nc -z -w 1 127.0.0.1 5353"
  "/usr/bin/nc -z -w 1 127.0.0.1 5354"
  "/bin/ping -c 1 127.0.0.1"
  "/usr/bin/test -p /missing"
  "true"
  $' /usr/bin/test\t1  =\t1'
  "'/bin/true'"
  "/usr/bin/test a\\ b = 'a b'"
  "/usr/bin/test 'a\\\\b' = a\\\\b"
  "/usr/bin/test -n ''"
)
expected=(GOOD BAD BAD GOOD GOOD GOOD GOOD BAD GOOD BAD GOOD GOOD GOOD GOOD GOOD BAD)

scripts=()
for i in "${!names[@]}"; do
  n=$((i + 1))
  scripts+=(-e "VRRP_SCRIPT_${n}_NAME=${names[i]}" -e "VRRP_SCRIPT_${n}_SCRIPT=${commands[i]}"
    -e "VRRP_SCRIPT_${n}_INTERVAL=1" -e "VRRP_SCRIPT_${n}_WEIGHT=-1")
done
n=$((${#names[@]} + 1))
failover=(-e "VRRP_SCRIPT_${n}_NAME=failover" -e "VRRP_SCRIPT_${n}_SCRIPT=/bin/sh -c '! test -e /tmp/fail'"
  -e "VRRP_SCRIPT_${n}_INTERVAL=1" -e "VRRP_SCRIPT_${n}_FALL=2" -e "VRRP_SCRIPT_${n}_RISE=2"
  -e "VRRP_SCRIPT_${n}_WEIGHT=-60")

step "Start two nodes"
docker network create --subnet "$SUBNET.0/24" "$NAME" >/dev/null
# node NAME ADDRESS PEER PRIORITY
node() {
  docker run -d --name "$NAME-$1" --network "$NAME" --ip "$SUBNET.$2" --cap-add NET_ADMIN \
    --cap-add NET_BROADCAST --cap-add NET_RAW "${common[@]}" "${scripts[@]}" "${failover[@]}" \
    -e VRRP_1_UNICAST_SRC_IP="$SUBNET.$2" -e VRRP_1_UNICAST_PEERS="$SUBNET.$3" \
    -e VRRP_1_PRIORITY="$4" -e VRRP_1_TRACK_SCRIPTS="${names[*]} failover" "$IMAGE" >/dev/null
}
node a 11 12 150
node b 12 11 120
wait_for "node a is healthy" healthy a
wait_for "node b is healthy" healthy b
wait_for "node a holds the address" holds_vip a
wait_for "node b does not" lacks_vip b
# On both nodes, so that they lose the same priority
for node in a b; do
  docker exec -d "$NAME-$node" nc -lk -p 5353 -e /bin/true
  wait_for "node $node listens on port 5353" docker exec "$NAME-$node" nc -z -w 1 127.0.0.1 5353
done

step "check and keepalived agree"
if check=$(docker exec "$NAME-a" entrypoint.sh check 2>&1); then
  fail "check succeeded in spite of failing scripts: $check"
fi
echo "$check"
for i in "${!names[@]}"; do
  wait_for "keepalived rates ${names[i]} ${expected[i]}" rated a "${names[i]}" "${expected[i]}"
  result=OK
  [ "${expected[i]}" = GOOD ] || result=FAIL
  grep -qE "^${names[i]} +$result " <<< "$check" || fail "check does not report ${names[i]} as $result"
done
[ "$(grep -c "without a shell" <<< "$check")" -eq 2 ] || fail "check has to explain 'chain' and 'pipe', and only them"
warnings=$(docker logs "$NAME-a" 2>&1 | grep "WARNING: VRRP_SCRIPT_") || fail "no warning in the log"
echo "$warnings"
[ "$(wc -l <<< "$warnings")" -eq 2 ] || fail "only VRRP_SCRIPT_3 and VRRP_SCRIPT_6 deserve a warning"

step "A failing check moves the address, a recovered one moves it back"
docker exec "$NAME-a" touch /tmp/fail
wait_for "node b holds the address" holds_vip b
wait_for "node a gave it up" lacks_vip a
wait_for "keepalived rates failover BAD" rated a failover BAD
docker exec "$NAME-a" rm /tmp/fail
wait_for "node a holds the address again" holds_vip a
wait_for "node b gave it up" lacks_vip b
status a

step "A stopped node hands the address over"
docker stop "$NAME-a" >/dev/null
wait_for "node b holds the address" holds_vip b

# A stub in place of nslookup shows which port is asked
step "The AdGuard sample asks port 5300 by default"
docker run --rm -v "$SAMPLES:/samples:ro" --entrypoint /bin/sh "$IMAGE" -c '
  mkdir /stub
  printf "%s\n" "#!/bin/sh" "echo \"\$*\" > /tmp/args" > /stub/nslookup
  chmod +x /stub/nslookup
  PATH=/stub:$PATH /samples/check-dns-adguard.sh 2>/dev/null
  cat /tmp/args
' | grep -F -- "-port=5300 " || fail "the sample asks another port"

# The samples read the output of nslookup, which an Alpine update may change
step "The DNS samples against a DNS server"
docker run -d --name "$NAME-dns" --network "$NAME" alpine:3 sh -c '
  apk add -q --no-cache dnsmasq && exec dnsmasq -k --port=5300 --no-resolv --no-hosts \
    --address=/example.com/192.0.2.1 \
    --srv-host=_ldap._tcp.dc._msdcs.example.lan,dc1.example.lan,389
' >/dev/null
# sample NAME ARGUMENT... -> runs a sample next to the DNS server
sample() {
  local script=$1
  shift
  docker run --rm --network "container:$NAME-dns" -v "$SAMPLES:/samples:ro" \
    --entrypoint "/samples/$script" "$IMAGE" "$@"
}
# refused WHAT NAME ARGUMENT... -> the sample has to fail with its own message
refused() {
  local what=$1 output
  shift
  if output=$(sample "$@" 2>&1); then
    fail "$1 accepts $what"
  fi
  grep -F "${1%.sh}: no " <<< "$output" || fail "$1 on $what: $output"
}
wait_for "check-dns-adguard.sh finds a name" sample check-dns-adguard.sh
wait_for "check-dns-samba.sh finds a domain" sample check-dns-samba.sh example.lan 127.0.0.1 5300
refused "an unknown name" check-dns-adguard.sh 127.0.0.1 5300 missing.invalid
refused "a dead port" check-dns-adguard.sh 127.0.0.1 5301
refused "an unknown domain" check-dns-samba.sh other.lan 127.0.0.1 5300
refused "a dead port" check-dns-samba.sh example.lan 127.0.0.1 5301

echo
echo "Smoke test passed."
