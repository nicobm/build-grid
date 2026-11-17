#!/usr/bin/env bash
# podman-distcc - master.sh
#
# The master runs inside a NAT'd VM (GNOME Boxes), so the LAN cannot reach
# into it. The master therefore DIALS OUT to the slaves: every slave listens on
# tcp/47824 and the master opens one connection per job.
#
#   ./master.sh status                   find the slaves and show them
#   ./master.sh discover                 force a fresh LAN scan
#   ./master.sh run -- 'uname -a'        run a command on every slave
#   ./master.sh build -- make -j{slots}  same, for builds
#   ./master.sh distcc-env               print DISTCC_HOSTS for the slaves
#   ./master.sh secret                   print the shared secret
#
# The master never needs its own IP and never prompts for one: it only dials
# out. Slaves are found by scanning the LAN (and the result is cached), or you
# can list them in TD_SLAVES / /workspace/.config/slaves.
#
# Everything runs in a rootless podman container. The container sees no host
# filesystem: only the named volume podman-distcc-master-workspace.
set -u

SELF=$(readlink -f -- "${BASH_SOURCE[0]}")
SELF_DIR=$(dirname -- "$SELF")
VERSION=2.0.0

# ---------------------------------------------------------------------------
# configuration
TD_IMAGE=${TD_IMAGE:-localhost/podman-distcc:alpine}
TD_VOLUME=${TD_VOLUME:-podman-distcc-master-workspace}
TD_WORKDIR=${TD_WORKDIR:-/workspace}
TD_CONFIG_DIR=${TD_CONFIG_DIR:-$TD_WORKDIR/.config}
TD_CONFIG_FILE=${TD_CONFIG_FILE:-$TD_CONFIG_DIR/config.env}
TD_STATE=${TD_STATE:-$TD_WORKDIR/.state}
TD_SECRET=${TD_SECRET:-$TD_CONFIG_DIR/secret}
TD_SLAVES_FILE=${TD_SLAVES_FILE:-$TD_CONFIG_DIR/slaves}
TD_SLAVES_CACHE=${TD_SLAVES_CACHE:-$TD_CONFIG_DIR/slaves.cache}
TD_PORT=${TD_PORT:-47824}
TD_SCAN=${TD_SCAN:-}
TD_SCAN_TIMEOUT=${TD_SCAN_TIMEOUT:-2}
TD_SCAN_WORKERS=${TD_SCAN_WORKERS:-128}
TD_TIMEOUT=${TD_TIMEOUT:-900}
TD_WAIT=${TD_WAIT:-0}
TD_CPU=${TD_CPU:-100}
TD_NICE=${TD_NICE:-10}
TD_LIMIT_MODE=${TD_LIMIT_MODE:-auto}
TD_LAN_ONLY=${TD_LAN_ONLY:-1}
TD_MOUNT=${TD_MOUNT:-}
TD_IN_CONTAINER=${TD_IN_CONTAINER:-0}
TD_NO_CONTAINER=${TD_NO_CONTAINER:-${TD_NO_TOOLBOX:-0}}
TD_QUIET=${TD_QUIET:-0}
TD_HOSTS=${TD_HOSTS:-}
TD_DISTCC_PORT=${TD_DISTCC_PORT:-3632}
TD_NAME=${TD_NAME:-}

log() { printf '[master] %s\n' "$*" >&2; }
die() { printf '[master] error: %s\n' "$*" >&2; exit 2; }

in_container() {
    [ "${TD_IN_CONTAINER:-0}" = 1 ] && return 0
    [ -f /.dockerenv ] && return 0
    [ -f /run/.containerenv ] && return 0
    grep -qa 'container=' /proc/1/environ 2>/dev/null && return 0
    return 1
}

[ -r "$TD_CONFIG_FILE" ] && . "$TD_CONFIG_FILE"
[ -n "${TD_CPU_FROM_CLI:-}" ] && TD_CPU=$TD_CPU_FROM_CLI
TD_CPU=${TD_CPU:-100}
[[ $TD_CPU =~ ^[0-9]+$ ]] && [ "$TD_CPU" -ge 1 ] && [ "$TD_CPU" -le 100 ] ||
    die "CPU percent must be 1-100 (got '$TD_CPU')"

