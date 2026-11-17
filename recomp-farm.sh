#!/usr/bin/env bash
# recomp-farm.sh - one script, one background container per machine.
#
# Every machine runs the same script.  The role is detected from the network:
#
#   master  the NAT'd VM (10.0.2.0/24 with gateway 10.0.2.2).  It DIALS the
#           workers, scans the LAN, keeps the registry and runs the build.
#   worker  every other machine.  It LISTENS on tcp/47824 and runs distccd.
#
# The container is persistent and managed manually:
#
#   ./recomp-farm.sh up          # start the daemon in the background
#   ./recomp-farm.sh status      # what workers are alive
#   ./recomp-farm.sh build -- make -j{total_slots}
#   ./recomp-farm.sh run -- 'uname -a'
#   ./recomp-farm.sh down        # stop it
#   podman ps -a                 # it is called recomp-farm
#
# The host script is a thin client: every command runs inside the container
# with `podman exec`, so the toolchain and the volume are always the same.
set -u

SELF=$(readlink -f -- "${BASH_SOURCE[0]}")
SELF_DIR=$(dirname -- "$SELF")
VERSION=3.0.0

# ---------------------------------------------------------------------------
# configuration (all overridable by environment or --flags)
TD_IMAGE=${TD_IMAGE:-localhost/recomp-farm:arch}
TD_VOLUME=${TD_VOLUME:-recomp-farm-workspace}
TD_WORKDIR=${TD_WORKDIR:-/workspace}
TD_HOST_IP=${TD_HOST_IP:-}
TD_CONFIG_DIR=${TD_CONFIG_DIR:-$TD_WORKDIR/.config}
TD_CONFIG_FILE=${TD_CONFIG_FILE:-$TD_CONFIG_DIR/config.env}
TD_SECRET_FILE=${TD_SECRET_FILE:-$TD_CONFIG_DIR/secret}
TD_SLAVES_FILE=${TD_SLAVES_FILE:-$TD_CONFIG_DIR/slaves}
TD_SLAVES_CACHE=${TD_SLAVES_CACHE:-$TD_CONFIG_DIR/slaves.cache}
TD_PORT=${TD_PORT:-47824}
TD_DISTCC_PORT=${TD_DISTCC_PORT:-3632}
TD_CPU=${TD_CPU:-100}
TD_SLOTS=${TD_SLOTS:-}
TD_NICE=${TD_NICE:-10}
TD_RANDOM_NAMES=${TD_RANDOM_NAMES:-1}
TD_LAN_ONLY=${TD_LAN_ONLY:-1}
TD_ENROLL=${TD_ENROLL:-1}
TD_TIMEOUT=${TD_TIMEOUT:-900}
TD_SYNC_WARN_MB=${TD_SYNC_WARN_MB:-64}
TD_KEEP=${TD_KEEP:-0}
TD_SCAN=${TD_SCAN:-}
TD_SCAN_TIMEOUT=${TD_SCAN_TIMEOUT:-2}
TD_SCAN_WORKERS=${TD_SCAN_WORKERS:-128}
TD_SCAN_INTERVAL=${TD_SCAN_INTERVAL:-60}
TD_EXCLUDE=${TD_EXCLUDE:-}
TD_ROLE=${TD_ROLE:-auto}
TD_NAME=${TD_NAME:-}
TD_USER=${TD_USER:-}
TD_CONTAINER_NAME=${TD_CONTAINER_NAME:-recomp-farm}
TD_IN_CONTAINER=${TD_IN_CONTAINER:-0}
TD_QUIET=${TD_QUIET:-0}
TD_CC=${TD_CC:-distcc gcc}
TD_CXX=${TD_CXX:-distcc g++}
TD_SLAVES=${TD_SLAVES:-}

log() { [ "${TD_QUIET:-0}" = 1 ] || printf '[farm] %s\n' "$*" >&2; }
die() { printf '[farm] error: %s\n' "$*" >&2; exit 2; }

in_container() {
    [ "${TD_IN_CONTAINER:-0}" = 1 ] && return 0
    [ -f /run/.containerenv ] && return 0
    [ -f /.dockerenv ] && return 0
    return 1
}

load_config() {
    [ -r "$TD_CONFIG_FILE" ] && . "$TD_CONFIG_FILE"
    return 0
}

# ---------------------------------------------------------------------------
# small helpers
hmac() { printf '%s' "$2" | openssl dgst -sha256 -hmac "$1" 2>/dev/null | awk '{print $NF}'; }
sha256_of() { sha256sum "$1" 2>/dev/null | awk '{print $1}'; }
nproc_eff() { local n; n=$(nproc 2>/dev/null || echo 1); [ "$n" -ge 1 ] 2>/dev/null || n=1; printf '%s' "$n"; }
slots_for() {
    # Inside the container the cgroup already applies TD_CPU, so nproc there
    # may be rounded down.  cmd_up computes the real slot count on the host
    # and passes it as TD_SLOTS; fall back to the old formula otherwise.
    local n s=${TD_SLOTS:-}
    if [ -z "$s" ]; then
        n=$(nproc_eff)
        s=$n
        if [ "${TD_IN_CONTAINER:-0}" != 1 ] && [ "${TD_CPU:-100}" -lt 100 ]; then
            s=$(( n * TD_CPU / 100 ))
        fi
    fi
    [ "$s" -lt 1 ] 2>/dev/null && s=1
    [ -z "$s" ] && s=1
    printf '%s' "$s"
}
random_node_name() {
    # e240 / b650 / f220 style: one letter + three hex digits.
    local l
    l=$(printf '%x' $((RANDOM % 6 + 10)))
    printf '%s%03x' "$l" $((RANDOM % 4096))
}
warn_sync_size() { # $1=bytes $2=name
    local mb=$(( ${1:-0} / 1024 / 1024 ))
    if [ "${TD_SYNC_WARN_MB:-0}" -gt 0 ] && [ "$mb" -ge "$TD_SYNC_WARN_MB" ]; then
        log "warning: sync '$2' is ${mb} MiB; use a smaller kit or --no-sync if it is not needed"
    fi
}
tar_kit() { # $1=dir $2=outfile ; deterministic gzip tar for stable kit hashes
    if ! ( cd "$1" && tar --sort=name --owner=0 --group=0 --numeric-owner \
            -cf - . 2>/dev/null | gzip -n >"$2" ) 2>/dev/null; then
        ( cd "$1" && tar -cf - . | gzip -n >"$2" )
    fi
}
td_hostname() { printf '%s' "${TD_NAME:-${HOSTNAME:-$(cat /etc/hostname 2>/dev/null || echo localhost)}}"; }
td_user() { printf '%s' "${TD_USER:-unknown}"; }

lan_ip() {
    local ip
    ip=$(ip -4 -o addr show scope global 2>/dev/null |
        awk '{print $4}' | cut -d/ -f1 | grep -v '^127\.' | head -n1)
    [ -n "$ip" ] || ip=$(hostname -I 2>/dev/null | awk '{print $1}')
    printf '%s' "${ip:-0.0.0.0}"
}

lan_ips() {
    ip -4 -o addr show scope global 2>/dev/null |
        awk '{print $4}' | cut -d/ -f1 | grep -v '^127\.' | tr '\n' ' '
}

detect_role() {
    local ip gw
    ip=$(lan_ip)
    gw=$(ip route 2>/dev/null | awk '/^default /{print $3; exit}')
    case $ip in
        10.0.2.*) [ "$gw" = "10.0.2.2" ] && { printf 'master'; return 0; } ;;
    esac
    printf 'worker'
}

