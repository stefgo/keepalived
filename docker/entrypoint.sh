#!/bin/sh
# Generates /run/keepalived.conf from VRRP_* environment variables and starts
# keepalived with the VRRP subsystem only. A keepalived.conf mounted at
# /etc/keepalived/keepalived.conf takes precedence over the generated one.
#
# Modes instead of starting keepalived:
#   config  print the effective configuration
#   check   run every vrrp_script once and report the result
#   status  print state, priorities and script status of the running keepalived
set -euf

CUSTOM_CONF=/etc/keepalived/keepalived.conf
GENERATED_CONF=/run/keepalived.conf

log() { echo "entrypoint: $*"; }
die() { echo "entrypoint: ERROR: $*" >&2; exit 1; }

# var NAME -> value of the environment variable NAME (empty if unset)
var() { eval "printf '%s' \"\${$1:-}\""; }

# inst N KEY [DEFAULT] -> VRRP_<N>_<KEY>, else VRRP_<KEY>, else DEFAULT
inst() {
  _v=$(var "VRRP_${1}_${2}")
  [ -n "$_v" ] || _v=$(var "VRRP_${2}")
  printf '%s' "${_v:-${3:-}}"
}

# script N KEY [DEFAULT] -> VRRP_SCRIPT_<N>_<KEY>, else DEFAULT
script() {
  _v=$(var "VRRP_SCRIPT_${1}_${2}")
  printf '%s' "${_v:-${3:-}}"
}

is_int() {
  case "${1#-}" in
    '' | *[!0-9]*) return 1 ;;
  esac
}

# check_int LABEL VALUE MIN MAX
check_int() {
  is_int "$2" && [ "$2" -ge "$3" ] && [ "$2" -le "$4" ] \
    || die "$1 must be an integer between $3 and $4 (got '$2')"
}

check_name() {
  case "$2" in
    '' | *[!A-Za-z0-9_.-]*) die "$1 may only contain A-Z a-z 0-9 _ . - (got '$2')" ;;
  esac
}

is_true() {
  case "$1" in
    1 | true | TRUE | yes | YES | on | ON) return 0 ;;
  esac
  return 1
}

# words "a, b c" -> a b c
words() { printf '%s' "$1" | tr ',' ' '; }

# in_list ITEM LIST...
in_list() {
  _item=$1
  shift
  for _i in "$@"; do
    [ "$_i" = "$_item" ] && return 0
  done
  return 1
}

# count_blocks PREFIX -> number of consecutively numbered blocks PREFIX<n>_*
count_blocks() {
  _n=0
  while env | grep -q "^${1}$((_n + 1))_"; do
    _n=$((_n + 1))
  done
  # A gap in the numbering would silently drop every block behind it
  for _found in $(env | sed -n "s/^${1}\([0-9][0-9]*\)_.*/\1/p" | sort -un); do
    [ "$_found" -le "$_n" ] && [ "$_found" -ge 1 ] \
      || die "${1}${_found}_* is set, but ${1}$((_n + 1))_* is missing; number the blocks consecutively starting at 1"
  done
  echo "$_n"
}

# emit_block KEYWORD "a b c" -> KEYWORD { a b c }, one entry per line
emit_block() {
  echo "    $1 {"
  for _e in $2; do
    echo "        $_e"
  done
  echo "    }"
}

generate_global() {
  echo "global_defs {"
  echo "    router_id ${KEEPALIVED_ROUTER_ID:-$(hostname)}"
  echo "    script_user ${KEEPALIVED_SCRIPT_USER:-root}"
  echo "    enable_script_security"
  echo "}"
}