# ---------------------------------------------------------------------------
# secret + auth
load_secret() {
    mkdir -p "$TD_CONFIG_DIR" 2>/dev/null
    if [ -s "$TD_SECRET" ]; then SECRET=$(<"$TD_SECRET"); return 0; fi
    SECRET=$(openssl rand -hex 32) || die "openssl rand failed"
    printf '%s\n' "$SECRET" >"$TD_SECRET" 2>/dev/null &&
        chmod 600 "$TD_SECRET" 2>/dev/null ||
        die "cannot write $TD_SECRET"
    log "created the shared secret in $TD_SECRET"
}

hmac() { printf '%s' "$1" | openssl dgst -sha256 -hmac "$SECRET" 2>/dev/null | awk '{print $NF}'; }

# ---------------------------------------------------------------------------
# helpers
td_hostname() { printf '%s' "${TD_NAME:-${HOSTNAME:-$(cat /etc/hostname 2>/dev/null || echo localhost)}}"; }

nproc_eff() {
    local n
    n=$(nproc 2>/dev/null || echo 1)
    [ "$n" -ge 1 ] 2>/dev/null || n=1
    printf '%s' "$n"
}

slots_for() {
    local n p s
    n=$(nproc_eff); p=$TD_CPU
    [ "$p" -lt 1 ] && p=1; [ "$p" -gt 100 ] && p=100
    s=$(( n * p / 100 ))
    [ "$s" -lt 1 ] && s=1
    printf '%s' "$s"
}

render() { # $1=cmd $2=host $3=slots $4=total $5=dir(optional) $6=user(optional)
    local cmd=$1
    cmd=${cmd//\{slots\}/$3}
    cmd=${cmd//\{total_slots\}/$4}
    cmd=${cmd//\{host\}/$2}
    [ -n "${5:-}" ] && cmd=${cmd//\{dir\}/$5}
    [ -n "${6:-}" ] && cmd=${cmd//\{user\}/$6}
    printf '%s' "$cmd"
}

sha256_file() { sha256sum "$1" 2>/dev/null | awk '{print $1}'; }

# ---------------------------------------------------------------------------
# TCP protocol: one connection per job, no hub, no SSH
ping_remote() { # $1=host $2=port ; prints "host slots port version"
    local host=$1 port=$2
    timeout 6 bash -c '
        exec 3<>/dev/tcp/$0/$1 2>/dev/null || exit 1
        printf "TD1 PING %s\n" "$$" >&3
        IFS= read -r -t 4 line <&3 || { exec 3<&-; exit 1; }
        exec 3<&- 2>/dev/null
        case $line in "TD1 PONG "*) printf "%s\n" "${line#TD1 PONG }";; *) exit 1;; esac
    ' "$host" "$port"
}

run_remote() { # $1=host $2=port $3=cmd $4=cwd $5=tarfile $6=timeout ; prints stream, returns rc
    local host=$1 port=$2 cmd=$3 cwd=$4 tarfile=$5 tmo=$6
    local nonce ts auth id cmdlen syncsize synchash b64cwd hdr line rc=0 done=0

    # A dead host must not hang the whole run: probe first, with a timeout.
    timeout 3 bash -c 'exec 3<>/dev/tcp/$0/$1' "$host" "$port" 2>/dev/null || return 1

    nonce=$(openssl rand -hex 16)
    ts=$(date +%s)
    id="$$-$RANDOM"
    cmdlen=$(printf '%s' "$cmd" | wc -c | tr -d ' ')
    syncsize=0; synchash=
    if [ -n "$tarfile" ] && [ -s "$tarfile" ]; then
        syncsize=$(stat -c %s "$tarfile" 2>/dev/null || echo 0)
        synchash=$(sha256_file "$tarfile")
    fi
    b64cwd=$(printf '%s' "$cwd" | base64 | tr -d '\n')
    auth=$(hmac "v1
job
$nonce
$ts
$id
$tmo
$b64cwd
$cmdlen
$syncsize
$synchash")
    hdr="TD1 JOB $nonce $ts $auth $id $tmo $b64cwd $cmdlen $syncsize $synchash"

    exec 3<>"/dev/tcp/$host/$port" 2>/dev/null || return 1
    printf '%s\n' "$hdr" >&3
    printf '%s' "$cmd" >&3
    [ "$syncsize" -gt 0 ] && cat "$tarfile" >&3

    # First line: NEEDSECRET (first contact) or OK (after the command ran).
    IFS= read -r -t "$((tmo + 60))" line <&3 || { exec 3<&- 2>/dev/null; return 1; }
    if [ "$line" = "TD1 NEEDSECRET" ]; then
        printf 'TD1 SECRET %s\n' "$SECRET" >&3
        IFS= read -r -t "$((tmo + 60))" line <&3 || { exec 3<&- 2>/dev/null; return 1; }
    fi
    case $line in
        "TD1 OK "*) ;;
        "TD1 ERR "*) printf '%s\n' "${line#TD1 ERR }" >&2; exec 3<&- 2>/dev/null; return 1;;
        *) printf '%s\n' "$line" >&2; exec 3<&- 2>/dev/null; return 1;;
    esac

    while IFS= read -r -t "$((tmo + 60))" line <&3; do
        case $line in
            "TD1 DONE $nonce "*) rc=${line##* }; done=1; break;;
            *) printf '%s\n' "$line";;
        esac
    done
    exec 3<&- 2>/dev/null
    [ "$done" = 1 ] || return 1
    return "$rc"
}

