#!/usr/bin/env bash
# toolbox-distcc - slave.sh
#
# Worker node. Run it and forget about it: it finds the master on the LAN,
# connects OUT to it (works behind NAT / GNOME Boxes user networking) and
# waits for build/test jobs, which it runs inside a container
# (toolbox on Fedora, or rootless podman with Alpine).
#
#   ./slave.sh                 start the worker (re-execs into the toolbox)
#   ./slave.sh 70              same, but never use more than 70% of this machine
#   ./slave.sh --distccd       also start distccd (needs inbound TCP, see README)
#   ./slave.sh --master 1.2.3.4  force the master address
#   ./slave.sh --status        show what is running on this machine
#   ./slave.sh --stop          stop the local worker
#
# No SSH, no inbound ports, no fixed list of machines. LAN only.
set -uo pipefail

TD_VERSION=1
SELF=$(readlink -f -- "${BASH_SOURCE[0]}")

# ---------------------------------------------------------------------------
# configuration (file first, environment wins)
# ---------------------------------------------------------------------------
TD_CONFIG_DIR=${TD_CONFIG_DIR:-${XDG_CONFIG_HOME:-$HOME/.config}/toolbox-distcc}
TD_CONFIG_FILE=${TD_CONFIG_FILE:-$TD_CONFIG_DIR/config.env}
# shellcheck disable=SC1090
[ -r "$TD_CONFIG_FILE" ] && . "$TD_CONFIG_FILE"

TD_SECRET=${TD_SECRET:-}
TD_MASTER=${TD_MASTER:-}
TD_PORT=${TD_PORT:-47824}                    # master hub (TCP, outbound)
TD_DISCOVER_PORT=${TD_DISCOVER_PORT:-47823}  # discovery (UDP)
TD_CONTAINER=${TD_CONTAINER:-build-env}
TD_BACKEND=${TD_BACKEND:-auto}   # auto | toolbox | podman | host
TD_IMAGE=${TD_IMAGE:-}          # empty = autodetect local image
TD_ENROLL=${TD_ENROLL:-1}       # 1 = a new slave gets the secret on first contact
TD_WORKDIR=${TD_WORKDIR:-$HOME/.cache/toolbox-distcc/jobs}
TD_STATE=${TD_STATE:-$HOME/.cache/toolbox-distcc/state}
# CPU cap, in percent of the WHOLE machine (100 = no cap).
TD_CPU=${TD_CPU:-100}
if [ -z "${TD_SLOTS:-}" ]; then
    TD_SLOTS=$(( $(nproc 2>/dev/null || echo 1) * TD_CPU / 100 ))
    TD_SLOTS_DERIVED=1
fi
[ "${TD_SLOTS:-0}" -lt 1 ] && TD_SLOTS=1
TD_NICE=${TD_NICE:-0}
TD_SOCAT=${TD_SOCAT:-socat}
TD_DISTCC_PORT=${TD_DISTCC_PORT:-3632}
TD_ALLOW=${TD_ALLOW:-"192.168.0.0/16 10.0.0.0/8 172.16.0.0/12"}
TD_PIDFILE=${TD_PIDFILE:-$TD_STATE/slave.pid}
TD_DISTCC_PIDFILE=${TD_DISTCC_PIDFILE:-$TD_STATE/distccd.pid}
# Where to look for the master, in order. 10.0.2.2 is the QEMU/GNOME Boxes
# gateway, i.e. the host running the VM: if the master runs on that host the
# worker finds it with zero configuration.
TD_MASTER_CANDIDATES=${TD_MASTER_CANDIDATES:-"127.0.0.1 10.0.2.2 255.255.255.255"}

# ---------------------------------------------------------------------------
# helpers
# ---------------------------------------------------------------------------
log() { printf '[slave] %s\n' "$*" >&2; }
die() { log "error: $*"; exit 1; }

usage() { sed -n '2,15p' "$SELF" | sed 's/^# \{0,1\}//'; }