load_secret() {
    mkdir -p "$TD_CONFIG_DIR" 2>/dev/null
    if [ -s "$TD_SECRET_FILE" ]; then SECRET=$(<"$TD_SECRET_FILE"); return 0; fi
    if [ "${TD_ROLE:-auto}" = master ]; then
        SECRET=$(openssl rand -hex 32) || die "openssl rand failed"
        ( umask 077; printf '%s\n' "$SECRET" >"$TD_SECRET_FILE" ) ||
            die "cannot write $TD_SECRET_FILE"
        log "created the shared secret in $TD_SECRET_FILE"
    else
        SECRET=''
    fi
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

# ---------------------------------------------------------------------------
# LAN-only firewall (worker only; the master uses host networking)
apply_firewall() {
    [ "${TD_LAN_ONLY:-1}" = 1 ] || return 0
    in_container || return 0
    command -v nft >/dev/null 2>&1 || { log "error: nft not found"; return 1; }
    local err
    err=$(nft -f - 2>&1 <<EOF
table inet tdfw {
  chain input {
    type filter hook input priority 0; policy drop;
    ct state established,related accept
    iif lo accept
    tcp dport $TD_PORT accept
    tcp dport $TD_DISTCC_PORT accept
  }
  chain output {
    type filter hook output priority 0; policy drop;
    ct state established,related accept
    oif lo accept
    ip daddr { 10.0.0.0/8, 172.16.0.0/12, 192.168.0.0/16 } accept
    ip6 daddr { fc00::/7, fe80::/10 } accept
  }
}
EOF
) || {
        log "error: cannot apply the LAN-only firewall"
        [ -n "$err" ] && printf '%s\n' "$err" >&2
        log "hint: the container needs --cap-add=NET_ADMIN; or set TD_LAN_ONLY=0"
        return 1
    }
    log "LAN-only egress enforced: no internet from this container"
}

# ---------------------------------------------------------------------------
# discovery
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

expand_spec() { # a.b.c.0/24 | a.b.c.d | a.b.c.d-e
    local spec=$1 prefix start end i
    case $spec in
        */*)
            prefix=${spec%/*}
            if [ "${spec#*/}" != 24 ]; then
                log "warning: only /24 scans are supported, ignoring $spec"
                return 0
            fi
            # a.b.c.0/24 -> a.b.c (NOT a.b.c.0.1)
            case $prefix in
                *.*.*.*) prefix=${prefix%.*} ;;
                *.*.*) ;;
                *)
                    log "warning: invalid /24 '$spec' (use a.b.c.0/24)"
                    return 0
                    ;;
            esac
            for i in $(seq 1 254); do printf '%s.%s\n' "$prefix" "$i"; done
            ;;
        *-*)
            prefix=${spec%-*}
            start=${prefix##*.}
            prefix=${prefix%.*}
            end=${spec##*-}
            case $start$end in
                *[!0-9]*)
                    log "warning: invalid range '$spec' (use a.b.c.first-last)"
                    return 0
                    ;;
            esac
            if [ "$start" -lt 1 ] || [ "$end" -gt 254 ] || [ "$start" -gt "$end" ]; then
                log "warning: invalid range '$spec' (use 1-254, first <= last)"
                return 0
            fi
            for i in $(seq "$start" "$end"); do printf '%s.%s\n' "$prefix" "$i"; done
            ;;
        *)
            printf '%s\n' "$spec"
            ;;
    esac
}

scan_candidates() {
    local spec s ip out any=0
    if [ -n "${TD_SCAN:-}" ]; then
        for spec in $TD_SCAN; do
            out=$(expand_spec "$spec")
            [ -n "$out" ] || continue
            printf '%s\n' "$out"
            any=1
        done
        [ "$any" = 1 ] && return 0
        log "warning: TD_SCAN='$TD_SCAN' produced no candidates; using auto-scan"
    fi
    for s in $(local_subnets); do
        case $s in 10.0.2.*) continue;; esac
        expand_spec "$s"
    done
    for s in 192.168.0.0/24 192.168.1.0/24 192.168.2.0/24; do expand_spec "$s"; done
}

scan_lan() {
    local found
    found=$(scan_candidates | sort -u |
        while IFS= read -r ip; do
            [ -z "$ip" ] && continue
            case " ${TD_EXCLUDE:-} " in *" $ip "*) continue;; esac
            printf '%s\n' "$ip"
        done |
        xargs -r -P "$TD_SCAN_WORKERS" -n 1 timeout "$((TD_SCAN_TIMEOUT + 1))" bash -c '
            h=$3; p=$1; t=$2
            exec 3<>/dev/tcp/$h/$p 2>/dev/null || exit 1
            printf "TD1 PING %s\n" "$$" >&3
            # 1s was too tight when the VM is busy compiling in parallel;
            # use the configured scan timeout for the PONG too.
            IFS= read -r -t "$t" l <&3 || { exec 3<&-; exit 1; }
            exec 3<&- 2>/dev/null
            case $l in "TD1 PONG "*) printf "%s:%s\n" "$h" "$p";; esac
        ' _ "$TD_PORT" "$TD_SCAN_TIMEOUT" 2>/dev/null)
    if [ -z "$found" ] && [ -n "${TD_SCAN:-}" ]; then
        # A wrong-but-valid TD_SCAN must not hide a perfectly good farm.
        log "warning: TD_SCAN='$TD_SCAN' found no workers; trying auto-scan"
        found=$(TD_SCAN= scan_lan)
    fi
    [ -n "$found" ] && printf '%s\n' "$found"
}

ping_remote() { # $1=host $2=port ; prints "host slots port version user role"
    local host=$1 port=$2
    timeout 6 bash -c '
        exec 3<>/dev/tcp/$0/$1 2>/dev/null || exit 1
        printf "TD1 PING %s\n" "$$" >&3
        IFS= read -r -t 4 line <&3 || { exec 3<&-; exit 1; }
        exec 3<&- 2>/dev/null
        case $line in "TD1 PONG "*) printf "%s\n" "${line#TD1 PONG }";; *) exit 1;; esac
    ' "$host" "$port"
}

probe_list() {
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
    log "scanning the LAN for workers on tcp/$TD_PORT (set TD_SCAN to narrow)"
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

enroll_worker() { # $1=host $2=port $3=secret
    local host=$1 port=$2 secret=$3
    timeout 5 bash -c '
        exec 3<>/dev/tcp/$0/$1 2>/dev/null || exit 1
        printf "TD1 ENROLL %s\n" "$2" >&3
        IFS= read -r -t 3 l <&3 || { exec 3<&-; exit 1; }
        exec 3<&- 2>/dev/null
        case $l in "TD1 OK"*) exit 0;; *) exit 1;; esac
    ' "$host" "$port" "$secret"
}

scan_and_cache() {
    local found secret=''
    found=$(scan_lan)
    mkdir -p "$TD_CONFIG_DIR" 2>/dev/null
    if [ -n "$found" ]; then
        printf '%s\n' "$found" >"$TD_SLAVES_CACHE"
    elif [ ! -s "$TD_SLAVES_CACHE" ]; then
        # First scan with no results: create the file so wait_ready() succeeds.
        : >"$TD_SLAVES_CACHE"
    else
        # A transient network blip must not wipe workers that were alive.
        log "scan found no workers; keeping cached list"
    fi
    [ -s "$TD_SECRET_FILE" ] && secret=$(<"$TD_SECRET_FILE")
    if [ "${TD_ROLE:-}" = master ] && [ "${TD_ENROLL:-1}" = 1 ] &&
       [ -n "$secret" ] && [ -n "$found" ]; then
        local h p
        while IFS=: read -r h p; do
            [ -n "$h" ] && enroll_worker "$h" "${p:-$TD_PORT}" "$secret" >/dev/null 2>&1 || true
        done <<<"$found"
    fi
}