generate_script() {
  n=$1
  name=$(script "$n" NAME "chk_$n")
  check_name "VRRP_SCRIPT_${n}_NAME" "$name"
  # shellcheck disable=SC2086
  in_list "$name" $SCRIPT_NAMES && die "vrrp_script name '$name' is used more than once"
  SCRIPT_NAMES="$SCRIPT_NAMES $name"

  cmd=$(script "$n" SCRIPT)
  [ -n "$cmd" ] || die "VRRP_SCRIPT_${n}_SCRIPT is required"
  case "$cmd" in
    *\"*) die "VRRP_SCRIPT_${n}_SCRIPT must not contain double quotes; use single quotes or a script file" ;;
  esac

  interval=$(script "$n" INTERVAL 2)
  check_int "VRRP_SCRIPT_${n}_INTERVAL" "$interval" 1 3600

  echo
  echo "vrrp_script $name {"
  echo "    script \"$cmd\""
  echo "    interval $interval"

  timeout=$(script "$n" TIMEOUT)
  if [ -n "$timeout" ]; then
    check_int "VRRP_SCRIPT_${n}_TIMEOUT" "$timeout" 1 3600
    echo "    timeout $timeout"
  fi
  weight=$(script "$n" WEIGHT)
  if [ -n "$weight" ]; then
    check_int "VRRP_SCRIPT_${n}_WEIGHT" "$weight" -253 253
    echo "    weight $weight"
  fi
  fall=$(script "$n" FALL)
  if [ -n "$fall" ]; then
    check_int "VRRP_SCRIPT_${n}_FALL" "$fall" 1 1000
    echo "    fall $fall"
  fi
  rise=$(script "$n" RISE)
  if [ -n "$rise" ]; then
    check_int "VRRP_SCRIPT_${n}_RISE" "$rise" 1 1000
    echo "    rise $rise"
  fi
  user=$(script "$n" USER)
  if [ -n "$user" ]; then
    echo "    user $user"
  fi
  if is_true "$(script "$n" INIT_FAIL)"; then
    echo "    init_fail"
  fi
  echo "}"
}

generate_instance() {
  n=$1
  name=$(var "VRRP_${n}_NAME")
  name=${name:-VI_$n}
  check_name "VRRP_${n}_NAME" "$name"
  # shellcheck disable=SC2086
  in_list "$name" $INSTANCE_NAMES && die "vrrp_instance name '$name' is used more than once"
  INSTANCE_NAMES="$INSTANCE_NAMES $name"

  interface=$(inst "$n" INTERFACE)
  [ -n "$interface" ] || die "VRRP_${n}_INTERFACE (or VRRP_INTERFACE) is required"
  check_name "VRRP_${n}_INTERFACE" "$interface"

  vrid=$(inst "$n" VIRTUAL_ROUTER_ID)
  [ -n "$vrid" ] || die "VRRP_${n}_VIRTUAL_ROUTER_ID is required"
  check_int "VRRP_${n}_VIRTUAL_ROUTER_ID" "$vrid" 1 255
  # shellcheck disable=SC2086
  in_list "$interface/$vrid" $INSTANCE_VRIDS \
    && die "virtual router id $vrid is used more than once on interface $interface"
  INSTANCE_VRIDS="$INSTANCE_VRIDS $interface/$vrid"

  state=$(inst "$n" STATE BACKUP)
  case "$state" in
    MASTER | BACKUP) ;;
    *) die "VRRP_${n}_STATE must be MASTER or BACKUP (got '$state')" ;;
  esac

  priority=$(inst "$n" PRIORITY 100)
  check_int "VRRP_${n}_PRIORITY" "$priority" 1 254

  advert_int=$(inst "$n" ADVERT_INT 1)
  check_int "VRRP_${n}_ADVERT_INT" "$advert_int" 1 255

  vips=$(inst "$n" VIRTUAL_IPS)
  [ -n "$(printf '%s' "$vips" | tr -d ', ')" ] || die "VRRP_${n}_VIRTUAL_IPS is required"

  nopreempt=$(inst "$n" NOPREEMPT)
  if is_true "$nopreempt" && [ "$state" = MASTER ]; then
    die "VRRP_${n}_NOPREEMPT requires VRRP_${n}_STATE=BACKUP"
  fi

  auth_pass=$(inst "$n" AUTH_PASS)
  [ "${#auth_pass}" -le 8 ] || die "VRRP_${n}_AUTH_PASS must not be longer than 8 characters"
  case "$auth_pass" in
    *[[:space:]\"#!]*) die "VRRP_${n}_AUTH_PASS must not contain whitespace, quotes, # or !" ;;
  esac

  track_scripts=$(words "$(inst "$n" TRACK_SCRIPTS)")
  for s in $track_scripts; do
    # shellcheck disable=SC2086
    in_list "$s" $SCRIPT_NAMES \
      || die "VRRP_${n}_TRACK_SCRIPTS references unknown vrrp_script '$s' (defined:${SCRIPT_NAMES:- none})"
  done

  # notify is called on every state change, the others only on their own
  for key in NOTIFY NOTIFY_MASTER NOTIFY_BACKUP NOTIFY_FAULT NOTIFY_STOP; do
    cmd=$(inst "$n" "$key")
    case "$cmd" in
      *\"*) die "VRRP_${n}_${key} must not contain double quotes; use single quotes or a script file" ;;
    esac
    # keepalived only warns about a missing notify script and then skips it
    if [ -n "$cmd" ] && [ ! -x "${cmd%% *}" ]; then
      die "VRRP_${n}_${key}: '${cmd%% *}' does not exist or is not executable"
    fi
  done

  echo
  echo "vrrp_instance $name {"
  echo "    state $state"
  echo "    interface $interface"
  echo "    virtual_router_id $vrid"
  echo "    priority $priority"
  echo "    advert_int $advert_int"
  if is_true "$nopreempt"; then
    echo "    nopreempt"
  fi
  if [ -n "$auth_pass" ]; then
    echo "    authentication {"
    echo "        auth_type PASS"
    echo "        auth_pass $auth_pass"
    echo "    }"
  fi

  unicast_src_ip=$(inst "$n" UNICAST_SRC_IP)
  unicast_peers=$(words "$(inst "$n" UNICAST_PEERS)")
  if [ -n "$unicast_src_ip" ]; then
    echo "    unicast_src_ip $unicast_src_ip"
  fi
  if [ -n "$unicast_peers" ]; then
    emit_block unicast_peer "$unicast_peers"
  fi

  # Entries are comma-separated because one entry may contain spaces
  # (e.g. "192.168.1.100/24 dev eth0 label eth0:vip")
  echo "    virtual_ipaddress {"
  printf '%s\n' "$vips" | tr ',' '\n' | while read -r vip; do
    if [ -n "$vip" ]; then
      echo "        $vip"
    fi
  done
  echo "    }"

  track_interfaces=$(words "$(inst "$n" TRACK_INTERFACES)")
  if [ -n "$track_interfaces" ]; then
    emit_block track_interface "$track_interfaces"
  fi
  if [ -n "$track_scripts" ]; then
    emit_block track_script "$track_scripts"
  fi
  for key in NOTIFY NOTIFY_MASTER NOTIFY_BACKUP NOTIFY_FAULT NOTIFY_STOP; do
    cmd=$(inst "$n" "$key")
    if [ -n "$cmd" ]; then
      echo "    $(printf '%s' "$key" | tr '[:upper:]' '[:lower:]') \"$cmd\""
    fi
  done
  echo "}"
}