sq() { printf "'%s'" "$(printf '%s' "$1" | sed "s/'/'\\\\''/g")"; }
rand_hex() { openssl rand -hex "${1:-16}"; }
hmac() { printf '%s' "$1" | openssl dgst -sha256 -hmac "$TD_SECRET" -r | awk '{print $1}'; }
td_hostname() { local h; h=$(hostname 2>/dev/null || cat /proc/sys/kernel/hostname); printf '%s' "${h%%.*}"; }

# First N CPU ids this process is allowed to run on (for the taskset fallback).
td_first_cpus() {
    local want=$1 list out="" n=0 a b i part
    list=$(awk '/^Cpus_allowed_list:/{print $2}' /proc/self/status 2>/dev/null)
    [ -n "$list" ] || { printf '0-%s' "$(( want - 1 ))"; return; }
    local IFS=,
    for part in $list; do
        case $part in
            *-*) a=${part%-*}; b=${part#*-} ;;
            *)   a=$part; b=$part ;;
        esac
        for (( i = a; i <= b; i++ )); do
            out+="${out:+,}$i"
            n=$(( n + 1 ))
            if [ "$n" -ge "$want" ]; then printf '%s' "$out"; return; fi
        done
    done
    printf '%s' "$out"
}

# Cap a command to PCT percent of the whole machine and exec it.
# 100 (or more) means no cap. Order: systemd CPUQuota -> cpulimit -> taskset.
td_limit() { # pct cmd...
    local pct=$1; shift
    local n quota
    n=$(nproc 2>/dev/null || echo 1)
    if [ "$pct" -ge 100 ] || [ "$pct" -le 0 ]; then
        exec nice -n "$TD_NICE" "$@"
    fi
    quota=$(( pct * n ))
    case ${TD_LIMIT_MODE:-auto} in
        systemd)
            exec systemd-run --user --scope -q -p "CPUQuota=${quota}%" -- nice -n "$TD_NICE" "$@" ;;
        cpulimit)
            exec cpulimit -l "$quota" -- nice -n "$TD_NICE" "$@" ;;
        taskset)
            exec taskset -c "$(td_first_cpus "$(( (n * pct + 99) / 100 ))")" nice -n "$TD_NICE" "$@" ;;
        none)
            exec nice -n "$TD_NICE" "$@" ;;
        *)
            if command -v systemd-run >/dev/null 2>&1 &&
                systemd-run --user --scope -q -p CPUQuota=100% -- true >/dev/null 2>&1; then
                exec systemd-run --user --scope -q -p "CPUQuota=${quota}%" -- nice -n "$TD_NICE" "$@"
            fi
            if command -v cpulimit >/dev/null 2>&1; then
                exec cpulimit -l "$quota" -- nice -n "$TD_NICE" "$@"
            fi
            exec taskset -c "$(td_first_cpus "$(( (n * pct + 99) / 100 ))")" nice -n "$TD_NICE" "$@"
            ;;
    esac
}

in_container() {
    [ -f /run/.containerenv ] || [ -f /.containerenv ] || [ -n "${container:-}" ]
}

need_socat() {
    command -v "$TD_SOCAT" >/dev/null 2>&1 ||
        die "socat not found. Inside the toolbox run:
  sudo dnf install -y socat"
}

load_secret() {
    [ -n "$TD_SECRET" ] && { export TD_SECRET; return 0; }
    local f=$TD_CONFIG_DIR/secret
    [ -r "$f" ] && TD_SECRET=$(<"$f")
    export TD_SECRET
    return 0
}

save_secret() {
    mkdir -p "$TD_CONFIG_DIR"
    chmod 700 "$TD_CONFIG_DIR" 2>/dev/null
    ( umask 077; printf '%s\n' "$TD_SECRET" > "$TD_CONFIG_DIR/secret" )
    log "saved the master secret in $TD_CONFIG_DIR/secret"
}

