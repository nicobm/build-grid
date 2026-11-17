#!/usr/bin/env bash
# toolbox-distcc - master.sh
#
# The master keeps a hub on the LAN. Every slave.sh that starts connects OUT
# to it (so NAT'd VMs work with no port forwarding), registers itself, and
# waits. `master.sh run` fans a command out to all of them and prints the logs.
#
#   ./master.sh init                 create the shared secret
#   ./master.sh serve                run the hub in the foreground
#   ./master.sh 80                   run the hub, local share capped at 80%
#   ./master.sh status               list connected slaves
#   ./master.sh run -- <command>     run a command on every slave, print logs
#   ./master.sh build -- make -j{slots}
#   ./master.sh 80 run --local -- make -j{slots}
#   ./master.sh distcc-env           print DISTCC_HOSTS for the connected slaves
#   ./master.sh stop                 stop the hub
#
# Placeholders available in <command>:
#   {slots}        cores of that slave
#   {total_slots}  sum of all cores
#   {dir}          working directory on that slave (sync target or --cwd)
#   {host}         slave name
set -uo pipefail

TD_VERSION=1
SELF=$(readlink -f -- "${BASH_SOURCE[0]}")

# ---------------------------------------------------------------------------
# configuration
# ---------------------------------------------------------------------------
TD_CONFIG_DIR=${TD_CONFIG_DIR:-${XDG_CONFIG_HOME:-$HOME/.config}/toolbox-distcc}
TD_CONFIG_FILE=${TD_CONFIG_FILE:-$TD_CONFIG_DIR/config.env}
# shellcheck disable=SC1090
[ -r "$TD_CONFIG_FILE" ] && . "$TD_CONFIG_FILE"

TD_SECRET=${TD_SECRET:-}
TD_PORT=${TD_PORT:-47824}
TD_DISCOVER_PORT=${TD_DISCOVER_PORT:-47823}
TD_CONTAINER=${TD_CONTAINER:-build-env}
TD_BACKEND=${TD_BACKEND:-auto}   # auto | toolbox | podman | host
TD_IMAGE=${TD_IMAGE:-}          # empty = autodetect local image
TD_ENROLL=${TD_ENROLL:-1}       # 1 = a new slave gets the secret on first contact
TD_STATE=${TD_STATE:-$HOME/.cache/toolbox-distcc/state}
TD_HUB_DIR=${TD_HUB_DIR:-$TD_STATE/hub}
TD_HUB_PIDFILE=${TD_HUB_PIDFILE:-$TD_STATE/hub.pid}
# CPU cap for the local share, in percent of the WHOLE machine (100 = no cap).
TD_CPU=${TD_CPU:-100}
if [ -z "${TD_SLOTS:-}" ]; then
    TD_SLOTS=$(( $(nproc 2>/dev/null || echo 1) * TD_CPU / 100 ))
    TD_SLOTS_DERIVED=1
fi
[ "${TD_SLOTS:-0}" -lt 1 ] && TD_SLOTS=1
TD_NICE=${TD_NICE:-0}
TD_SOCAT=${TD_SOCAT:-socat}
TD_DISTCC_PORT=${TD_DISTCC_PORT:-3632}

# ---------------------------------------------------------------------------
# helpers
# ---------------------------------------------------------------------------
log() { printf '[master] %s\n' "$*" >&2; }
die() { log "error: $*"; exit 1; }

usage() { sed -n '2,22p' "$SELF" | sed 's/^# \{0,1\}//'; }

sq() { printf "'%s'" "$(printf '%s' "$1" | sed "s/'/'\\\\''/g")"; }
rand_hex() { openssl rand -hex "${1:-16}"; }
hmac() { printf '%s' "$1" | openssl dgst -sha256 -hmac "$TD_SECRET" -r | awk '{print $1}'; }
human() { awk -v b="$1" 'BEGIN{ if (b>1048576) printf "%.1f MiB", b/1048576; else printf "%.0f KiB", b/1024 }'; }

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
    if [ -z "$TD_SECRET" ]; then
        mkdir -p "$TD_CONFIG_DIR"
        chmod 700 "$TD_CONFIG_DIR" 2>/dev/null
        TD_SECRET=$(rand_hex 32)
        ( umask 077; printf '%s\n' "$TD_SECRET" > "$f" )
        log "generated a new secret in $f"
    fi
    export TD_SECRET
}

