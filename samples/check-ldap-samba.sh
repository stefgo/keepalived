#!/bin/sh
# Check script: the LDAP server of a Samba AD domain controller answers on
# LDAP and LDAPS. Sends an anonymous search for the root DSE on every port,
# which Samba answers without credentials, also with
# "ldap server require strong auth = yes". Over LDAPS the certificate is not
# verified; the check is about the service, not the certificate.
#
# Usage: check-ldap-samba.sh [HOST] [ldap:PORT | ldaps:PORT ...]
#   HOST    default 127.0.0.1
#   ports   default ldap:389 ldaps:636; the Global Catalog is ldap:3268
#           and ldaps:3269
#
# Exit code 0 when every port answers the search with success, otherwise 1.
# The script must be executable: nc runs it again for each connection.
set -uf

# Seconds for the connection and for the whole exchange, per port
TIMEOUT=3
# Seconds the server has to answer the search
ANSWER_WAIT=1

# LDAP messages (BER, octal): search request with base "", scope base,
# filter (objectClass=*) and attribute 1.1 (none)
SEARCH='\060\052\002\001\001\143\045\004\000\012\001\000\012\001\000\002\001\000\002\001\000\001\001\000\207\013\157\142\152\145\143\164\103\154\141\163\163\060\005\004\003\061\056\061'
# Unbind request, so that the server closes the connection. It follows the
# search after ANSWER_WAIT only: servers such as OpenLDAP handle both in
# parallel and would close the connection before answering the search.
UNBIND='\060\005\002\001\002\102\000'
# SearchResultDone with resultCode success, as printed by od
SUCCESS='65 07 0a 01 00'

# shellcheck disable=SC2059
request() {
  printf "$SEARCH"
  sleep "$ANSWER_WAIT"
  printf "$UNBIND"
}

if [ "${1:-}" = "--probe" ]; then
  # Run by nc -e: stdin and stdout are the connection; the answer goes as
  # hex to stderr, which the calling instance reads
  case "$2" in
    ldap)
      request &
      timeout "$TIMEOUT" od -An -v -tx1 >&2
      ;;
    ldaps)
      # ssl_client takes the connection as fd 3 and talks plain text on
      # its stdin and stdout
      exec 3<&0
      request \
        | timeout "$TIMEOUT" ssl_client -s 3 -I -n "$3" 2>/dev/null \
        | od -An -v -tx1 >&2
      ;;
  esac
  exit 0
fi

host=127.0.0.1
case "${1:-}" in
  '' | ldap:* | ldaps:*) ;;
  *)
    host=$1
    shift
    ;;
esac
[ $# -gt 0 ] || set -- ldap:389 ldaps:636

for target in "$@"; do
  proto=${target%%:*}
  port=${target#*:}
  case "$proto" in
    ldap | ldaps) ;;
    *)
      echo "check-ldap-samba: '$target' is neither ldap:PORT nor ldaps:PORT" >&2
      exit 1
      ;;
  esac
  answer=$(nc -w "$TIMEOUT" "$host" "$port" -e "$0" --probe "$proto" "$host" 2>&1 | tr -d '\n')
  case "$answer" in
    *"$SUCCESS"*) ;;
    *)
      echo "check-ldap-samba: no LDAP answer on $proto://$host:$port" >&2
      exit 1
      ;;
  esac
done
exit 0