generate() {
  echo "# Generated by entrypoint.sh from VRRP_* environment variables"
  generate_global
  i=1
  while [ "$i" -le "$SCRIPT_COUNT" ]; do
    generate_script "$i"
    i=$((i + 1))
  done
  i=1
  while [ "$i" -le "$INSTANCE_COUNT" ]; do
    generate_instance "$i"
    i=$((i + 1))
  done
}

# uptime_cs -> time since boot in hundredths of a second
uptime_cs() { awk '{ printf "%d", $1 * 100 }' /proc/uptime; }

# insecure_path FILE -> why enable_script_security rejects FILE (empty if
# not). Same rules as keepalived: the file and every directory above it must
# be owned by root and must not be writable by others, nor by a group other
# than root; directories with the sticky bit are exempt from the latter.
insecure_path() {
  _p=$(realpath "$1")
  while :; do
    _s=$(stat -c '%u %g %A' "$_p")
    _uid=${_s%% *}
    _s=${_s#* }
    _gid=${_s%% *}
    _mode=${_s#* }
    if [ "$_uid" != 0 ]; then
      echo "$_p is not owned by root"
      return
    fi
    case "$_mode" in
      d????????[tT]) ;;
      ????????w?)
        echo "$_p is writable by others"
        return
        ;;
      ?????w????)
        if [ "$_gid" != 0 ]; then
          echo "$_p is writable by its group, which is not root"
          return
        fi
        ;;
    esac
    [ "$_p" = / ] && return
    _p=$(dirname "$_p")
  done
}

# report NAME RESULT DETAIL
report() { printf '%-20s %-5s %s\n' "$1" "$2" "$3"; }

# split_command COMMAND -> its words, one per line, split the way keepalived
# does it: at blanks, with single quotes keeping a word together and a
# backslash taking the next character as it is, inside quotes as well
split_command() {
  printf '%s\n' "$1" | awk -v q="'" '{
    n = length($0)
    for (i = 1; i <= n; i++) {
      c = substr($0, i, 1)
      if (c == "\\" && i < n) { w = w substr($0, ++i, 1); word = 1 }
      else if (c == q) { quoted = !quoted; word = 1 }
      else if (!quoted && (c == " " || c == "\t")) {
        if (word) print w
        w = ""; word = 0
      } else { w = w c; word = 1 }
    }
    if (word) print w
  }'
}