# ---------------------------------------------------------------------------
# one connection from the master
handle_worker() {
    mkdir -p "$TD_WORKDIR/jobs" "$TD_CONFIG_DIR" 2>/dev/null
    exec 2>>"$TD_WORKDIR/jobs/handler.err"

    local line _a _b nonce ts auth id tmo b64cwd cmdlen syncsize synchash
    IFS= read -r -t 10 line || exit 1
    case $line in
        "TD1 PING "*)
            local role=worker
            [ "${TD_ROLE:-worker}" = master ] && role=master+worker
            printf 'TD1 PONG %s %s %s %s %s %s\n' \
                "$(td_hostname)" "$(slots_for)" "$TD_PORT" "$VERSION" "$(td_user)" "$role"
            exit 0
            ;;
        "TD1 ENROLL "*)
            local s=${line#TD1 ENROLL }
            if [ -s "$TD_SECRET_FILE" ]; then
                [ "$(<"$TD_SECRET_FILE")" = "$s" ] || { printf 'TD1 ERR bad secret\n'; exit 1; }
            else
                [ "${TD_ENROLL:-1}" = 1 ] || { printf 'TD1 ERR not enrolled\n'; exit 1; }
                ( umask 077; printf '%s\n' "$s" >"$TD_SECRET_FILE" )
                log "enrolled: shared secret stored"
            fi
            printf 'TD1 OK\n'
            exit 0
            ;;
        "TD1 HAVE "*)
            # Content-addressed kit probe: HAVE <sha256> -> HAVE/NEED <sha256>.
            # Unauthenticated on purpose: the hash is opaque and PING is open too.
            local h=${line#TD1 HAVE }
            h=${h%% *}
            case $h in
                ''|*[!0-9a-fA-F]*) printf 'TD1 ERR bad hash\n'; exit 1 ;;
            esac
            [ ${#h} -eq 64 ] || { printf 'TD1 ERR bad hash\n'; exit 1; }
            h=${h,,}
            if [ -d "$TD_WORKDIR/jobs/$h" ] &&
               [ -s "$TD_WORKDIR/jobs/.$h.sha" ]; then
                printf 'TD1 HAVE %s\n' "$h"
            else
                printf 'TD1 NEED %s\n' "$h"
            fi
            exit 0
            ;;
        "TD1 JOB "*) ;;
        *) printf 'TD1 ERR bad request\n'; exit 1 ;;
    esac

    read -r _a _b nonce ts auth id tmo b64cwd cmdlen syncsize synchash <<<"$line"
    case ${tmo:-} in ''|*[!0-9]*) tmo=$TD_TIMEOUT ;; esac
    [ "$tmo" -ge 1 ] 2>/dev/null || tmo=$TD_TIMEOUT
    case $cmdlen in ''|*[!0-9]*) printf 'TD1 ERR bad cmdlen\n'; exit 1 ;; esac
    case $syncsize in ''|*[!0-9]*) printf 'TD1 ERR bad syncsize\n'; exit 1 ;; esac

    local cmdfile="$TD_WORKDIR/jobs/.cmd.$$"
    local tarfile="$TD_WORKDIR/jobs/.sync.$$"
    # A client that stalls after the header must not pin this handler forever.
    timeout 60 head -c "$cmdlen" >"$cmdfile" 2>/dev/null ||
        { printf 'TD1 ERR short cmd\n'; exit 1; }
    if [ "$syncsize" -gt 0 ]; then
        timeout "$((tmo + 60))" head -c "$syncsize" >"$tarfile" 2>/dev/null ||
            { printf 'TD1 ERR short sync\n'; exit 1; }
    fi

    local secret=''
    [ -s "$TD_SECRET_FILE" ] && secret=$(<"$TD_SECRET_FILE")
    if [ -z "$secret" ]; then
        [ "${TD_ENROLL:-1}" = 1 ] || { printf 'TD1 ERR not enrolled\n'; exit 1; }
        printf 'TD1 NEEDSECRET\n'
        IFS= read -r -t 10 line || exit 1
        case $line in
            "TD1 SECRET "*) secret=${line#TD1 SECRET } ;;
            *) printf 'TD1 ERR expected secret\n'; exit 1 ;;
        esac
        [ -n "$secret" ] || { printf 'TD1 ERR empty secret\n'; exit 1; }
        ( umask 077; printf '%s\n' "$secret" >"$TD_SECRET_FILE" )
        log "enrolled: shared secret stored"
    fi

    local data want
    printf -v data 'v1\njob\n%s\n%s\n%s\n%s\n%s\n%s\n%s\n%s' \
        "$nonce" "$ts" "$id" "$tmo" "$b64cwd" "$cmdlen" "$syncsize" "$synchash"
    want=$(hmac "$secret" "$data")
    if [ "$auth" != "$want" ]; then
        printf 'TD1 ERR bad auth\n'
        exit 1
    fi

    local jobdir rundir out rc
    if [ -n "${synchash:-}" ]; then
        jobdir="$TD_WORKDIR/jobs/$synchash"
        if [ "$syncsize" -gt 0 ]; then
            mkdir -p "$jobdir"
            local have
            have=$(sha256_of "$tarfile")
            if [ "$have" != "$synchash" ]; then
                printf 'TD1 ERR bad tar\n'; exit 1
            fi
            if [ "$have" != "$(cat "$TD_WORKDIR/jobs/.$synchash.sha" 2>/dev/null)" ]; then
                tar -xf "$tarfile" -C "$jobdir" 2>/dev/null ||
                    { printf 'TD1 ERR bad tar\n'; exit 1; }
                printf '%s\n' "$have" >"$TD_WORKDIR/jobs/.$synchash.sha"
            fi
        elif [ ! -d "$jobdir" ] || [ ! -s "$TD_WORKDIR/jobs/.$synchash.sha" ]; then
            # Cached-kit job (syncsize=0): never create an empty kit by accident.
            printf 'TD1 ERR missing kit\n'
            exit 1
        fi
        rundir=$jobdir
    else
        jobdir="$TD_WORKDIR/jobs/$id"
        mkdir -p "$jobdir"
        rundir=$(printf '%s' "$b64cwd" | base64 -d 2>/dev/null)
        [ -n "$rundir" ] && [ -d "$rundir" ] || rundir=$jobdir
    fi

    local cmd
    cmd=$(cat "$cmdfile" 2>/dev/null)
    [ -n "$cmd" ] || { printf 'TD1 ERR empty command\n'; exit 1; }
    cmd=${cmd//\{dir\}/$rundir}

    # OK means "accepted", not "finished": clients can print output as it
    # arrives.  Old v3 clients already read OK first and then loop until DONE,
    # so this is backwards compatible.
    printf 'TD1 OK %s %s %s\n' "$nonce" "$(date +%s)" "$(hmac "$secret" "v1
ok
$nonce
$id")"

    out="$jobdir/.out"
    (
        cd "$rundir" 2>/dev/null || cd "$jobdir"
        exec timeout -k 5 "$tmo" bash -lc "$cmd"
    ) 2>&1 | tee "$out"
    rc=${PIPESTATUS[0]}

    if [ -s "$out" ] && [ "$(tail -c 1 "$out" | od -An -tx1 | tr -d ' \n')" != "0a" ]; then
        printf '\n'
        printf '\n' >>"$out"
    fi

    printf 'TD1 DONE %s %s\n' "$nonce" "$rc"

    rm -f "$cmdfile" "$tarfile" 2>/dev/null
    [ "${TD_KEEP:-0}" = 1 ] || [ -n "${synchash:-}" ] || rm -rf "$jobdir" 2>/dev/null
    exit 0
}

# ---------------------------------------------------------------------------
# does the worker already have this kit? (new v3 worker only)
worker_has_kit() { # $1=host $2=port $3=sha256
    timeout 6 bash -c '
        exec 3<>/dev/tcp/$0/$1 2>/dev/null || exit 1
        printf "TD1 HAVE %s\n" "$2" >&3
        IFS= read -r -t 4 line <&3 || { exec 3<&-; exit 1; }
        exec 3<&- 2>/dev/null
        case $line in "TD1 HAVE "*) exit 0 ;; *) exit 1 ;; esac
    ' "$1" "$2" "$3"
}

