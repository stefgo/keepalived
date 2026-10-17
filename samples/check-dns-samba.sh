#!/bin/sh
# Check script: the DNS server of a Samba AD domain controller answers for
# its domain. Asks for the SRV record that locates the domain controllers,
# which BIND serves from Samba's database, so the check fails when BIND runs
# but cannot read the AD zone.
#
# Usage: check-dns-samba.sh REALM [SERVER] [PORT]
#   REALM   DNS name of the domain, e.g. example.lan
#   SERVER  default 127.0.0.1
#   PORT    default 53
#
# Exit code 0 when at least one SRV record comes back, otherwise 1.
set -uf

realm=${1:?usage: $0 REALM [SERVER] [PORT]}
server=${2:-127.0.0.1}
port=${3:-53}
name=_ldap._tcp.dc._msdcs.$realm

answer=$(nslookup -type=SRV -port="$port" -timeout=2 -retry=1 "$name" "$server" 2>&1)
case "$answer" in
  *"service = "*) exit 0 ;;
esac
echo "check-dns-samba: no SRV record $name from $server:$port" >&2
exit 1