# Re-exec inside the isolation backend when we are on the immutable host.
#   TD_BACKEND=auto     toolbox if the container exists, else podman, else host
#   TD_BACKEND=toolbox  force toolbox
#   TD_BACKEND=podman   force rootless podman (never root)
#   TD_BACKEND=host     no isolation, run directly
td_env_pairs() {
    local v
    for v in TD_NO_TOOLBOX TD_SECRET TD_PORT TD_DISCOVER_PORT TD_CONTAINER \
        TD_STATE TD_HUB_DIR TD_HUB_PIDFILE TD_SLOTS TD_NICE TD_SOCAT TD_CPU \
        TD_LIMIT_MODE TD_DISTCC_PORT TD_BACKEND TD_IMAGE TD_ENROLL; do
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

relay_payload() { # $1 = bytes, stdin -> stdout
    local size=$1
    local full=$(( size / 1048576 )) rem=$(( size % 1048576 ))
    local k=$(( rem / 1024 )) b=$(( rem % 1024 ))
    [ "$full" -gt 0 ] && dd bs=1M count="$full" iflag=fullblock 2>/dev/null
    [ "$k" -gt 0 ] && dd bs=1k count="$k" iflag=fullblock 2>/dev/null
    [ "$b" -gt 0 ] && dd bs=1 count="$b" iflag=fullblock 2>/dev/null
    return 0
}

# ---------------------------------------------------------------------------
# hub: discovery responder
# ---------------------------------------------------------------------------
udp_reply() {
    local req
    IFS= read -r -t 3 req || exit 0
    case $req in
        "TD1 PING"*) ;;
        *) exit 0 ;;
    esac
    printf 'TD1 PONG role=master v=%s port=%s\n' "$TD_VERSION" "$TD_PORT"
}