# Re-exec inside the isolation backend when we are on the immutable host.
#   TD_BACKEND=auto     toolbox if the container exists, else podman, else host
#   TD_BACKEND=toolbox  force toolbox
#   TD_BACKEND=podman   force rootless podman (never root)
#   TD_BACKEND=host     no isolation, run directly
td_env_pairs() {
    local v
    for v in TD_NO_TOOLBOX TD_SECRET TD_MASTER TD_PORT TD_DISCOVER_PORT TD_CONTAINER \
        TD_WORKDIR TD_STATE TD_SLOTS TD_NICE TD_SOCAT TD_CPU TD_LIMIT_MODE \
        TD_DISTCC_PORT TD_ALLOW TD_PIDFILE TD_DISTCC_PIDFILE TD_MASTER_CANDIDATES \
        TD_BACKEND TD_IMAGE TD_ENROLL; do
        printf '%s\0' "$v=${!v:-}"
    done
}

toolbox_first_container() {
    toolbox list -c 2>/dev/null | awk 'NR > 1 && NF {
        if ($2 ~ /^[0-9a-f]+$/) print $3; else print $2
    }' | head -1
}

container_image() {
    local img
    for img in ${TD_IMAGE:-} \
        localhost/toolbox-distcc:alpine \
        docker.io/library/alpine:latest \
        alpine:latest; do
        [ -n "$img" ] || continue
        podman image exists "$img" 2>/dev/null && { printf '%s' "$img"; return 0; }
    done
    return 1
}

ensure_container() {
    [ "${TD_NO_TOOLBOX:-0}" = 1 ] && return 0
    in_container && return 0

    # If the default container name is not there, use whatever toolbox has.
    if command -v toolbox >/dev/null 2>&1 &&
        ! toolbox list -c 2>/dev/null | grep -qw -- "$TD_CONTAINER"; then
        local alt
        alt=$(toolbox_first_container)
        [ -n "$alt" ] && TD_CONTAINER=$alt
    fi

    local backend=${TD_BACKEND:-auto}
    if [ "$backend" = auto ]; then
        if command -v toolbox >/dev/null 2>&1 &&
            toolbox list -c 2>/dev/null | grep -qw -- "$TD_CONTAINER"; then
            backend=toolbox
        elif command -v podman >/dev/null 2>&1 && container_image >/dev/null; then
            backend=podman
        else
            backend=host
        fi
    fi

    local -a pairs pargs
    mapfile -d '' -t pairs < <(td_env_pairs)

    case $backend in
        toolbox)
            if ! toolbox list -c 2>/dev/null | grep -qw -- "$TD_CONTAINER"; then
                die "toolbox container '$TD_CONTAINER' does not exist. Create it with:
  toolbox create -c $TD_CONTAINER
  toolbox run -c $TD_CONTAINER sudo dnf install -y socat distcc gcc gcc-c++ make"
            fi
            log "entering toolbox container '$TD_CONTAINER'"
            exec toolbox run -c "$TD_CONTAINER" -- env "${pairs[@]}" bash "$SELF" "$@"
            ;;
        podman)
            local img
            img=$(container_image) || die "no local podman image found. Build it once (needs internet):
  podman build -t localhost/toolbox-distcc:alpine -f Containerfile.alpine .
after that everything runs offline on the LAN."
            local p
            for p in "${pairs[@]}"; do pargs+=(-e "$p"); done
            log "entering rootless podman container ($img)"
            exec podman run --rm --network=host --userns=keep-id \
                --security-opt label=disable \
                -v "$HOME:$HOME" -v "$PWD:$PWD" -w "$PWD" \
                -e HOME="$HOME" -e USER="${USER:-}" \
                "${pargs[@]}" "$img" bash "$SELF" "$@"
            ;;
        host)
            log "warning: no toolbox container and no podman image, running on the host"
            return 0
            ;;
        *)
            die "unknown TD_BACKEND=$backend (use auto, toolbox, podman or host)"
            ;;
    esac
}