# ---------------------------------------------------------------------------
# discovery: the master can reach the LAN (outbound through the VM's NAT), so
# it looks for slaves itself. No prompt, no hardcoded addresses.
slave_list() {
    local raw=${TD_SLAVES:-}
    if [ -z "$raw" ] && [ -r "$TD_SLAVES_FILE" ]; then
        raw=$(grep -v '^[[:space:]]*#' "$TD_SLAVES_FILE" 2>/dev/null | tr '\n' ' ')
    fi
    [ -z "$raw" ] && return 0
    printf '%s\n' "$raw" | tr ',' ' ' | tr -s ' \t\n' '\n' | grep -v '^$'
}

local_subnets() {
    ip -4 -o addr show scope global 2>/dev/null | awk '{print $4}' |
        while IFS=/ read -r ip mask; do
            [ -n "$ip" ] || continue
            case $ip in 127.*) continue;; esac
            printf '%s/%s\n' "$ip" "${mask:-24}"
        done
}

expand_spec() { # $1 = a.b.c.0/24 | a.b.c.d | a.b.c.d-e
    local spec=$1 a b c d i base end
    case $spec in
        */*)
            [ "${spec#*/}" = 24 ] || return 0
            spec=${spec%/*}
            IFS=. read -r a b c d <<<"$spec"
            [ -n "$d" ] || return 0
            for i in $(seq 1 254); do printf '%s.%s.%s.%s\n' "$a" "$b" "$c" "$i"; done
            ;;
        *-*)
            base=${spec%-*}; end=${spec##*-}
            IFS=. read -r a b c d <<<"$base"
            [ -n "$d" ] || return 0
            for i in $(seq "$d" "$end"); do printf '%s.%s.%s.%s\n' "$a" "$b" "$c" "$i"; done
            ;;
        *)
            printf '%s\n' "$spec"
            ;;
    esac
}

scan_candidates() {
    local spec s
    if [ -n "${TD_SCAN:-}" ]; then
        for spec in $TD_SCAN; do expand_spec "$spec"; done
        return 0
    fi
    for s in $(local_subnets); do expand_spec "$s"; done
    for s in 192.168.0.0/24 192.168.1.0/24 192.168.2.0/24; do expand_spec "$s"; done
}

scan_lan() {
    local found
    found=$(scan_candidates | sort -u |
        xargs -r -P "$TD_SCAN_WORKERS" -n 1 timeout "$TD_SCAN_TIMEOUT" bash -c '
            h=$2; p=$1
            exec 3<>/dev/tcp/$h/$p 2>/dev/null || exit 1
            printf "TD1 PING %s\n" "$$" >&3
            IFS= read -r -t 1 l <&3 || { exec 3<&-; exit 1; }
            exec 3<&- 2>/dev/null
            case $l in "TD1 PONG "*) printf "%s:%s\n" "$h" "$p";; esac
        ' _ "$TD_PORT" 2>/dev/null)
    [ -n "$found" ] && printf '%s\n' "$found"
}

probe_list() { # stdin: host[:port] lines ; prints the ones that answer
    local h port
    while IFS= read -r h; do
        [ -z "$h" ] && continue
        port=$TD_PORT
        case $h in *:*) port=${h##*:}; h=${h%:*};; esac
        ping_remote "$h" "$port" >/dev/null 2>&1 && printf '%s:%s\n' "$h" "$port"
    done
}

discover() { # $1=1 forces a fresh scan
    local force=${1:-0} found
    if [ "$force" != 1 ] && [ -s "$TD_SLAVES_CACHE" ]; then
        found=$(grep -v '^[[:space:]]*#' "$TD_SLAVES_CACHE" 2>/dev/null | probe_list)
        if [ -n "$found" ]; then printf '%s\n' "$found"; return 0; fi
    fi
    log "scanning the LAN for slaves on tcp/$TD_PORT (set TD_SCAN to narrow it)"
    found=$(scan_lan)
    if [ -n "$found" ]; then
        mkdir -p "$TD_CONFIG_DIR" 2>/dev/null
        printf '%s\n' "$found" >"$TD_SLAVES_CACHE" 2>/dev/null
        printf '%s\n' "$found"
        return 0
    fi
    return 1
}

ensure_slaves() {
    local list
    list=$(slave_list)
    [ -n "$list" ] && { printf '%s\n' "$list"; return 0; }
    discover
}

# ---------------------------------------------------------------------------
# sync helpers
tar_dir() { # $1 = dir, $2 = out file
    local dir=$1 out=$2
    ( cd "$dir" 2>/dev/null && tar -cf "$out" . 2>/dev/null ) || return 1
    [ -s "$out" ]
}

# ---------------------------------------------------------------------------
# local cpu cap
run_local() { # $1=cmd ; prints stream
    local cmd=$1
    local -a wrap=()
    if [ "$TD_CPU" -lt 100 ] && command -v cpulimit >/dev/null 2>&1; then
        wrap=(cpulimit -l "$TD_CPU" --)
    fi
    (
        cd "$TD_WORKDIR" 2>/dev/null || cd /
        if [ ${#wrap[@]} -gt 0 ]; then
            timeout -k 5 "$TD_TIMEOUT" nice -n "$TD_NICE" "${wrap[@]}" bash -lc "$cmd"
        else
            timeout -k 5 "$TD_TIMEOUT" nice -n "$TD_NICE" bash -lc "$cmd"
        fi
    ) 2>&1
}

# ---------------------------------------------------------------------------
# container backend
td_env_pairs() {
    local v
    for v in TD_IMAGE TD_VOLUME TD_WORKDIR TD_CONFIG_DIR TD_CONFIG_FILE TD_STATE \
             TD_SECRET TD_SLAVES_FILE TD_SLAVES_CACHE TD_PORT TD_SCAN \
             TD_SCAN_TIMEOUT TD_SCAN_WORKERS TD_TIMEOUT TD_CPU TD_NICE \
             TD_LIMIT_MODE TD_LAN_ONLY TD_MOUNT TD_IN_CONTAINER TD_QUIET \
             TD_HOSTS TD_DISTCC_PORT TD_SLAVES TD_NAME; do
        [ -n "${!v:-}" ] && printf '%s=%s\0' "$v" "${!v}"
    done
}

ensure_image() {
    podman image exists "$TD_IMAGE" 2>/dev/null && return 0
    local cf=$SELF_DIR/Containerfile
    [ -r "$cf" ] || die "image '$TD_IMAGE' is missing and there is no Containerfile in $SELF_DIR"
    log "image '$TD_IMAGE' is missing: building it now (the only step that needs internet)"
    podman build -t "$TD_IMAGE" -f "$cf" "$SELF_DIR" ||
        die "could not build the image. Without internet, build it elsewhere and 'podman save/load' it"
    log "image ready"
}

ensure_container() {
    [ "${TD_NO_CONTAINER:-0}" = 1 ] && return 0
    in_container && return 0

    command -v podman >/dev/null 2>&1 || die "podman not found"
    ensure_image
    podman volume exists "$TD_VOLUME" 2>/dev/null || podman volume create "$TD_VOLUME" >/dev/null

    local -a pairs pargs mounts
    mapfile -d '' -t pairs < <(td_env_pairs)
    local p
    for p in "${pairs[@]}"; do pargs+=(-e "$p"); done
    if [ -n "${TD_MOUNT:-}" ]; then
        [ -d "$TD_MOUNT" ] || die "TD_MOUNT is not a directory: $TD_MOUNT"
        mounts+=(-v "$TD_MOUNT:$TD_MOUNT:Z")
    fi

    local hn
    hn=$(hostname 2>/dev/null || cat /etc/hostname 2>/dev/null || echo localhost)

    log "entering rootless podman container ($TD_IMAGE, volume $TD_VOLUME)"
    exec podman run --rm \
        --name podman-distcc-master --replace \
        --network=host \
        --hostname "$hn" \
        --userns=keep-id \
        --security-opt label=disable \
        --security-opt no-new-privileges \
        -v "$TD_VOLUME:/workspace:Z" \
        -v "$SELF:/opt/podman-distcc/master.sh:ro,Z" \
        "${mounts[@]}" \
        -w /workspace \
        -e HOME=/workspace \
        -e TD_IN_CONTAINER=1 \
        -e TD_NAME="$hn" \
        "${pargs[@]}" \
        "$TD_IMAGE" bash /opt/podman-distcc/master.sh "$@"
}

# ---------------------------------------------------------------------------
# commands
cmd_secret() { load_secret; printf '%s\n' "$SECRET"; }

cmd_stop() {
    if podman container exists podman-distcc-master 2>/dev/null; then
        podman stop podman-distcc-master >/dev/null 2>&1 &&
            log "stopped podman-distcc-master" ||
            log "could not stop podman-distcc-master"
    else
        log "no master container running (it is ephemeral: it exits after each command)"
    fi
}

cmd_discover() {
    load_secret
    local found
    found=$(discover 1) || {
        log "no slaves answered on tcp/$TD_PORT"
        log "  narrow the search:  TD_SCAN=\"192.168.1.0/24\" ./master.sh discover"
        log "  or list them:       TD_SLAVES=\"192.168.1.60 192.168.1.61\" ./master.sh status"
        return 2
    }
    printf '%s\n' "$found"
}

cmd_status() {
    load_secret
    local list h port info hh ss pp vv n=0
    list=$(ensure_slaves)
    if [ -z "$list" ]; then
        log "no slaves found on tcp/$TD_PORT"
        log "  narrow the search:  TD_SCAN=\"192.168.1.0/24\" ./master.sh status"
        log "  or list them:       TD_SLAVES=\"192.168.1.60 192.168.1.61\" ./master.sh status"
        return 2
    fi
    printf '%-20s %-12s %6s %6s %s\n' HOST USER SLOTS PORT VERSION
    while IFS= read -r h; do
        [ -z "$h" ] && continue
        port=$TD_PORT
        case $h in *:*) port=${h##*:}; h=${h%:*};; esac
        if ! info=$(ping_remote "$h" "$port" 2>/dev/null); then
            printf '%-20s %-12s %6s %6s %s\n' "$h" - - "$port" unreachable
            continue
        fi
        read -r hh ss pp vv uu <<<"$info"
        printf '%-20s %-12s %6s %6s %s\n' "$hh" "${uu:--}" "$ss" "$pp" "$vv"
        n=$((n + 1))
    done <<<"$list"
    [ "$n" -gt 0 ] || return 2
}

cmd_distcc_env() {
    load_secret
    local list h port info hh ss pp vv hosts=() n=0
    list=$(ensure_slaves)
    while IFS= read -r h; do
        [ -z "$h" ] && continue
        port=$TD_PORT
        case $h in *:*) port=${h##*:}; h=${h%:*};; esac
        info=$(ping_remote "$h" "$port" 2>/dev/null) || continue
        read -r hh ss pp vv uu <<<"$info"
        hosts+=("$h:$TD_DISTCC_PORT"); n=$((n + 1))
    done <<<"$list"
    [ "$n" -gt 0 ] || { log "no slaves reachable"; return 2; }
    printf 'DISTCC_HOSTS="%s"\n' "${hosts[*]}"
    printf 'export DISTCC_HOSTS\n'
}

cmd_run() {
    load_secret
    local sync_src='' cwd='' local_run=0 timeout_s=$TD_TIMEOUT wait_s=$TD_WAIT quiet=$TD_QUIET
    local -a host_filter=()
    while [ $# -gt 0 ]; do
        case $1 in
            --sync) sync_src=${2:-}; shift 2;;
            --cwd) cwd=${2:-}; shift 2;;
            --local) local_run=1; shift;;
            --timeout) timeout_s=${2:-900}; shift 2;;
            --wait) wait_s=${2:-0}; shift 2;;
            --hosts) IFS=',' read -r -a host_filter <<<"${2:-}"; shift 2;;
            --quiet) quiet=1; shift;;
            --) shift; break;;
            *) break;;
        esac
    done
    local cmd="$*"
    [ -n "$cmd" ] || die "no command. Usage: ./master.sh run -- <command>"

    local list
    list=$(ensure_slaves)
    if [ -z "$list" ] && [ "$wait_s" -gt 0 ]; then
        local deadline=$(( $(date +%s) + wait_s ))
        while [ "$(date +%s)" -lt "$deadline" ]; do
            list=$(discover 1 2>/dev/null)
            [ -n "$list" ] && break
            sleep 1
        done
    fi
    if [ -z "$list" ] && [ "$local_run" = 0 ]; then
        log "no slaves found on tcp/$TD_PORT"
        log "  narrow the search:  TD_SCAN=\"192.168.1.0/24\" ./master.sh run -- '<cmd>'"
        log "  or list them:       TD_SLAVES=\"192.168.1.60 192.168.1.61\" ./master.sh run -- '<cmd>'"
        return 2
    fi

    local tarfile=''
    if [ -n "$sync_src" ]; then
        [ -d "$sync_src" ] || die "--sync: not a directory: $sync_src"
        tarfile=$(mktemp /tmp/td-sync.XXXXXX.tar)
        tar_dir "$sync_src" "$tarfile" || die "--sync: could not tar $sync_src"
    fi

    local -a hosts=() ports=() names=() slots=() users=()
    local h port info hh ss pp vv uu total=0
    while IFS= read -r h; do
        [ -z "$h" ] && continue
        port=$TD_PORT
        case $h in *:*) port=${h##*:}; h=${h%:*};; esac
        if [ ${#host_filter[@]} -gt 0 ]; then
            local ok=0 f
            for f in "${host_filter[@]}"; do
                [ "$f" = "$h" ] || [ "$f" = "$h:$port" ] && ok=1
            done
            [ "$ok" = 1 ] || continue
        fi
        if info=$(ping_remote "$h" "$port" 2>/dev/null); then
            read -r hh ss pp vv uu <<<"$info"
        else
            log "slave $h:$port is unreachable"
            continue
        fi
        hosts+=("$h"); ports+=("$port"); names+=("$hh"); slots+=("$ss"); users+=("${uu:-}")
        total=$(( total + ss ))
    done <<<"$list"

    if [ "$local_run" = 1 ]; then
        total=$(( total + $(slots_for) ))
    fi
    if [ ${#hosts[@]} -eq 0 ] && [ "$local_run" = 0 ]; then
        log "no slaves selected"
        return 2
    fi

    local tmp; tmp=$(mktemp -d /tmp/td-run.XXXXXX)
    local i
    for i in "${!hosts[@]}"; do
        local rcmd
        rcmd=$(render "$cmd" "${names[$i]}" "${slots[$i]}" "$total" "" "${users[$i]}")
        (
            local rc=0 out
            out=$(run_remote "${hosts[$i]}" "${ports[$i]}" "$rcmd" "${cwd:-$TD_WORKDIR}" \
                "$tarfile" "$timeout_s" 2>&1) || rc=$?
            printf '%s\n' "$out" >"$tmp/$i"
            printf '%s\n' "$rc" >"$tmp/$i.rc"
        ) &
    done
    if [ "$local_run" = 1 ]; then
        local lcmd
        lcmd=$(render "$cmd" "$(td_hostname)" "$(slots_for)" "$total" "$TD_WORKDIR" "${USER:-unknown}")
        (
            local rc=0
            run_local "$lcmd" >"$tmp/local" 2>&1 || rc=$?
            printf '%s\n' "$rc" >"$tmp/local.rc"
        ) &
    fi
    wait

    local worst=0 rc
    for i in "${!hosts[@]}"; do
        rc=$(cat "$tmp/$i.rc" 2>/dev/null || echo 1)
        if [ "$quiet" = 1 ] && [ "$rc" -eq 0 ]; then continue; fi
        local label=${names[$i]}
        [ -n "${users[$i]:-}" ] && label="$label (${users[$i]})"
        printf '===== %s exit=%s =====\n' "$label" "$rc"
        cat "$tmp/$i" 2>/dev/null
        printf '\n'
        [ "$rc" -ne 0 ] && worst=1
    done
    if [ "$local_run" = 1 ]; then
        rc=$(cat "$tmp/local.rc" 2>/dev/null || echo 1)
        if [ "$quiet" = 1 ] && [ "$rc" -eq 0 ]; then :; else
            printf '===== local exit=%s =====\n' "$rc"
            cat "$tmp/local" 2>/dev/null
            printf '\n'
        fi
        [ "$rc" -ne 0 ] && worst=1
    fi
    rm -rf "$tmp"
    [ -n "$tarfile" ] && rm -f "$tarfile"
    return "$worst"
}

# ---------------------------------------------------------------------------
usage() {
    cat >&2 <<'EOF'
podman-distcc - master.sh

The master connects OUT to the slaves. That is the only topology that works
when the master runs in a NAT'd VM (GNOME Boxes) and the host cannot be touched.
It never needs its own IP and never asks for one.

  ./master.sh status                  find the slaves and show them
  ./master.sh discover                force a fresh LAN scan
  ./master.sh run -- <command>        run a command on every slave, print logs
  ./master.sh build -- make -j{slots}
  ./master.sh distcc-env              print DISTCC_HOSTS for the slaves
  ./master.sh secret                  print the shared secret
  ./master.sh stop                    stop a running master job (normally it exits alone)

  ./master.sh                         same as `status` (default action)
  ./master.sh 80                      same, and cap this machine at 80% for --local

Slaves are found automatically: the master scans the LAN on tcp/47824 and
caches what it finds. If your LAN is not a common 192.168.x range, or the
slaves use another port, say so once:

  TD_SCAN="192.168.5.0/24" ./master.sh status
  TD_SLAVES="192.168.5.60 192.168.5.61" ./master.sh run -- 'uname -a'
  TD_SLAVES="192.168.5.60:47924" ./master.sh status

Placeholders in <command>:
  {slots}        cores of that slave (already capped by its CPU limit)
  {total_slots}  sum of all cores
  {dir}          working directory on that slave
  {host}         slave name
  {user}         user running the slave

Options for run/build:
  --sync DIR      mirror DIR to every slave before running; {dir} is the copy
  --cwd DIR       working directory on the slave (default: /workspace)
  --hosts LIST    only these slaves (comma separated)
  --local         also run on this machine
  --timeout SEC   per-slave timeout (default 900)
  --wait SEC      wait up to SEC for slaves to appear (default 0)
  --quiet         only print the slaves that failed
EOF
}

# ---------------------------------------------------------------------------
# main
CPU_FROM_CLI=0
case ${1:-} in
    -h|--help|help) usage; exit 0;;
    [1-9]|[1-9][0-9]|100) TD_CPU=$1; CPU_FROM_CLI=1; shift;;
    *[!0-9]*) ;;
esac
[ "$CPU_FROM_CLI" = 1 ] && export TD_CPU_FROM_CLI=$TD_CPU

CMD=${1:-status}
[ $# -gt 0 ] && shift

# `stop` acts on the host: the master container is ephemeral, so there is
# nothing to enter. Handle it before ensure_container.
case $CMD in
    stop) cmd_stop; exit $?;;
esac

ensure_container "$CMD" "$@"

case $CMD in
    run|build)   cmd_run "$@";;
    status)      cmd_status "$@";;
    discover)    cmd_discover "$@";;
    distcc-env)  cmd_distcc_env "$@";;
    secret)      cmd_secret;;
    -h|--help|help) usage;;
    *)           die "unknown command '$CMD' (run --help)";;
esac