# ---------------------------------------------------------------------------
# hub: one process per connected slave
# ---------------------------------------------------------------------------
handle_conn() {
    local tmp
    tmp=$(mktemp -d "${TMPDIR:-/tmp}/td-conn.XXXXXX") || exit 1
    local id="" dir=$TD_HUB_DIR/conn
    cleanup() {
        [ -n "$id" ] && rm -f "$dir/$id.meta" "$dir/$id.in"
        rm -rf "$tmp"
    }
    trap cleanup EXIT

    local line
    IFS= read -r -t 10 line || exit 1
    case $line in
        "TD1 PING"*) printf 'TD1 PONG role=master\n'; exit 0 ;;
        "TD1 ENROLL "*)
            if [ "${TD_ENROLL:-1}" = 1 ]; then
                printf 'TD1 ENROLLED %s\n' "$TD_SECRET" >&1
                log "enrolled new slave from ${SOCAT_PEERADDR:-unknown}"
                IFS= read -r -t 10 line || exit 1
            else
                printf 'TD1 ERR enrollment disabled\n'
                exit 1
            fi
            ;;
    esac
    case $line in
        "TD1 HELLO "*) ;;
        *) printf 'TD1 ERR expected HELLO\n'; exit 1 ;;
    esac

    local host="" slots="" distcc="" workdir_b64="" ts="" nonce="" auth="" kv
    for kv in $line; do
        case $kv in
            host=*) host=${kv#host=} ;;
            slots=*) slots=${kv#slots=} ;;
            distcc=*) distcc=${kv#distcc=} ;;
            workdir=*) workdir_b64=${kv#workdir=} ;;
            ts=*) ts=${kv#ts=} ;;
            nonce=*) nonce=${kv#nonce=} ;;
            auth=*) auth=${kv#auth=} ;;
        esac
    done
    [ -n "$host" ] && [ -n "$slots" ] && [ -n "$ts" ] && [ -n "$nonce" ] && [ -n "$auth" ] ||
        { printf 'TD1 ERR malformed hello\n'; exit 1; }

    local now expect
    now=$(date +%s)
    if (( now - ts > 300 || ts - now > 300 )); then
        printf 'TD1 ERR clock skew (%ss)\n' "$(( now - ts ))"; exit 1
    fi
    expect=$(hmac "$(printf 'v1\nhello\n%s\n%s\n%s\n%s\n%s\n%s' \
        "$ts" "$nonce" "$host" "$slots" "$distcc" "$workdir_b64")")
    [ "$expect" = "$auth" ] || { printf 'TD1 ERR bad auth\n'; exit 1; }

    mkdir -p "$dir"
    if ! (
        flock 9
        if grep -q "^$nonce " "$TD_HUB_DIR/nonces" 2>/dev/null; then exit 1; fi
        printf '%s %s\n' "$nonce" "$now" >> "$TD_HUB_DIR/nonces"
        awk -v t="$(( now - 600 ))" '$2 >= t' "$TD_HUB_DIR/nonces" > "$TD_HUB_DIR/nonces.tmp" &&
            mv "$TD_HUB_DIR/nonces.tmp" "$TD_HUB_DIR/nonces"
    ) 9>"$TD_HUB_DIR/nonces.lock"; then
        printf 'TD1 ERR replay\n'; exit 1
    fi

    local workdir
    workdir=$(printf '%s' "$workdir_b64" | base64 -d 2>/dev/null)
    id="${host}-${nonce:0:8}"
    local in=$dir/$id.in
    rm -f "$in"
    mkfifo "$in" || { printf 'TD1 ERR cannot create fifo\n'; exit 1; }
    printf '%s %s %s %s %s %s\n' "$id" "$host" "$slots" "$distcc" "$$" "$workdir" > "$dir/$id.meta"
    printf 'TD1 WELCOME %s\n' "$id" >&1
    log "slave connected: $host ($slots slots, distcc=$distcc)"

    exec 4<>"$in" || exit 1
    local hdr rc l jobid jtimeout cwd_len cmd_len size reply
    while :; do
        if ! IFS= read -r -t 30 -N 512 hdr <&4; then
            printf '%-511s\n' 'TD1 PING' >&1
            if ! IFS= read -r -t 10 l; then
                log "slave $host stopped answering"
                break
            fi
            continue
        fi
        local -a f
        read -r -a f <<< "$hdr"
        case ${f[1]:-} in
            JOB)
                jobid=${f[2]} jtimeout=${f[3]} cwd_len=${f[4]} cmd_len=${f[5]}
                size=$(( cwd_len + cmd_len ))
                printf '%s' "$hdr" >&1
                relay_payload "$size" <&4 >&1
                : > "$dir/$id.log.$jobid"
                rc=255
                while IFS= read -r -t "$(( jtimeout + 120 ))" l; do
                    case $l in
                        "TD1 EXIT "*) rc=${l#TD1 EXIT }; rc=${rc%% *}; break ;;
                        "TD1 ERR "*) printf 'td: %s\n' "${l#TD1 ERR }" >> "$dir/$id.log.$jobid"; rc=4; break ;;
                        *) printf '%s\n' "$l" >> "$dir/$id.log.$jobid" ;;
                    esac
                done
                printf '%s\n' "$rc" > "$dir/$id.rc.$jobid"
                ;;
            SYNC)
                jobid=${f[2]} size=${f[3]}
                printf '%s' "$hdr" >&1
                relay_payload "$size" <&4 >&1
                reply="TD1 ERR timeout"
                IFS= read -r -t 300 reply || true
                printf '%s\n' "$reply" > "$dir/$id.sync.$jobid"
                case $reply in
                    "TD1 SYNCED "*) printf '0\n' > "$dir/$id.sync.$jobid.rc" ;;
                    *) printf '5\n' > "$dir/$id.sync.$jobid.rc" ;;
                esac
                ;;
            BYE) break ;;
            *) ;;
        esac
    done
    exit 0
}