distcc_running() {
    [ -f "$TD_DISTCC_PIDFILE" ] &&
        kill -0 "$(cat "$TD_DISTCC_PIDFILE" 2>/dev/null)" 2>/dev/null
}

# ---------------------------------------------------------------------------
# discovery: ask "is there a master at this address?"
# ---------------------------------------------------------------------------
probe_master() {
    local addr=$1 out
    out=$(printf 'TD1 PING v=%s\n' "$TD_VERSION" |
        timeout 4 "$TD_SOCAT" -T 2 - "UDP4-DATAGRAM:$addr:$TD_DISCOVER_PORT,broadcast" 2>/dev/null)
    case $out in
        *"TD1 PONG"*) return 0 ;;
    esac
    return 1
}

find_master() {
    local cand
    if [ -n "$TD_MASTER" ]; then
        printf '%s\n' "$TD_MASTER"
        return 0
    fi
    if [ -s "$TD_STATE/master" ]; then
        cand=$(<"$TD_STATE/master")
        if probe_master "$cand"; then
            printf '%s\n' "$cand"
            return 0
        fi
        rm -f "$TD_STATE/master"
    fi
    for cand in $TD_MASTER_CANDIDATES; do
        if probe_master "$cand"; then
            mkdir -p "$TD_STATE"
            printf '%s\n' "$cand" > "$TD_STATE/master"
            printf '%s\n' "$cand"
            return 0
        fi
    done
    return 1
}

# ---------------------------------------------------------------------------
# job execution
# ---------------------------------------------------------------------------
relay_payload() { # $1 = bytes, stdin -> stdout
    local size=$1
    local full=$(( size / 1048576 )) rem=$(( size % 1048576 ))
    local k=$(( rem / 1024 )) b=$(( rem % 1024 ))
    [ "$full" -gt 0 ] && dd bs=1M count="$full" iflag=fullblock 2>/dev/null
    [ "$k" -gt 0 ] && dd bs=1k count="$k" iflag=fullblock 2>/dev/null
    [ "$b" -gt 0 ] && dd bs=1 count="$b" iflag=fullblock 2>/dev/null
    return 0
}

do_job() { # jobid timeout cwd_len cmd_len
    local jobid=$1 timeout=$2 cwd_len=$3 cmd_len=$4
    local cwd cmd dir rc
    cwd=$(dd bs=1 count="$cwd_len" iflag=fullblock <&3 2>/dev/null)
    cmd=$(dd bs=1 count="$cmd_len" iflag=fullblock <&3 2>/dev/null)
    dir=${cwd:--}
    [ "$dir" = "-" ] && dir=$HOME

    if [ ! -d "$dir" ]; then
        printf 'td: working directory does not exist: %s\n' "$dir" >&3
        printf '\nTD1 EXIT 66 %s\n' "$jobid" >&3
        return 0
    fi
    (
        cd "$dir" || exit 1
        td_limit "$TD_CPU" timeout -k 5 "$timeout" bash -lc "$cmd"
    ) >&3 2>&1
    rc=$?
    printf '\nTD1 EXIT %s %s\n' "$rc" "$jobid" >&3
}

do_sync() { # jobid size hash
    local jobid=$1 size=$2 hash=$3
    local dest=$TD_WORKDIR/$jobid
    if [ -f "$dest/.td-sync-hash" ] && [ "$(<"$dest/.td-sync-hash")" = "$hash" ]; then
        relay_payload "$size" <&3 >/dev/null
        printf 'TD1 SYNCED 0 %s\n' "$dest" >&3
        return 0
    fi
    mkdir -p "$dest" || { printf 'TD1 ERR cannot create %s\n' "$dest" >&3; return 1; }
    if ! relay_payload "$size" <&3 | tar -xzf - -C "$dest"; then
        printf 'TD1 ERR untar failed\n' >&3
        return 1
    fi
    printf '%s\n' "$hash" > "$dest/.td-sync-hash"
    printf 'TD1 SYNCED %s %s\n' "$size" "$dest" >&3
}