# one job to a worker (used by the master's run fan-out)
run_remote() { # $1=host $2=port $3=cmd $4=cwd $5=tarfile $6=timeout [$7=kit_hash $8=skip_tar] ; prints stream, returns rc
    local host=$1 port=$2 cmd=$3 cwd=$4 tarfile=$5 tmo=$6 kit_hash=${7:-} skip_tar=${8:-0}
    local nonce ts auth id cmdlen syncsize synchash b64cwd hdr line rc=0 done=0

    timeout 3 bash -c 'exec 3<>/dev/tcp/$0/$1' "$host" "$port" 2>/dev/null || return 1

    nonce=$(openssl rand -hex 16)
    ts=$(date +%s)
    id="$$-$(date +%s%N)-$(openssl rand -hex 4)"
    cmdlen=$(printf '%s' "$cmd" | wc -c | tr -d ' ')
    syncsize=0; synchash=
    if [ -n "$kit_hash" ]; then
        synchash=$kit_hash
        if [ "$skip_tar" != 1 ] && [ -n "$tarfile" ] && [ -s "$tarfile" ]; then
            syncsize=$(stat -c %s "$tarfile" 2>/dev/null || echo 0)
        fi
    elif [ -n "$tarfile" ] && [ -s "$tarfile" ]; then
        syncsize=$(stat -c %s "$tarfile" 2>/dev/null || echo 0)
        synchash=$(sha256_of "$tarfile")
    fi
    b64cwd=$(printf '%s' "$cwd" | base64 | tr -d '\n')
    auth=$(hmac "$SECRET" "v1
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

    exec 3<>"/dev/tcp/$host/$port" || return 1
    printf '%s\n' "$hdr" >&3
    printf '%s' "$cmd" >&3
    [ "$syncsize" -gt 0 ] && cat "$tarfile" >&3

    IFS= read -r -t "$((tmo + 60))" line <&3 || { exec 3<&- 2>/dev/null; return 1; }
    if [ "$line" = "TD1 NEEDSECRET" ]; then
        if [ "${TD_ENROLL:-1}" != 1 ]; then
            printf 'worker %s has no secret and TD_ENROLL=0; refusing to send it\n' "$host" >&2
            exec 3<&- 2>/dev/null
            return 1
        fi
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

run_local() { # $1=cmd $2=cwd $3=timeout
    local cmd=$1 dir=${2:-$TD_WORKDIR} tmo=${3:-$TD_TIMEOUT}
    (
        cd "$dir" 2>/dev/null || cd "$TD_WORKDIR"
        timeout -k 5 "$tmo" nice -n "$TD_NICE" bash -lc "$cmd"
    ) 2>&1
}

# ---------------------------------------------------------------------------
# internal commands (run inside the container via `podman exec`)
internal_status() {
    load_secret
    local list h addr port info hh ss pp vv uu rr lip
    list=$(ensure_slaves)
    lip=${TD_HOST_IP:-$(lan_ip 2>/dev/null)}
    [ -n "$lip" ] || lip=-
    printf '%-20s %-15s %-12s %6s %6s %-8s %s\n' HOST IP USER SLOTS PORT VERSION ROLE
    printf '%-20s %-15s %-12s %6s %6s %-8s %s\n' \
        "$(td_hostname)" "$lip" "$(td_user)" "$(slots_for)" "$TD_PORT" "$VERSION" "${TD_ROLE:-worker}"
    while IFS= read -r h; do
        [ -z "$h" ] && continue
        port=$TD_PORT
        case $h in *:*) port=${h##*:}; h=${h%:*};; esac
        addr=$h
        if ! info=$(ping_remote "$h" "$port" 2>/dev/null); then
            printf '%-20s %-15s %-12s %6s %6s %-8s %s\n' "$h" "$addr" - - "$port" unreachable -
            continue
        fi
        read -r hh ss pp vv uu rr <<<"$info"
        printf '%-20s %-15s %-12s %6s %6s %-8s %s\n' \
            "$hh" "$addr" "${uu:--}" "$ss" "$pp" "$vv" "${rr:--}"
    done <<<"$list"
    return 0
}

internal_scan() {
    load_secret
    discover 1 >/dev/null 2>&1 || true
    internal_status
}

internal_env() {
    load_secret
    local list h port info hh ss pp vv uu rr hosts=()
    list=$(ensure_slaves)
    while IFS= read -r h; do
        [ -z "$h" ] && continue
        port=$TD_PORT
        case $h in *:*) port=${h##*:}; h=${h%:*};; esac
        info=$(ping_remote "$h" "$port" 2>/dev/null) || continue
        read -r hh ss pp vv uu rr <<<"$info"
        hosts+=("$h:$TD_DISTCC_PORT")
    done <<<"$list"
    hosts+=("127.0.0.1:$TD_DISTCC_PORT")
    printf 'DISTCC_HOSTS="%s"\n' "${hosts[*]}"
    printf 'export DISTCC_HOSTS\n'
}

internal_secret() {
    load_secret
    [ -n "$SECRET" ] && printf '%s\n' "$SECRET"
    return 0
}

internal_join() {
    local s
    IFS= read -r s || true
    [ -n "$s" ] || { log "error: empty secret"; return 1; }
    mkdir -p "$TD_CONFIG_DIR"
    ( umask 077; printf '%s\n' "$s" >"$TD_SECRET_FILE" )
    log "secret stored"
}

internal_run() {
    local local_run=0 cwd='' timeout_s=$TD_TIMEOUT hosts_filter='' quiet=0 sync_name='' kit_hash=''
    while [ $# -gt 0 ]; do
        case $1 in
            --local) local_run=1; shift;;
            --cwd) cwd=${2:-}; shift 2;;
            --timeout) timeout_s=${2:-900}; shift 2;;
            --hosts) hosts_filter=${2:-}; shift 2;;
            --quiet) quiet=1; shift;;
            --sync-name) sync_name=${2:-}; shift 2;;
            --kit) kit_hash=${2:-}; shift 2;;
            --) shift; break;;
            *) break;;
        esac
    done
    local cmd="$*"
    [ -n "$cmd" ] || { log "error: no command"; return 2; }
    if [ -n "$sync_name" ] && [ -n "$kit_hash" ]; then
        log "error: use --sync or --kit, not both"
        return 2
    fi
    if [ -n "$kit_hash" ]; then
        case $kit_hash in ''|*[!0-9a-fA-F]*) log "error: --kit expects a sha256"; return 2 ;; esac
        if [ ${#kit_hash} -ne 64 ]; then log "error: --kit expects a sha256"; return 2; fi
        kit_hash=${kit_hash,,}
    fi

    load_secret
    local tarf='' jobdir='' syncsize=0 synchash=''
    if [ -n "$sync_name" ]; then
        tarf=$(mktemp /tmp/td-sync.XXXXXX.tar)
        cat >"$tarf" 2>/dev/null || true
        if [ -s "$tarf" ]; then
            syncsize=$(stat -c %s "$tarf" 2>/dev/null || echo 0)
            synchash=$(sha256_of "$tarf")
            warn_sync_size "$syncsize" "$sync_name"
            jobdir="$TD_WORKDIR/jobs/$synchash"
            mkdir -p "$jobdir"
            local have want
            have=$synchash
            want=$(cat "$TD_WORKDIR/jobs/.$synchash.sha" 2>/dev/null)
            if [ "$have" != "$want" ] || [ ! -d "$jobdir" ]; then
                tar -xf "$tarf" -C "$jobdir" 2>/dev/null || { log "error: bad tar"; rm -f "$tarf"; return 1; }
                printf '%s\n' "$have" >"$TD_WORKDIR/jobs/.$synchash.sha"
            fi
        fi
    fi
    [ -n "$kit_hash" ] || kit_hash=$synchash
    if [ -n "$kit_hash" ] && [ -z "$tarf" ] && [ -d "$TD_WORKDIR/jobs/$kit_hash" ]; then
        [ -n "$cwd" ] || cwd="$TD_WORKDIR/jobs/$kit_hash"
    fi
    [ -n "$cwd" ] || cwd=${jobdir:-$TD_WORKDIR}
    if [ "$local_run" = 1 ] && [ -n "$kit_hash" ] && [ -z "$tarf" ] &&
       [ ! -d "$TD_WORKDIR/jobs/$kit_hash" ]; then
        log "warning: kit $kit_hash is not present on the master; --local runs in $cwd"
    fi

    local list
    list=$(ensure_slaves)
    local -a fhosts=()
    [ -n "$hosts_filter" ] && IFS=',' read -r -a fhosts <<<"$hosts_filter"

    local -a hosts=() ports=() names=() slots=() users=() roles=()
    local h port info hh ss pp vv uu rr total=0
    while IFS= read -r h; do
        [ -z "$h" ] && continue
        port=$TD_PORT
        case $h in *:*) port=${h##*:}; h=${h%:*};; esac
        if [ ${#fhosts[@]} -gt 0 ]; then
            local ok=0 f
            for f in "${fhosts[@]}"; do
                [ "$f" = "$h" ] || [ "$f" = "$h:$port" ] && ok=1
            done
            [ "$ok" = 1 ] || continue
        fi
        info=$(ping_remote "$h" "$port" 2>/dev/null) || { log "worker $h:$port is unreachable"; continue; }
        read -r hh ss pp vv uu rr <<<"$info"
        hosts+=("$h"); ports+=("$port"); names+=("$hh"); slots+=("$ss"); users+=("${uu:-}"); roles+=("${rr:-}")
        total=$((total + ss))
    done <<<"$list"

    if [ "$local_run" = 1 ]; then total=$((total + $(slots_for))); fi
    if [ ${#hosts[@]} -eq 0 ] && [ "$local_run" = 0 ]; then
        log "no workers selected"
        [ -n "$tarf" ] && rm -f "$tarf"
        return 2
    fi
    if [ ${#hosts[@]} -gt 0 ] && [ -z "$SECRET" ]; then
        log "error: not enrolled; start the master first or run 'join <secret>'"
        [ -n "$tarf" ] && rm -f "$tarf"
        return 2
    fi

    local tmp; tmp=$(mktemp -d /tmp/td-run.XXXXXX)
    local i
    for i in "${!hosts[@]}"; do
        local rcmd
        rcmd=$(render "$cmd" "${names[$i]}" "${slots[$i]}" "$total" "" "${users[$i]}")
        (
            local rc=0 out skip=0
            if [ -n "$kit_hash" ]; then
                if worker_has_kit "${hosts[$i]}" "${ports[$i]}" "$kit_hash"; then
                    skip=1
                    [ "$quiet" = 1 ] || log "worker ${hosts[$i]}:${ports[$i]} already has kit $kit_hash"
                elif [ -z "$tarf" ]; then
                    printf 'worker %s:%s does not have kit %s; run sync first\n' \
                        "${hosts[$i]}" "${ports[$i]}" "$kit_hash" >"$tmp/$i"
                    printf '%s\n' 1 >"$tmp/$i.rc"
                    exit 0
                fi
            fi
            out=$(run_remote "${hosts[$i]}" "${ports[$i]}" "$rcmd" "$cwd" "$tarf" \
                "$timeout_s" "$kit_hash" "$skip" 2>&1) || rc=$?
            printf '%s\n' "$out" >"$tmp/$i"
            printf '%s\n' "$rc" >"$tmp/$i.rc"
        ) &
    done
    if [ "$local_run" = 1 ]; then
        local lcmd
        lcmd=$(render "$cmd" "$(td_hostname)" "$(slots_for)" "$total" "$cwd" "$(td_user)")
        (
            local rc=0
            run_local "$lcmd" "$cwd" "$timeout_s" >"$tmp/local" 2>&1 || rc=$?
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
    [ -n "$tarf" ] && rm -f "$tarf"
    return "$worst"
}

internal_sync() {
    local timeout_s=$TD_TIMEOUT hosts_filter='' quiet=0 sync_name=''
    while [ $# -gt 0 ]; do
        case $1 in
            --timeout) timeout_s=${2:-900}; shift 2;;
            --hosts) hosts_filter=${2:-}; shift 2;;
            --quiet) quiet=1; shift;;
            --sync-name) sync_name=${2:-}; shift 2;;
            --) shift; break;;
            *) break;;
        esac
    done
    [ -n "$sync_name" ] || { log "error: sync needs a name"; return 2; }

    load_secret
    local tarf
    tarf=$(mktemp /tmp/td-sync.XXXXXX.tar)
    cat >"$tarf" 2>/dev/null || true
    if [ ! -s "$tarf" ]; then
        log "error: empty sync"
        rm -f "$tarf"
        return 1
    fi
    local syncsize synchash
    syncsize=$(stat -c %s "$tarf" 2>/dev/null || echo 0)
    synchash=$(sha256_of "$tarf")
    warn_sync_size "$syncsize" "$sync_name"

    # Local copy keyed by hash, so `run --kit <sha> --local` works too.
    local jobdir="$TD_WORKDIR/jobs/$synchash"
    mkdir -p "$jobdir"
    local want
    want=$(cat "$TD_WORKDIR/jobs/.$synchash.sha" 2>/dev/null)
    if [ "$synchash" != "$want" ] || [ ! -d "$jobdir" ]; then
        tar -xf "$tarf" -C "$jobdir" 2>/dev/null || {
            log "error: bad tar"
            rm -f "$tarf"
            return 1
        }
        printf '%s\n' "$synchash" >"$TD_WORKDIR/jobs/.$synchash.sha"
    fi

    local list
    list=$(ensure_slaves)
    local -a fhosts=()
    [ -n "$hosts_filter" ] && IFS=',' read -r -a fhosts <<<"$hosts_filter"

    local -a hosts=() ports=() names=()
    local h port info hh ss pp vv uu rr
    while IFS= read -r h; do
        [ -z "$h" ] && continue
        port=$TD_PORT
        case $h in *:*) port=${h##*:}; h=${h%:*};; esac
        if [ ${#fhosts[@]} -gt 0 ]; then
            local ok=0 f
            for f in "${fhosts[@]}"; do
                [ "$f" = "$h" ] || [ "$f" = "$h:$port" ] && ok=1
            done
            [ "$ok" = 1 ] || continue
        fi
        info=$(ping_remote "$h" "$port" 2>/dev/null) || { log "worker $h:$port is unreachable"; continue; }
        read -r hh ss pp vv uu rr <<<"$info"
        hosts+=("$h"); ports+=("$port"); names+=("$hh")
    done <<<"$list"

    if [ ${#hosts[@]} -eq 0 ]; then
        log "no workers selected"
        rm -f "$tarf"
        printf '%s\n' "$synchash"
        return 2
    fi
    if [ -z "$SECRET" ]; then
        log "error: not enrolled; start the master first or run 'join <secret>'"
        rm -f "$tarf"
        return 2
    fi

    local tmp; tmp=$(mktemp -d /tmp/td-syncrun.XXXXXX)
    local i
    for i in "${!hosts[@]}"; do
        (
            local rc=0 out
            out=$(run_remote "${hosts[$i]}" "${ports[$i]}" ":" "$jobdir" "$tarf" \
                "$timeout_s" "$synchash" 0 2>&1) || rc=$?
            printf '%s\n' "$out" >"$tmp/$i"
            printf '%s\n' "$rc" >"$tmp/$i.rc"
        ) &
    done
    wait

    local worst=0 rc
    for i in "${!hosts[@]}"; do
        rc=$(cat "$tmp/$i.rc" 2>/dev/null || echo 1)
        if [ "$quiet" = 1 ] && [ "$rc" -eq 0 ]; then continue; fi
        if [ "$rc" -ne 0 ]; then
            printf '===== %s exit=%s =====\n' "${names[$i]}" "$rc" >&2
            cat "$tmp/$i" >&2
            printf '\n' >&2
            worst=1
        fi
    done
    rm -rf "$tmp"
    rm -f "$tarf"
    printf '%s\n' "$synchash"
    return "$worst"
}

internal_build() {
    local cwd='' timeout_s=$TD_TIMEOUT hosts_filter='' quiet=0 sync_name=''
    while [ $# -gt 0 ]; do
        case $1 in
            --cwd) cwd=${2:-}; shift 2;;
            --timeout) timeout_s=${2:-900}; shift 2;;
            --hosts) hosts_filter=${2:-}; shift 2;;
            --quiet) quiet=1; shift;;
            --sync-name) sync_name=${2:-}; shift 2;;
            --) shift; break;;
            *) break;;
        esac
    done
    local cmd="$*"
    [ -n "$cmd" ] || { log "error: no command"; return 2; }

    local tarf='' jobdir=''
    if [ -n "$sync_name" ]; then
        tarf=$(mktemp /tmp/td-sync.XXXXXX.tar)
        cat >"$tarf" 2>/dev/null || true
        if [ -s "$tarf" ]; then
            local have want
            have=$(sha256_of "$tarf")
            jobdir="$TD_WORKDIR/jobs/$have"
            mkdir -p "$jobdir"
            warn_sync_size "$(stat -c %s "$tarf" 2>/dev/null || echo 0)" "$sync_name"
            want=$(cat "$TD_WORKDIR/jobs/.$have.sha" 2>/dev/null)
            if [ "$have" != "$want" ] || [ ! -d "$jobdir" ]; then
                tar -xf "$tarf" -C "$jobdir" 2>/dev/null || { log "error: bad tar"; rm -f "$tarf"; return 1; }
                printf '%s\n' "$have" >"$TD_WORKDIR/jobs/.$have.sha"
            fi
        fi
    fi
    [ -n "$cwd" ] || cwd=${jobdir:-$TD_WORKDIR}

    local list
    list=$(ensure_slaves)
    local -a fhosts=()
    [ -n "$hosts_filter" ] && IFS=',' read -r -a fhosts <<<"$hosts_filter"

    local -a dhosts=()
    local h port info hh ss pp vv uu rr total=0
    while IFS= read -r h; do
        [ -z "$h" ] && continue
        port=$TD_PORT
        case $h in *:*) port=${h##*:}; h=${h%:*};; esac
        if [ ${#fhosts[@]} -gt 0 ]; then
            local ok=0 f
            for f in "${fhosts[@]}"; do
                [ "$f" = "$h" ] || [ "$f" = "$h:$port" ] && ok=1
            done
            [ "$ok" = 1 ] || continue
        fi
        info=$(ping_remote "$h" "$port" 2>/dev/null) || { log "worker $h:$port is unreachable"; continue; }
        read -r hh ss pp vv uu rr <<<"$info"
        dhosts+=("$h:$TD_DISTCC_PORT")
        total=$((total + ss))
    done <<<"$list"
    total=$((total + $(slots_for)))
    dhosts+=("127.0.0.1:$TD_DISTCC_PORT")

    local hosts_str
    hosts_str=$(printf '%s ' "${dhosts[@]}")
    hosts_str=${hosts_str% }
    local rcmd
    rcmd=$(render "$cmd" "$(td_hostname)" "$(slots_for)" "$total" "$cwd" "$(td_user)")
    [ "$quiet" = 1 ] || log "DISTCC_HOSTS=$hosts_str total_slots=$total dir=$cwd"
    (
        cd "$cwd" 2>/dev/null || cd "$TD_WORKDIR"
        DISTCC_HOSTS="$hosts_str" \
        DISTCC_DIR="${DISTCC_DIR:-$TD_WORKDIR/.distcc}" \
        CC="${CC:-$TD_CC}" CXX="${CXX:-$TD_CXX}" \
        timeout -k 5 "$timeout_s" nice -n "$TD_NICE" bash -lc "$rcmd"
    ) 2>&1
    local rc=$?
    [ -n "$tarf" ] && rm -f "$tarf"
    return "$rc"
}

internal_dispatch() {
    load_config
    local sub=${1:-}
    shift || true
    case $sub in
        status) internal_status "$@";;
        scan) internal_scan "$@";;
        env) internal_env "$@";;
        run) internal_run "$@";;
        build) internal_build "$@";;
        sync) internal_sync "$@";;
        secret) internal_secret;;
        join) internal_join;;
        *) die "unknown internal command: $sub";;
    esac
}