# needs_shell COMMAND -> true if COMMAND has shell syntax outside single quotes
needs_shell() {
  # shellcheck disable=SC2016
  case "$(printf '%s' "$1" | sed "s/'[^']*'//g")" in
    *[\&\|\;\<\>\`\$]*) return 0 ;;
  esac
  return 1
}

# has_escape COMMAND -> true if a backslash is followed by a letter or digit
has_escape() {
  # An escaped backslash does not escape what follows it
  case "$(printf '%s' "$1" | sed 's/\\\\//g')" in
    *\\[a-zA-Z0-9]*) return 0 ;;
  esac
  return 1
}

ESCAPE_HINT="keepalived turns \\t, \\n and the like into control characters, which check does not imitate; write \\\\ for a backslash"
SHELL_HINT="keepalived runs commands without a shell, so && | ; < > \$ and backquotes have no effect; use /bin/sh -c '...' or a script file"

# check_script N -> runs vrrp_script N once the way keepalived does
check_script() {
  n=$1
  name=$(script "$n" NAME "chk_$n")
  cmd=$(script "$n" SCRIPT)
  interval=$(script "$n" INTERVAL 2)
  # Without a timeout keepalived stops the script after one interval
  timeout=$(script "$n" TIMEOUT "$interval")
  user=$(script "$n" USER "${KEEPALIVED_SCRIPT_USER:-root}")
  user=${user%% *}

  prog=$(split_command "$cmd" | sed -n 1p)
  case "$prog" in
    /*) path=$prog ;;
    *) path=$(which "$prog" || true) ;;
  esac
  if [ -z "$path" ] || [ ! -e "$path" ]; then
    report "$name" FAIL "'$prog' does not exist"
    return 1
  fi
  problem=$(insecure_path "$path")
  if [ -n "$problem" ]; then
    report "$name" FAIL "insecure, keepalived disables it: $problem"
    return 1
  fi
  # shellcheck disable=SC2016
  if ! su -s /bin/sh "$user" -c 'test -x "$1"' sh "$path" 2>/dev/null; then
    report "$name" FAIL "'$path' is not executable for user $user"
    return 1
  fi

  # Without a shell of its own, like keepalived: the words of the command
  # become the arguments as they are. The dot in front of each keeps empty
  # ones at the end, which the command substitution would drop
  set --
  while IFS= read -r word; do
    set -- "$@" "${word#.}"
  done <<EOF
$(split_command "$cmd" | sed 's/^/./')
EOF

  start=$(uptime_cs)
  # The exit code comes as the last line, so the subshell waits for the
  # script itself and its "Terminated" for a killed script lands in the
  # captured output instead of the terminal. The "--" keeps su from taking
  # the options of the command for its own
  out=$(
    exec 2>&1
    # shellcheck disable=SC2016
    if timeout "$timeout" su -s /bin/sh "$user" -c 'exec "$@"' -- sh "$@"; then
      echo 0
    else
      echo "$?"
    fi
  )
  rc=${out##*[!0-9]}
  out=$(printf '%s' "${out%"$rc"}" | grep -v '^Terminated$' || true)
  elapsed=$(($(uptime_cs) - start))
  elapsed=$(printf '%d.%02ds' $((elapsed / 100)) $((elapsed % 100)))

  if [ "$rc" -eq 0 ]; then
    report "$name" OK "$elapsed (timeout ${timeout}s)"
  elif [ "$rc" -eq 143 ]; then
    report "$name" FAIL "timed out after ${timeout}s"
  else
    report "$name" FAIL "exit $rc after $elapsed (timeout ${timeout}s)"
  fi
  if [ "$rc" -ne 0 ]; then
    echo "    \$ $cmd"
    if [ -n "$out" ]; then
      printf '%s\n' "$out" | head -n 5 | sed 's/^/    /'
    fi
  fi
  # Also for a success: "echo x | grep y" always succeeds and checks nothing
  if needs_shell "$cmd"; then
    echo "    $SHELL_HINT"
  fi
  if has_escape "$cmd"; then
    printf '    %s\n' "$ESCAPE_HINT"
  fi
  [ "$rc" -eq 0 ]
}

# Runs every vrrp_script once and exits with 1 if one of them fails
check_scripts() {
  if [ "$SCRIPT_COUNT" -eq 0 ]; then
    log "no vrrp_script configured"
    exit "$1"
  fi
  failed=$1
  i=1
  while [ "$i" -le "$SCRIPT_COUNT" ]; do
    check_script "$i" || failed=1
    i=$((i + 1))
  done
  exit "$failed"
}

# Asks the running keepalived for its state and prints instances and scripts
show_status() {
  [ "$(cat /proc/1/comm 2>/dev/null)" = keepalived ] \
    || die "status needs the running keepalived; use: docker compose exec keepalived entrypoint.sh status"
  data=/tmp/keepalived.data
  rm -f "$data"
  kill -USR1 1
  # The VRRP child writes the file; the sections needed here are complete
  # once the following one has started
  i=0
  until grep -q '^------< Interfaces >' "$data" 2>/dev/null; do
    i=$((i + 1))
    [ "$i" -le 50 ] || die "keepalived did not write $data"
    sleep 0.1
  done
  awk '
    function value(v) { v = $0; sub(/^[^=]*= /, "", v); return v }
    /^------< / { section = $0; tracking = 0; next }
    section ~ /VRRP Topology/ {
      if (/^ VRRP Instance = /) { inst = value(); order[++n] = inst; tracking = 0 }
      else if (/^   State = /) state[inst] = value()
      else if (/^   Priority = /) prio[inst] = value()
      else if (/^   Effective priority = /) eff[inst] = value()
      else if (/^   Tracked scripts :/) tracking = 1
      else if (tracking && /^     /) { scripts[inst] = scripts[inst] " " $1; weight[inst, $1] = $3 }
      else tracking = 0
    }
    section ~ /VRRP Scripts/ {
      if (/^ VRRP Script = /) script = value()
      else if (/^   Status = /) status[script] = value()
      else if (/^   Insecure = yes/) insecure[script] = 1
    }
    END {
      for (i = 1; i <= n; i++) {
        inst = order[i]
        printf "%-20s %-7s priority %s, effective %s\n", inst, state[inst], prio[inst], eff[inst]
        k = split(scripts[inst], list, " ")
        for (j = 1; j <= k; j++) {
          s = list[j]
          effect = weight[inst, s] == 0 ? "FAULT on failure" : "weight " weight[inst, s]
          printf "  %-18s %-7s %s%s\n", s, status[s], effect, insecure[s] ? ", insecure" : ""
        }
      }
    }
  ' "$data"
}

MODE=${1:-}

if [ "$MODE" = status ]; then
  show_status
  exit 0
fi

case "$MODE" in
  config | check)
    # Also called through docker compose exec; the file of the running
    # keepalived stays untouched
    GENERATED_CONF=$(mktemp)
    trap 'rm -f "$GENERATED_CONF"' EXIT
    ;;
esac

if [ -f "$CUSTOM_CONF" ]; then
  [ "$MODE" != check ] || die "check only works with the VRRP_* variables, not with a mounted $CUSTOM_CONF"
  log "using mounted $CUSTOM_CONF, VRRP_* variables are ignored"
  CONF=$CUSTOM_CONF
else
  INSTANCE_COUNT=$(count_blocks VRRP_)
  SCRIPT_COUNT=$(count_blocks VRRP_SCRIPT_)
  [ "$INSTANCE_COUNT" -ge 1 ] \
    || die "no VRRP instance configured; set VRRP_1_* or mount $CUSTOM_CONF"

  SCRIPT_NAMES=""
  INSTANCE_NAMES=""
  INSTANCE_VRIDS=""
  CONF=$GENERATED_CONF
  generate > "$CONF"
  chmod 600 "$CONF"
  log "generated $CONF with $INSTANCE_COUNT VRRP instance(s) and $SCRIPT_COUNT vrrp_script(s)"
  # Only a warning: a host that runs today must not lose its virtual address
  # with an update of the image
  if [ "$MODE" != check ]; then
    i=1
    while [ "$i" -le "$SCRIPT_COUNT" ]; do
      if needs_shell "$(script "$i" SCRIPT)"; then
        log "WARNING: VRRP_SCRIPT_${i}_SCRIPT: $SHELL_HINT"
      fi
      i=$((i + 1))
    done
  fi
fi

if ! keepalived --config-test --use-file "$CONF"; then
  [ "$MODE" = check ] || die "keepalived rejected $CONF"
  # Run the scripts anyway, they show the reason in more detail
  log "ERROR: keepalived rejected the configuration"
  check_scripts 1
fi

if [ "$MODE" = check ]; then
  check_scripts 0
fi

if [ "$MODE" = config ]; then
  # Print the effective configuration without the password and exit
  sed 's/\(auth_pass\) .*/\1 ********/' "$CONF"
  exit 0
fi

# PID files survive a container restart and would block the start
rm -f /run/keepalived.pid /run/vrrp.pid /run/keepalived/keepalived.pid /run/keepalived/vrrp.pid

exec keepalived --dont-fork --log-console --vrrp --use-file "$CONF" "$@"
