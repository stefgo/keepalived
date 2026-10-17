#!/bin/sh
# Check script: AdGuard Home resolves a name. A blocked name counts as well,
# since AdGuard answers it with an address of its own.
#
# Usage: check-dns-adguard.sh [SERVER] [PORT] [NAME]
#   SERVER  default 127.0.0.1
#   PORT    default 5300, a port published on the loopback address only,
#           see README.md
#   NAME    default example.com
#
# Exit code 0 when an address comes back, otherwise 1.
set -uf

server=${1:-127.0.0.1}
port=${2:-5300}
name=${3:-example.com}

answer=$(nslookup -type=A -port="$port" -timeout=2 -retry=1 "$name" "$server" 2>&1)
# The "Address:" line of the server itself comes before the "Name:" line
case "$answer" in
  *"Name:"*"Address"*) exit 0 ;;
esac
echo "check-dns-adguard: no address for $name from $server:$port" >&2
exit 1