# ---------------------------------------------------------------------------
# daemon
start_distccd() { # $1=listen address
    command -v distccd >/dev/null 2>&1 || { log "error: distccd not found in the image"; return 1; }
    mkdir -p "$TD_WORKDIR/jobs" 2>/dev/null
    distccd --daemon --no-detach --listen "$1" --port "$TD_DISTCC_PORT" \
        --allow 127.0.0.1 --allow 10.0.0.0/8 --allow 172.16.0.0/12 --allow 192.168.0.0/16 \
        --jobs "$(slots_for)" --nice "$TD_NICE" \
        >>"$TD_WORKDIR/jobs/distccd.log" 2>&1 &
    log "distccd on $1:$TD_DISTCC_PORT (jobs=$(slots_for))"
}

scanner_loop() {
    while :; do
        scan_and_cache || true
        sleep "$TD_SCAN_INTERVAL"
    done
}

hold() {
    trap 'exit 0' TERM INT
    while :; do
        sleep 3600 &
        wait $!
    done
}

daemon_worker() {
    mkdir -p "$TD_WORKDIR/jobs" "$TD_CONFIG_DIR" 2>/dev/null
    : >"$TD_WORKDIR/jobs/handler.err" 2>/dev/null || true
    apply_firewall || die "refusing to run without the LAN-only firewall (TD_LAN_ONLY=0 to override)"
    start_distccd 0.0.0.0 || true
    # max-children: don't let a stuck or hostile client fork without bound.
    exec socat "TCP4-LISTEN:$TD_PORT,fork,reuseaddr,max-children=32" \
        "SYSTEM:bash $SELF --handle-worker"
}