# ---------------------------------------------------------------------------
# hub: foreground server
# ---------------------------------------------------------------------------
serve() {
    ensure_container serve "$@"
    need_socat
    load_secret
    mkdir -p "$TD_STATE" "$TD_HUB_DIR/conn"
    printf '%s\n' "$$" > "$TD_HUB_PIDFILE"
    local q
    q=$(sq "$SELF")
    "$TD_SOCAT" -T 5 "UDP4-RECVFROM:$TD_DISCOVER_PORT,broadcast,fork,reuseaddr" \
        "SYSTEM:$q --udp-reply" &
    local p_udp=$!
    "$TD_SOCAT" "TCP4-LISTEN:$TD_PORT,fork,reuseaddr,keepalive" \
        "SYSTEM:$q --conn" &
    local p_tcp=$!
    trap 'kill "$p_udp" "$p_tcp" 2>/dev/null; rm -f "$TD_HUB_PIDFILE"; exit 0' INT TERM
    log "hub up: tcp/$TD_PORT (slaves)  udp/$TD_DISCOVER_PORT (discovery)"
    wait
    log "a listener exited, shutting down"
    kill "$p_udp" "$p_tcp" 2>/dev/null
    rm -f "$TD_HUB_PIDFILE"
    exit 1
}

hub_running() {
    local out
    out=$(timeout 3 bash -c '
        exec 3<>/dev/tcp/127.0.0.1/"$1" || exit 1
        printf "TD1 PING\n" >&3
        IFS= read -r -t 2 l <&3 || exit 1
        printf "%s" "$l"
    ' _ "$TD_PORT" 2>/dev/null)
    case $out in
        *"TD1 PONG"*) return 0 ;;
    esac
    return 1
}

ensure_hub() {
    hub_running && return 0
    log "starting hub on port $TD_PORT"
    mkdir -p "$TD_STATE" "$TD_HUB_DIR/conn"
    nohup setsid "$SELF" serve >>"$TD_STATE/hub.log" 2>&1 </dev/null &
    local i
    for i in $(seq 1 100); do
        hub_running && return 0
        sleep 0.2
    done
    die "hub did not start, see $TD_STATE/hub.log"
}