serve_jobs() {
    local tmp hdr
    tmp=$(mktemp -d "${TMPDIR:-/tmp}/td-slave.XXXXXX") || return 1
    while :; do
        if ! timeout 180 dd bs=512 count=1 iflag=fullblock of="$tmp/hdr" <&3 2>/dev/null; then
            rm -rf "$tmp"; return 1
        fi
        [ -s "$tmp/hdr" ] || { rm -rf "$tmp"; return 1; }
        local -a f
        read -r -a f < "$tmp/hdr"
        case ${f[1]:-} in
            JOB)  do_job "${f[2]}" "${f[3]}" "${f[4]}" "${f[5]}" ;;
            SYNC) do_sync "${f[2]}" "${f[3]}" "${f[4]}" ;;
            PING) printf 'TD1 PONG\n' >&3 ;;
            BYE)  rm -rf "$tmp"; return 0 ;;
            *)    printf 'TD1 ERR unknown command\n' >&3 ;;
        esac
    done
}

connect_and_serve() {
    local master=$1
    local ts nonce auth host distcc workdir_b64 line

    # NOTE: never put 2>/dev/null on this line: `exec` with redirections
    # applies them to the shell permanently, which would silence every log.
    exec 9>&2 2>/dev/null
    exec 3<>"/dev/tcp/$master/$TD_PORT"
    local rc=$?
    exec 2>&9 9>&-
    [ "$rc" -eq 0 ] || return 1

    # First contact: ask the master for the shared secret (LAN trust-on-first-use).
    if [ -z "$TD_SECRET" ]; then
        printf 'TD1 ENROLL v=%s host=%s ts=%s nonce=%s\n' \
            "$TD_VERSION" "$(td_hostname)" "$(date +%s)" "$(rand_hex 16)" >&3
        IFS= read -r -t 10 line <&3 || { exec 3<&-; return 1; }
        case $line in
            "TD1 ENROLLED "*)
                TD_SECRET=${line#TD1 ENROLLED }
                export TD_SECRET
                save_secret
                ;;
            *)
                log "enrollment refused: $line"
                log "copy ~/.config/toolbox-distcc/secret from the master, or enable TD_ENROLL=1 there"
                exec 3<&-; return 1
                ;;
        esac
    fi

    host=$(td_hostname)
    distcc=$(distcc_running && echo 1 || echo 0)
    workdir_b64=$(printf '%s' "$TD_WORKDIR" | base64 -w0)
    ts=$(date +%s)
    nonce=$(rand_hex 16)
    auth=$(hmac "$(printf 'v1\nhello\n%s\n%s\n%s\n%s\n%s\n%s' \
        "$ts" "$nonce" "$host" "$TD_SLOTS" "$distcc" "$workdir_b64")")

    printf 'TD1 HELLO v=%s host=%s slots=%s distcc=%s workdir=%s ts=%s nonce=%s auth=%s\n' \
        "$TD_VERSION" "$host" "$TD_SLOTS" "$distcc" \
        "$workdir_b64" "$ts" "$nonce" "$auth" >&3

    IFS= read -r -t 10 line <&3 || { exec 3<&-; return 1; }
    case $line in
        "TD1 WELCOME"*) ;;
        *) log "master rejected us: $line"; exec 3<&-; return 1 ;;
    esac
    log "connected to master $master:$TD_PORT as $host ($TD_SLOTS slots)"
    serve_jobs
    exec 3<&-
    return 1
}

serve() {
    ensure_container "$@"
    need_socat
    load_secret
    mkdir -p "$TD_STATE" "$TD_WORKDIR"
    printf '%s\n' "$$" > "$TD_PIDFILE"
    trap 'rm -f "$TD_PIDFILE"; exit 0' INT TERM

    local backoff=1 master
    while :; do
        if master=$(find_master); then
            if connect_and_serve "$master"; then
                backoff=1
            else
                log "connection to $master lost, retrying in ${backoff}s"
            fi
        else
            log "no master found yet, retrying in ${backoff}s"
        fi
        sleep "$backoff"
        backoff=$(( backoff < 30 ? backoff * 2 : 30 ))
    done
}