daemon_master() {
    mkdir -p "$TD_WORKDIR/jobs" "$TD_CONFIG_DIR" 2>/dev/null
    : >"$TD_WORKDIR/jobs/handler.err" 2>/dev/null || true
    : >"$TD_WORKDIR/jobs/master-listener.log" 2>/dev/null || true
    load_secret
    start_distccd 127.0.0.1 || true
    # The master is also a compute node: expose the same TD1 worker
    # listener, so farm.py/sharding clients can send it a slice too.
    if command -v socat >/dev/null 2>&1; then
        socat "TCP4-LISTEN:$TD_PORT,fork,reuseaddr,max-children=32" \
            "SYSTEM:bash $SELF --handle-worker" \
            >>"$TD_WORKDIR/jobs/master-listener.log" 2>&1 &
        log "master accepts TD1 jobs on tcp/$TD_PORT (slots=$(slots_for))"
    else
        log "warning: socat not found; the master will not accept TD1 jobs"
    fi
    scanner_loop &
    hold
}

daemon() {
    load_config
    case ${TD_ROLE:-auto} in
        master) daemon_master;;
        worker) daemon_worker;;
        *) die "TD_ROLE must be master or worker (got '${TD_ROLE:-}')";;
    esac
}

# ---------------------------------------------------------------------------
# host commands
ensure_image() {
    podman image exists "$TD_IMAGE" 2>/dev/null && return 0
    local cf=$SELF_DIR/Containerfile
    [ -r "$cf" ] || die "image '$TD_IMAGE' not found and no Containerfile in $SELF_DIR"
    log "image '$TD_IMAGE' not found: building it now (needs internet)"
    podman build -t "$TD_IMAGE" -f "$cf" "$SELF_DIR" ||
        die "build failed. Build elsewhere and load it with podman save/load"
    log "image ready"
}

require_running() {
    podman container exists "$TD_CONTAINER_NAME" 2>/dev/null ||
        die "container '$TD_CONTAINER_NAME' is not running; run: $0 up"
    podman container inspect -f '{{.State.Running}}' "$TD_CONTAINER_NAME" 2>/dev/null |
        grep -q true ||
        die "container '$TD_CONTAINER_NAME' is not running; run: $0 up"
}

wait_ready() { # $1=role
    local role=$1 i=0
    if [ "$role" = master ]; then
        while [ "$i" -lt 60 ]; do
            podman exec "$TD_CONTAINER_NAME" test -f "$TD_SLAVES_CACHE" 2>/dev/null && return 0
            sleep 1; i=$((i + 1))
        done
        return 1
    fi
    while [ "$i" -lt 30 ]; do
        ping_remote 127.0.0.1 "$TD_PORT" >/dev/null 2>&1 && return 0
        sleep 1; i=$((i + 1))
    done
    return 1
}