# ---------------------------------------------------------------------------
# client side
# ---------------------------------------------------------------------------
load_slaves() { # fills the global arrays
    IDS=(); NAMES=(); SLOTS=(); DISTCCS=(); WORKDIRS=()
    local meta id host slots distcc workdir pid
    for meta in "$TD_HUB_DIR"/conn/*.meta; do
        [ -e "$meta" ] || continue
        read -r id host slots distcc pid workdir < "$meta" || continue
        if [ -n "$pid" ] && ! kill -0 "$pid" 2>/dev/null; then
            rm -f "$meta" "${meta%.meta}.in"
            continue
        fi
        if [ -n "${HOSTS_FILTER:-}" ]; then
            case " $HOSTS_FILTER " in
                *" $host "*|*" $id "*) ;;
                *) continue ;;
            esac
        fi
        IDS+=("$id"); NAMES+=("$host"); SLOTS+=("$slots")
        DISTCCS+=("$distcc"); WORKDIRS+=("$workdir")
    done
}

wait_for_slaves() {
    local secs=$1 deadline
    deadline=$(( $(date +%s) + secs ))
    while :; do
        load_slaves
        [ ${#IDS[@]} -gt 0 ] && return 0
        [ "$(date +%s)" -ge "$deadline" ] && return 1
        sleep 0.5
    done
}

dispatch_job() { # id jobid timeout cwd cmd
    local id=$1 jobid=$2 timeout=$3 cwd=$4 cmd=$5
    local dir=$TD_HUB_DIR/conn in=$TD_HUB_DIR/conn/$1.in
    [ -p "$in" ] || { printf '3\n' > "$dir/$id.rc.$jobid"; return; }
    exec 9>"$dir/$id.lock"
    flock 9
    local hdr
    hdr=$(printf 'TD1 JOB %s %s %s %s' "$jobid" "$timeout" "${#cwd}" "${#cmd}")
    if ! timeout 20 bash -c '
            exec 4>"$1" || exit 1
            printf "%-511s\n" "$2" >&4
            printf "%s" "$3" >&4
            printf "%s" "$4" >&4
        ' _ "$in" "$hdr" "$cwd" "$cmd"; then
        printf '3\n' > "$dir/$id.rc.$jobid"
        return
    fi
    local deadline=$(( $(date +%s) + timeout + 120 ))
    while [ ! -f "$dir/$id.rc.$jobid" ]; do
        if [ "$(date +%s)" -ge "$deadline" ]; then
            printf '124\n' > "$dir/$id.rc.$jobid"
            break
        fi
        sleep 0.2
    done
}

dispatch_sync() { # id jobid payload size hash
    local id=$1 jobid=$2 payload=$3 size=$4 hash=$5
    local dir=$TD_HUB_DIR/conn in=$TD_HUB_DIR/conn/$1.in
    [ -p "$in" ] || { printf '3\n' > "$dir/$id.sync.$jobid.rc"; return; }
    exec 9>"$dir/$id.lock"
    flock 9
    local hdr
    hdr=$(printf 'TD1 SYNC %s %s %s' "$jobid" "$size" "$hash")
    if ! timeout 60 bash -c '
            exec 4>"$1" || exit 1
            printf "%-511s\n" "$2" >&4
            cat "$3" >&4
        ' _ "$in" "$hdr" "$payload"; then
        printf '3\n' > "$dir/$id.sync.$jobid.rc"
        return
    fi
    local deadline=$(( $(date +%s) + 600 ))
    while [ ! -f "$dir/$id.sync.$jobid.rc" ]; do
        if [ "$(date +%s)" -ge "$deadline" ]; then
            printf '124\n' > "$dir/$id.sync.$jobid.rc"
            break
        fi
        sleep 0.2
    done
}

expand() { # string slots total dir host
    local s=$1
    s=${s//\{slots\}/$2}
    s=${s//\{total_slots\}/$3}
    s=${s//\{dir\}/$4}
    s=${s//\{host\}/$5}
    printf '%s' "$s"
}

usage_run() {
    cat <<'EOF'
usage: master.sh run [options] -- <command>

  --sync DIR      mirror DIR to every slave first; {dir} points at the copy
  --cwd DIR       working directory on the slave (default: {dir} or $HOME)
  --hosts LIST    only these slaves (names or ids, comma/space separated)
  --local         also run the command on this machine
  --timeout SECS  per-slave timeout (default 900)
  --wait SECS     how long to wait for slaves to show up (default 15)
  --quiet         only print logs of slaves that failed

The command is a shell string, executed with `bash -lc` on each slave.
Placeholders: {slots} {total_slots} {dir} {host}
EOF
}

cmd_run() {
    ensure_container run "$@"
    local sync_dir="" cwd="" hosts_arg="" use_local=0 timeout=900 quiet=0 wait_s=15
    while (($#)); do
        case $1 in
            --sync) sync_dir=$2; shift 2 ;;
            --cwd) cwd=$2; shift 2 ;;
            --hosts) hosts_arg=$2; shift 2 ;;
            --local) use_local=1; shift ;;
            --timeout) timeout=$2; shift 2 ;;
            --wait) wait_s=$2; shift 2 ;;
            --quiet) quiet=1; shift ;;
            --) shift; break ;;
            -h|--help) usage_run; return 0 ;;
            *) die "unknown option: $1 (try --help)" ;;
        esac
    done
    (($#)) || die "missing command, use: master.sh run -- <command>"
    local command="$*"

    load_secret
    ensure_hub

    HOSTS_FILTER=${hosts_arg//,/ }
    if [ -z "$HOSTS_FILTER" ] && [ "$use_local" = 0 ]; then
        wait_for_slaves "$wait_s" ||
            die "no slaves connected after ${wait_s}s (run ./slave.sh on the other machines)"
    fi
    load_slaves
    if [ ${#IDS[@]} -eq 0 ] && [ "$use_local" = 0 ]; then
        die "no slaves matched"
    fi

    local jobid
    jobid=$(date +%Y%m%d-%H%M%S)-$(rand_hex 2)
    TD_TMPDIR=$(mktemp -d "${TMPDIR:-/tmp}/td-run.XXXXXX") || die "mktemp failed"
    local tmp=$TD_TMPDIR
    trap 'rm -rf "$TD_TMPDIR"' EXIT

    local total=0 i
    for i in "${!IDS[@]}"; do total=$(( total + SLOTS[i] )); done
    [ "$use_local" = 1 ] && total=$(( total + TD_SLOTS ))

    log "job $jobid: ${#IDS[@]} slave(s) + $([ "$use_local" = 1 ] && echo local || echo "no local"), $total slots, timeout ${timeout}s"

    # ---- sync phase -------------------------------------------------------
    local -A rdir=()
    if [ -n "$sync_dir" ]; then
        [ -d "$sync_dir" ] || die "sync dir not found: $sync_dir"
        local payload=$tmp/payload.tgz size hash
        tar -czf "$payload" -C "$sync_dir" . || die "tar failed"
        size=$(stat -c %s "$payload")
        hash=$(sha256sum "$payload" | awk '{print $1}')
        log "sync $sync_dir -> ${#IDS[@]} slave(s), $(human "$size")"
        for i in "${!IDS[@]}"; do
            ( dispatch_sync "${IDS[$i]}" "$jobid" "$payload" "$size" "$hash" ) &
        done
        wait
        for i in "${!IDS[@]}"; do
            local rc
            rc=$(cat "$TD_HUB_DIR/conn/${IDS[$i]}.sync.$jobid.rc" 2>/dev/null || echo 1)
            if [ "$rc" = 0 ]; then
                rdir[${IDS[$i]}]=$(sed -n 's/^TD1 SYNCED [0-9]* //p' \
                    "$TD_HUB_DIR/conn/${IDS[$i]}.sync.$jobid" 2>/dev/null)
            else
                log "sync failed on ${NAMES[$i]} (rc=$rc)"
            fi
        done
    fi

    # ---- run phase --------------------------------------------------------
    local -a order=()
    for i in "${!IDS[@]}"; do
        local id=${IDS[$i]} name=${NAMES[$i]} slots=${SLOTS[$i]}
        local rdir_i=${rdir[$id]:-}
        [ -n "$rdir_i" ] || rdir_i=${cwd:-$HOME}
        local ecmd
        ecmd=$(expand "$command" "$slots" "$total" "$rdir_i" "$name")
        ( dispatch_job "$id" "$jobid" "$timeout" "$rdir_i" "$ecmd" ) &
        order+=("$id")
    done

    if [ "$use_local" = 1 ]; then
        local ldir=${sync_dir:-${cwd:-$PWD}}
        local ecmd
        ecmd=$(expand "$command" "$TD_SLOTS" "$total" "$ldir" "localhost")
        (
            cd "$ldir" || exit 1
            td_limit "$TD_CPU" timeout -k 5 "$timeout" bash -lc "$ecmd"
        ) > "$tmp/local.log" 2>&1 &
        order+=("local")
    fi
    wait

    # ---- report -----------------------------------------------------------
    local ok=0 fail=0
    for i in "${!order[@]}"; do
        local id=${order[$i]} name addr logf rc
        if [ "$id" = "local" ]; then
            name="localhost"; addr="local"
            logf=$tmp/local.log
            rc=$(cat "$tmp/local.rc" 2>/dev/null || echo 255)
        else
            name=${NAMES[$i]}; addr=$id
            logf=$TD_HUB_DIR/conn/$id.log.$jobid
            rc=$(cat "$TD_HUB_DIR/conn/$id.rc.$jobid" 2>/dev/null || echo 255)
        fi
        if [ "$rc" = 0 ]; then ok=$(( ok + 1 )); else fail=$(( fail + 1 )); fi
        if [ "$quiet" = 1 ] && [ "$rc" = 0 ]; then continue; fi
        printf '\n===== %s exit=%s =====\n' "$name" "$rc"
        [ -f "$logf" ] && cat "$logf"
    done
    log "summary: $ok ok, $fail failed"
    [ "$fail" = 0 ]
}

cmd_status() {
    ensure_container status "$@"
    load_secret
    if ! hub_running; then
        log "hub not running"
        return 1
    fi
    load_slaves
    if [ ${#IDS[@]} -eq 0 ]; then
        log "hub running, no slaves connected"
        return 0
    fi
    printf '%-24s %-8s %-8s %s\n' HOST SLOTS DISTCC WORKDIR
    local i
    for i in "${!IDS[@]}"; do
        printf '%-24s %-8s %-8s %s\n' "${NAMES[$i]}" "${SLOTS[$i]}" \
            "$([ "${DISTCCS[$i]}" = 1 ] && echo yes || echo no)" "${WORKDIRS[$i]}"
    done
}

cmd_distcc_env() {
    ensure_container distcc-env "$@"
    load_secret
    ensure_hub
    wait_for_slaves 5 || true
    load_slaves
    local hosts="" total=0 i
    for i in "${!IDS[@]}"; do
        [ "${DISTCCS[$i]}" = 1 ] || continue
        hosts+="${NAMES[$i]}/$(( SLOTS[i] * 2 )) "
        total=$(( total + SLOTS[i] * 2 ))
    done
    [ -n "$hosts" ] || die "no slave is running distccd (start them with ./slave.sh --distccd)"
    printf 'export DISTCC_HOSTS="%s"\n' "${hosts% }"
    printf 'export CC="distcc gcc"\nexport CXX="distcc g++"\n'
    printf '# make -j%d\n' "$total"
}

cmd_init() {
    mkdir -p "$TD_CONFIG_DIR"
    chmod 700 "$TD_CONFIG_DIR" 2>/dev/null
    local f=$TD_CONFIG_DIR/secret
    if [ -s "$f" ]; then
        log "secret already exists in $f"
    else
        ( umask 077; rand_hex 32 > "$f" )
        log "created $f"
    fi
    local s
    s=$(<"$f")
    cat <<EOF

Shared secret: $s

You normally do not need this: slaves ask for the secret on their first
contact and save it themselves. Use it only if you set TD_ENROLL=0 on the
master, or to pre-seed a machine:

  TD_SECRET=$s ./slave.sh

EOF
}

cmd_stop() {
    ensure_container stop "$@"
    if [ -f "$TD_HUB_PIDFILE" ]; then
        kill "$(cat "$TD_HUB_PIDFILE")" 2>/dev/null
        rm -f "$TD_HUB_PIDFILE"
    fi
    rm -f "$TD_HUB_DIR"/conn/*.meta "$TD_HUB_DIR"/conn/*.in 2>/dev/null
    log "hub stopped"
}

# ---------------------------------------------------------------------------
# optional CPU cap:  ./master.sh 80   or   ./master.sh --cpu 80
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
    --conn)       handle_conn ;;
    --udp-reply)  udp_reply ;;
    init)         shift; cmd_init "$@" ;;
    serve)        shift; serve "$@" ;;
    run|build)    shift; cmd_run "$@" ;;
    status|discover) shift; cmd_status "$@" ;;
    distcc-env)   shift; cmd_distcc_env "$@" ;;
    stop)         shift; cmd_stop "$@" ;;
    -h|--help|help) usage ;;
    "")           if [ "$CPU_FROM_CLI" = 1 ]; then serve; else usage; fi ;;
    *)            die "unknown command: $1 (try --help)" ;;
esac