# ---------------------------------------------------------------------------
# distccd (optional)
# ---------------------------------------------------------------------------
start_distccd() {
    ensure_container --distccd "$@"
    command -v distccd >/dev/null 2>&1 ||
        die "distccd not installed. Inside the toolbox run:
  sudo dnf install -y distcc"
    mkdir -p "$TD_STATE"
    if distcc_running; then
        log "distccd already running (pid $(cat "$TD_DISTCC_PIDFILE"))"
        return 0
    fi
    local -a allow=()
    local a
    for a in $TD_ALLOW; do allow+=(--allow "$a"); done
    distccd --daemon --listen 0.0.0.0 --port "$TD_DISTCC_PORT" \
        --jobs "$TD_SLOTS" --nice 10 \
        --log-file "$TD_STATE/distccd.log" --pid-file "$TD_DISTCC_PIDFILE" \
        "${allow[@]}" || die "distccd failed to start (see $TD_STATE/distccd.log)"
    log "distccd listening on 0.0.0.0:$TD_DISTCC_PORT with $TD_SLOTS jobs"
}

show_status() {
    ensure_container --status "$@"
    if [ -f "$TD_PIDFILE" ] && kill -0 "$(cat "$TD_PIDFILE")" 2>/dev/null; then
        log "worker running (pid $(cat "$TD_PIDFILE"))"
    else
        log "worker not running"
    fi
    if distcc_running; then
        log "distccd running (pid $(cat "$TD_DISTCC_PIDFILE"), port $TD_DISTCC_PORT)"
    else
        log "distccd not running"
    fi
    [ -s "$TD_STATE/master" ] && log "last master: $(<"$TD_STATE/master")"
    log "host=$(td_hostname) slots=$TD_SLOTS cpu=${TD_CPU}% container=$TD_CONTAINER"
}

stop_worker() {
    ensure_container --stop "$@"
    if [ -f "$TD_PIDFILE" ]; then
        kill "$(cat "$TD_PIDFILE")" 2>/dev/null
        rm -f "$TD_PIDFILE"
    fi
    if [ -f "$TD_DISTCC_PIDFILE" ]; then
        kill "$(cat "$TD_DISTCC_PIDFILE")" 2>/dev/null
        rm -f "$TD_DISTCC_PIDFILE"
    fi
    log "stopped"
}

# ---------------------------------------------------------------------------
# optional CPU cap:  ./slave.sh 70   or   ./slave.sh --cpu 70
CPU_FROM_CLI=0
case ${1:-} in
    --cpu) TD_CPU=${2:-100}; CPU_FROM_CLI=1; shift; shift || true ;;
    [0-9]*) TD_CPU=$1; CPU_FROM_CLI=1; shift ;;
esac
if [ "$CPU_FROM_CLI" = 1 ]; then
    case $TD_CPU in
        ''|*[!0-9]*) die "CPU percent must be a number between 1 and 100" ;;
    esac
    [ "$TD_CPU" -ge 1 ] && [ "$TD_CPU" -le 100 ] ||
        die "CPU percent must be between 1 and 100 (got $TD_CPU)"
    [ "${TD_SLOTS_DERIVED:-0}" = 1 ] && TD_SLOTS=$(( $(nproc 2>/dev/null || echo 1) * TD_CPU / 100 ))
    [ "$TD_SLOTS" -lt 1 ] && TD_SLOTS=1
fi

case ${1:-} in
    --distccd) shift; start_distccd "$@"; serve "$@" ;;
    --master)  shift; TD_MASTER=${1:-}; [ -n "$TD_MASTER" ] || die "--master needs an address"; shift || true; serve "$@" ;;
    --status)  shift; show_status "$@" ;;
    --stop)    shift; stop_worker "$@" ;;
    -h|--help) usage ;;
    "")        serve ;;
    *)         die "unknown option: $1 (try --help)" ;;
esac