cmd_up() {
    local role='' name='' scan='' cpu='' port='' distcc_port='' lan_only=1 quiet=0
    while [ $# -gt 0 ]; do
        case $1 in
            --master) role=master; shift;;
            --worker) role=worker; shift;;
            --cpu) cpu=${2:-100}; shift 2;;
            --name) name=${2:-}; shift 2;;
            --scan) scan=${2:-}; shift 2;;
            --port) port=${2:-47824}; shift 2;;
            --distcc-port) distcc_port=${2:-3632}; shift 2;;
            --no-lan-only) lan_only=0; shift;;
            --quiet) quiet=1; shift;;
            -h|--help) usage; exit 0;;
            *) die "unknown option for up: $1";;
        esac
    done
    [ -n "$role" ] || role=$(detect_role)
    [ -n "$cpu" ] && TD_CPU=$cpu
    [ -n "$name" ] && TD_NAME=$name
    [ -n "$scan" ] && TD_SCAN=$scan
    [ -n "$port" ] && TD_PORT=$port
    [ -n "$distcc_port" ] && TD_DISTCC_PORT=$distcc_port
    [ "$lan_only" = 1 ] || TD_LAN_ONLY=0
    [ "$quiet" = 1 ] && TD_QUIET=1
    [[ $TD_CPU =~ ^[0-9]+$ ]] && [ "$TD_CPU" -ge 1 ] && [ "$TD_CPU" -le 100 ] ||
        die "CPU percent must be 1-100 (got '$TD_CPU')"
    if [ -z "$TD_NAME" ]; then
        if [ "${TD_RANDOM_NAMES:-1}" = 1 ]; then
            TD_NAME=$(random_node_name)
        else
            TD_NAME=$(hostname 2>/dev/null || cat /etc/hostname 2>/dev/null || echo localhost)
        fi
    fi
    if [ -z "$TD_USER" ]; then
        if [ "${TD_RANDOM_NAMES:-1}" = 1 ]; then
            TD_USER=$(random_node_name)
        else
            TD_USER=$(id -un 2>/dev/null || echo unknown)
        fi
    fi
    TD_HOST_IP=${TD_HOST_IP:-$(lan_ip 2>/dev/null)}
    TD_EXCLUDE=${TD_EXCLUDE:-$(lan_ips)}
    log "node identity: host=$TD_NAME user=$TD_USER ip=${TD_HOST_IP:--}"

    command -v podman >/dev/null 2>&1 || die "podman not found"
    ensure_image
    podman volume exists "$TD_VOLUME" 2>/dev/null || podman volume create "$TD_VOLUME" >/dev/null

    local slots=${TD_SLOTS:-}
    if [ -z "$slots" ]; then
        slots=$(awk -v n="$(nproc_eff)" -v p="$TD_CPU" \
            'BEGIN{s=int(n*p/100); if (s<1) s=1; print s}')
    fi
    local -a cpus=()
    if [ "$TD_CPU" -lt 100 ]; then
        local c
        c=$(awk -v n="$(nproc_eff)" -v p="$TD_CPU" 'BEGIN{printf "%.2f", n*p/100}')
        cpus=(--cpus "$c")
    fi

    local -a net=()
    if [ "$role" = worker ]; then
        net=(--network=pasta --cap-add=NET_ADMIN
             -p "$TD_PORT:$TD_PORT" -p "$TD_DISTCC_PORT:$TD_DISTCC_PORT")
    else
        net=(--network=host)
    fi

    log "starting $role container '$TD_CONTAINER_NAME' (image $TD_IMAGE, volume $TD_VOLUME)"
    podman run -d --rm --replace \
        --name "$TD_CONTAINER_NAME" \
        --hostname "$TD_NAME" \
        "${net[@]}" \
        --userns=keep-id \
        --security-opt label=disable \
        --security-opt no-new-privileges \
        "${cpus[@]}" \
        -v "$TD_VOLUME:$TD_WORKDIR:Z" \
        -v "$SELF:/opt/recomp-farm/recomp-farm.sh:ro,Z" \
        -w "$TD_WORKDIR" \
        -e HOME="$TD_WORKDIR" \
        -e TD_IN_CONTAINER=1 \
        -e TD_ROLE="$role" \
        -e TD_NAME="$TD_NAME" \
        -e TD_USER="$TD_USER" \
        -e TD_CPU="$TD_CPU" \
        -e TD_SLOTS="$slots" \
        -e TD_PORT="$TD_PORT" \
        -e TD_DISTCC_PORT="$TD_DISTCC_PORT" \
        -e TD_WORKDIR="$TD_WORKDIR" \
        -e TD_HOST_IP="$TD_HOST_IP" \
        -e TD_CONFIG_DIR="$TD_CONFIG_DIR" \
        -e TD_CONFIG_FILE="$TD_CONFIG_FILE" \
        -e TD_SECRET_FILE="$TD_SECRET_FILE" \
        -e TD_SLAVES_FILE="$TD_SLAVES_FILE" \
        -e TD_SLAVES_CACHE="$TD_SLAVES_CACHE" \
        -e TD_SLAVES="$TD_SLAVES" \
        -e TD_LAN_ONLY="$TD_LAN_ONLY" \
        -e TD_ENROLL="$TD_ENROLL" \
        -e TD_TIMEOUT="$TD_TIMEOUT" \
        -e TD_KEEP="$TD_KEEP" \
        -e TD_SCAN="$TD_SCAN" \
        -e TD_SCAN_TIMEOUT="$TD_SCAN_TIMEOUT" \
        -e TD_SCAN_WORKERS="$TD_SCAN_WORKERS" \
        -e TD_SCAN_INTERVAL="$TD_SCAN_INTERVAL" \
        -e TD_EXCLUDE="$TD_EXCLUDE" \
        -e TD_NICE="$TD_NICE" \
        -e TD_CC="$TD_CC" \
        -e TD_CXX="$TD_CXX" \
        -e TD_QUIET="$TD_QUIET" \
        -e TD_CONTAINER_NAME="$TD_CONTAINER_NAME" \
        -e TD_IMAGE="$TD_IMAGE" \
        -e TD_VOLUME="$TD_VOLUME" \
        -e TD_SELF="$SELF" \
        -e TD_VERSION="$VERSION" \
        "$TD_IMAGE" bash /opt/recomp-farm/recomp-farm.sh --daemon >/dev/null ||
        die "podman run failed"

    log "container started; waiting for readiness"
    if wait_ready "$role"; then
        log "ready ($role)"
    else
        log "warning: not ready yet; check '$0 logs'"
        return 1
    fi
}

cmd_down() {
    if podman container exists "$TD_CONTAINER_NAME" 2>/dev/null; then
        podman stop -t 5 "$TD_CONTAINER_NAME" >/dev/null 2>&1 &&
            log "stopped" || log "could not stop"
    else
        log "not running"
    fi
}

cmd_status() {
    require_running
    podman exec "$TD_CONTAINER_NAME" bash /opt/recomp-farm/recomp-farm.sh --internal status
}

cmd_scan() {
    require_running
    podman exec "$TD_CONTAINER_NAME" bash /opt/recomp-farm/recomp-farm.sh --internal scan
}

cmd_env() {
    require_running
    podman exec "$TD_CONTAINER_NAME" bash /opt/recomp-farm/recomp-farm.sh --internal env
}

cmd_secret() {
    require_running
    podman exec "$TD_CONTAINER_NAME" bash /opt/recomp-farm/recomp-farm.sh --internal secret
}

cmd_join() {
    require_running
    local s=${1:-}
    if [ -z "$s" ]; then IFS= read -r s; fi
    [ -n "$s" ] || die "usage: $0 join <secret>"
    printf '%s\n' "$s" |
        podman exec -i "$TD_CONTAINER_NAME" bash /opt/recomp-farm/recomp-farm.sh --internal join
}

cmd_logs() {
    podman logs --tail "${1:-200}" "$TD_CONTAINER_NAME"
}

cmd_ps() {
    podman ps -a --filter "name=$TD_CONTAINER_NAME"
}

cmd_id() {
    podman container exists "$TD_CONTAINER_NAME" 2>/dev/null ||
        die "container '$TD_CONTAINER_NAME' does not exist; run: $0 up"
    podman inspect -f '{{.Id}}' "$TD_CONTAINER_NAME"
}

cmd_serve() {
    local listen=127.0.0.1:47825 token='' token_file='' max_timeout=7200
    while [ $# -gt 0 ]; do
        case $1 in
            --listen) listen=${2:-}; shift 2;;
            --token) token=${2:-}; shift 2;;
            --token-file) token_file=${2:-}; shift 2;;
            --max-timeout) max_timeout=${2:-7200}; shift 2;;
            -h|--help) usage; exit 0;;
            *) die "unknown option for serve: $1";;
        esac
    done
    command -v python3 >/dev/null 2>&1 || die "serve needs python3 on the host"
    local fd="$SELF_DIR/tools/farmd.py"
    [ -r "$fd" ] || die "serve: missing $fd"
    require_running
    local -a args=(--script "$SELF" --listen "$listen" --max-timeout "$max_timeout")
    [ -n "$token" ] && args+=(--token "$token")
    [ -n "$token_file" ] && args+=(--token-file "$token_file")
    export TD_VOLUME
    log "serving recomp-farm on $listen (Ctrl-C to stop)"
    exec python3 "$fd" "${args[@]}"
}

cmd_sync() {
    local sync_src='' sync_tar='' sync_name='' hosts='' timeout_s=$TD_TIMEOUT quiet=0 tarf='' owned=0
    while [ $# -gt 0 ]; do
        case $1 in
            --hosts) hosts=${2:-}; shift 2;;
            --timeout) timeout_s=${2:-900}; shift 2;;
            --quiet) quiet=1; shift;;
            --sync-tar) sync_tar=${2:-}; shift 2;;
            --sync-name) sync_name=${2:-}; shift 2;;
            --) shift; break;;
            -h|--help) usage; exit 0;;
            *) sync_src=$1; shift;;
        esac
    done
    [ -n "$sync_tar" ] || [ -n "$sync_src" ] ||
        die "usage: $0 sync DIR | --sync-tar FILE [--sync-name NAME] [--hosts LIST] [--timeout SEC] [--quiet]"
    require_running
    if [ -n "$sync_tar" ]; then
        [ -f "$sync_tar" ] || die "sync: no such tar: $sync_tar"
        tarf=$sync_tar
        [ -n "$sync_name" ] || sync_name=kit
    else
        [ -d "$sync_src" ] || die "sync: not a directory: $sync_src"
        [ -n "$sync_name" ] || sync_name=$(basename "$(readlink -f "$sync_src")")
        tarf=$(mktemp /tmp/td-sync.XXXXXX.tar)
        owned=1
        tar_kit "$sync_src" "$tarf" || { rm -f "$tarf"; die "could not tar $sync_src"; }
    fi
    local -a iargs=(--internal sync --sync-name "$sync_name" --timeout "$timeout_s")
    [ -n "$hosts" ] && iargs+=(--hosts "$hosts")
    [ "$quiet" = 1 ] && iargs+=(--quiet)
    podman exec -i "$TD_CONTAINER_NAME" bash /opt/recomp-farm/recomp-farm.sh "${iargs[@]}" -- <"$tarf"
    local rc=$?
    [ "$owned" = 1 ] && rm -f "$tarf"
    return "$rc"
}

_cmd_fanout() { # $1=run|build
    local sub=$1; shift
    require_running
    local sync_src='' sync_tar='' sync_name='' no_sync=0 cwd='' local_run=0 timeout_s=$TD_TIMEOUT hosts='' quiet=0 kit=''
    while [ $# -gt 0 ]; do
        case $1 in
            --sync) sync_src=${2:-}; shift 2;;
            --sync-tar) sync_tar=${2:-}; shift 2;;
            --sync-name) sync_name=${2:-}; shift 2;;
            --no-sync) no_sync=1; shift;;
            --cwd) cwd=${2:-}; shift 2;;
            --local) local_run=1; shift;;
            --timeout) timeout_s=${2:-900}; shift 2;;
            --hosts) hosts=${2:-}; shift 2;;
            --quiet) quiet=1; shift;;
            --kit) kit=${2:-}; shift 2;;
            --) shift; break;;
            *) break;;
        esac
    done
    local cmd="$*"
    [ -n "$cmd" ] || die "no command. Usage: $0 $sub -- <command>"
    [ "$sub" = build ] && [ -n "$kit" ] &&
        die "build does not take --kit (it compiles with distcc); use run --kit"
    [ -n "$sync_src" ] && [ -n "$sync_tar" ] && die "use --sync DIR or --sync-tar FILE, not both"
    [ "$no_sync" = 1 ] && [ -n "$sync_tar" ] && die "--no-sync and --sync-tar are mutually exclusive"
    [ -n "$sync_name" ] && [ -z "$sync_src" ] && [ -z "$sync_tar" ] &&
        die "--sync-name only makes sense with --sync or --sync-tar"
    if [ "$sub" = build ] && [ -z "$sync_src" ] && [ -z "$sync_tar" ] &&
       [ "$no_sync" = 0 ] && [ -z "$kit" ]; then
        sync_src=.
    fi
    local -a iargs=(--internal "$sub")
    [ "$sub" = run ] && [ "$local_run" = 1 ] && iargs+=(--local)
    [ -n "$cwd" ] && iargs+=(--cwd "$cwd")
    [ -n "$hosts" ] && iargs+=(--hosts "$hosts")
    [ "$quiet" = 1 ] && iargs+=(--quiet)
    [ -n "$kit" ] && iargs+=(--kit "$kit")
    iargs+=(--timeout "$timeout_s")

    if [ -n "$sync_tar" ]; then
        [ -f "$sync_tar" ] || die "--sync-tar: no such file: $sync_tar"
        [ -n "$sync_name" ] || sync_name=kit
        iargs+=(--sync-name "$sync_name")
        podman exec -i "$TD_CONTAINER_NAME" bash /opt/recomp-farm/recomp-farm.sh "${iargs[@]}" -- "$cmd" <"$sync_tar"
        return $?
    fi
    if [ -n "$sync_src" ]; then
        [ -d "$sync_src" ] || die "--sync: not a directory: $sync_src"
        local base
        base=$(basename "$(readlink -f "$sync_src")")
        iargs+=(--sync-name "${sync_name:-$base}")
        local tarf
        tarf=$(mktemp /tmp/td-sync.XXXXXX.tar)
        # Deterministic gzip tar: same content/mtimes -> same sha, so the
        # worker HAVE/NEED cache actually hits on the next run.
        tar_kit "$sync_src" "$tarf" || { rm -f "$tarf"; die "could not tar $sync_src"; }
        podman exec -i "$TD_CONTAINER_NAME" bash /opt/recomp-farm/recomp-farm.sh "${iargs[@]}" -- "$cmd" <"$tarf"
        local rc=$?
        rm -f "$tarf"
        return "$rc"
    fi
    podman exec "$TD_CONTAINER_NAME" bash /opt/recomp-farm/recomp-farm.sh "${iargs[@]}" -- "$cmd"
}

cmd_run() { _cmd_fanout run "$@"; }
cmd_build() { _cmd_fanout build "$@"; }

# ---------------------------------------------------------------------------
usage() {
    cat >&2 <<'EOF'
recomp-farm.sh - one script, one background container per machine.

The role is detected from the network (GNOME Boxes NAT = master); override
with --master or --worker.  With no arguments it starts the daemon.

  ./recomp-farm.sh [--cpu N]            # same as: up [--cpu N]
  ./recomp-farm.sh up [--master|--worker] [--cpu N] [--name NAME]
                      [--scan "CIDR ..."] [--port N] [--distcc-port N]
                      [--no-lan-only] [--quiet]
  ./recomp-farm.sh down
  ./recomp-farm.sh status
  ./recomp-farm.sh scan
  ./recomp-farm.sh env
  ./recomp-farm.sh build [--sync DIR|--no-sync] [--cwd DIR] [--hosts LIST]
                         [--timeout SEC] [--quiet] -- <command>
  ./recomp-farm.sh run   [--sync DIR | --kit SHA] [--cwd DIR] [--local]
                         [--hosts LIST] [--timeout SEC] [--quiet] -- <command>
  ./recomp-farm.sh sync DIR [--hosts LIST] [--timeout SEC] [--quiet]
  ./recomp-farm.sh id
  ./recomp-farm.sh logs [LINES]
  ./recomp-farm.sh serve [--listen HOST:PORT] [--token T | --token-file F]
                         [--max-timeout SEC]
  ./recomp-farm.sh secret
  ./recomp-farm.sh join <secret>
  ./recomp-farm.sh ps

The container is named "recomp-farm" and is visible with `podman ps -a`.
`build` syncs the current directory by default; `run` does not.

Placeholders in <command>:
  {slots}        cores of that node (capped by its CPU limit)
  {total_slots}  sum of all cores
  {dir}          working directory on that node
  {host}         node name
  {user}         user running the node

Examples:
  ./recomp-farm.sh up
  ./recomp-farm.sh status
  ./recomp-farm.sh build -- make -j{total_slots}
  ./recomp-farm.sh sync ./kit            # sube el kit, imprime el sha256
  ./recomp-farm.sh run --kit <sha> -- 'sh build.sh'
  ./recomp-farm.sh run -- 'uname -a; nproc'
  ./recomp-farm.sh run --local -- 'uname -a'
EOF
}

# ---------------------------------------------------------------------------
# main
case ${1:-} in
    --daemon) shift; daemon;;
    --handle-worker) shift; handle_worker;;
    --internal) shift; internal_dispatch "$@";;
    -h|--help|help) usage;;
    '') cmd_up;;
    [0-9]*) cmd_up --cpu "$1";;
    up) shift; cmd_up "$@";;
    down) shift; cmd_down "$@";;
    status) shift; cmd_status "$@";;
    scan) shift; cmd_scan "$@";;
    env) shift; cmd_env "$@";;
    run) shift; cmd_run "$@";;
    build) shift; cmd_build "$@";;
    sync) shift; cmd_sync "$@";;
    id) shift; cmd_id "$@";;
    logs) shift; cmd_logs "$@";;
    serve) shift; cmd_serve "$@";;
    secret) shift; cmd_secret "$@";;
    join) shift; cmd_join "$@";;
    ps) shift; cmd_ps "$@";;
    *) die "unknown command '$1' (try --help)";;
esac
