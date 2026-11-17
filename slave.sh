#!/usr/bin/env bash
# podman-distcc - slave.sh
#
# Worker node. It LISTENS on the LAN and waits for the master to connect.
#
# Why this direction: the master runs inside a NAT'd VM (GNOME Boxes), so it
# can reach out to the LAN but the LAN cannot reach into it. The slave is the
# side that accepts.
#
#   ./slave.sh            listen, 100% of this machine
#   ./slave.sh 70         listen, never exceed 70% of this machine
#   ./slave.sh --status   show the container
#   ./slave.sh --stop     stop the container
#
# Everything runs in a rootless podman container. The container sees no host
# filesystem: only the named volume podman-distcc-slave-workspace. Internet is
# blocked with nftables; only RFC1918 addresses are reachable.
set -u

SELF=$(readlink -f -- "${BASH_SOURCE[0]}")
SELF_DIR=$(dirname -- "$SELF")
VERSION=2.0.0

TD_IMAGE=${TD_IMAGE:-localhost/podman-distcc:alpine}
TD_VOLUME=${TD_VOLUME:-podman-distcc-slave-workspace}
TD_WORKDIR=${TD_WORKDIR:-/workspace}
TD_CONFIG_DIR=${TD_CONFIG_DIR:-$TD_WORKDIR/.config}
TD_CONFIG_FILE=${TD_CONFIG_FILE:-$TD_CONFIG_DIR/config.env}
TD_SECRET_FILE=${TD_SECRET_FILE:-$TD_CONFIG_DIR/secret}
TD_PORT=${TD_PORT:-47824}
TD_CPU=${TD_CPU:-100}
TD_CPU_LIMIT=${TD_CPU_LIMIT:-1}
TD_NICE=${TD_NICE:-10}
TD_LAN_ONLY=${TD_LAN_ONLY:-1}
TD_ENROLL=${TD_ENROLL:-1}
TD_TIMEOUT=${TD_TIMEOUT:-900}
TD_KEEP=${TD_KEEP:-0}
TD_SOCAT=${TD_SOCAT:-socat}
TD_DISTCCD=${TD_DISTCCD:-0}
TD_DISTCC_PORT=${TD_DISTCC_PORT:-3632}
TD_IN_CONTAINER=${TD_IN_CONTAINER:-0}
TD_NO_CONTAINER=${TD_NO_CONTAINER:-0}
TD_QUIET=${TD_QUIET:-0}
TD_CONTAINER_NAME=${TD_CONTAINER_NAME:-podman-distcc-slave}
TD_USER=${TD_USER:-$(id -un 2>/dev/null || echo unknown)}

log() { [ "${TD_QUIET:-0}" = 1 ] || printf '[slave] %s\n' "$*" >&2; }
die() { printf '[slave] error: %s\n' "$*" >&2; exit 2; }

in_container() {
    [ "${TD_IN_CONTAINER:-0}" = 1 ] && return 0
    [ -f /.dockerenv ] && return 0
    [ -f /run/.containerenv ] && return 0
    grep -qa 'container=' /proc/1/environ 2>/dev/null && return 0
    return 1
}

load_config() {
    [ -r "$TD_CONFIG_FILE" ] && . "$TD_CONFIG_FILE"
    return 0
}

hmac() { printf '%s' "$2" | openssl dgst -sha256 -hmac "$1" 2>/dev/null | awk '{print $NF}'; }
sha256_of() { sha256sum "$1" 2>/dev/null | awk '{print $1}'; }
nproc_eff() { local n; n=$(nproc 2>/dev/null || echo 1); [ "$n" -ge 1 ] 2>/dev/null || n=1; printf '%s' "$n"; }
slots_for() {
    local n s
    n=$(nproc_eff)
    s=$(( n * TD_CPU / 100 ))
    [ "$s" -lt 1 ] && s=1
    printf '%s' "$s"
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

# ---------------------------------------------------------------------------
# LAN-only firewall: default drop, allow loopback, established, and RFC1918.
apply_firewall() {
    [ "${TD_LAN_ONLY:-1}" = 1 ] || return 0
    in_container || return 0
    command -v nft >/dev/null 2>&1 || { log "error: nft not found, cannot enforce LAN-only"; return 1; }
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
        log "hint: the container needs --cap-add=NET_ADMIN (the script passes it); if your podman forbids it, use TD_LAN_ONLY=0"
        return 1
    }
    log "LAN-only egress enforced: no internet from this container"
}

# ---------------------------------------------------------------------------
# container backend
ensure_image() {
    podman image exists "$TD_IMAGE" 2>/dev/null && return 0
    local cf=$SELF_DIR/Containerfile
    [ -r "$cf" ] || die "image '$TD_IMAGE' not found and there is no Containerfile in $SELF_DIR"
    log "image '$TD_IMAGE' not found: building it now (only step that needs internet)"
    podman build -t "$TD_IMAGE" -f "$cf" "$SELF_DIR" ||
        die "build failed. Without internet, build elsewhere and load it with podman save/load"
    log "image ready"
}

ensure_container() {
    [ "${TD_NO_CONTAINER:-0}" = 1 ] && return 0
    in_container && return 0
    command -v podman >/dev/null 2>&1 || die "podman not found"
    ensure_image
    podman volume exists "$TD_VOLUME" 2>/dev/null || podman volume create "$TD_VOLUME" >/dev/null

    local -a cpus=() ports=()
    if [ "${TD_CPU_LIMIT:-1}" = 1 ] && [ "$TD_CPU" -lt 100 ]; then
        local c
        c=$(awk -v n="$(nproc_eff)" -v p="$TD_CPU" 'BEGIN{printf "%.2f", n*p/100}')
        cpus=(--cpus "$c")
    fi
    ports=(-p "$TD_PORT:$TD_PORT")
    [ "${TD_DISTCCD:-0}" = 1 ] && ports+=(-p "$TD_DISTCC_PORT:$TD_DISTCC_PORT")

    local hn
    hn=$(hostname 2>/dev/null || cat /etc/hostname 2>/dev/null || echo localhost)

    log "entering rootless podman container ($TD_IMAGE, volume $TD_VOLUME)"
    exec podman run --rm \
        --name "$TD_CONTAINER_NAME" --replace \
        --network=pasta \
        --hostname "$hn" \
        "${ports[@]}" \
        --userns=keep-id \
        --cap-add=NET_ADMIN \
        --security-opt label=disable \
        --security-opt no-new-privileges \
        --cap-add=NET_ADMIN \
        "${cpus[@]}" \
        -v "$TD_VOLUME:/workspace:Z" \
        -v "$SELF:/opt/podman-distcc/slave.sh:ro,Z" \
        -w /workspace \
        -e HOME=/workspace \
        -e TD_IN_CONTAINER=1 \
        -e TD_NAME="$hn" \
        -e TD_USER="$TD_USER" \
        -e TD_CPU="$TD_CPU" \
        -e TD_PORT="$TD_PORT" \
        -e TD_WORKDIR="$TD_WORKDIR" \
        -e TD_CONFIG_DIR="$TD_CONFIG_DIR" \
        -e TD_CONFIG_FILE="$TD_CONFIG_FILE" \
        -e TD_SECRET_FILE="$TD_SECRET_FILE" \
        -e TD_LAN_ONLY="$TD_LAN_ONLY" \
        -e TD_ENROLL="$TD_ENROLL" \
        -e TD_TIMEOUT="$TD_TIMEOUT" \
        -e TD_KEEP="$TD_KEEP" \
        -e TD_SOCAT="$TD_SOCAT" \
        -e TD_DISTCCD="$TD_DISTCCD" \
        -e TD_DISTCC_PORT="$TD_DISTCC_PORT" \
        -e TD_QUIET="$TD_QUIET" \
        "$TD_IMAGE" bash /opt/podman-distcc/slave.sh "$@"
}

# ---------------------------------------------------------------------------
# worker: listen for the master
serve() {
    ensure_container "$@"
    command -v "$TD_SOCAT" >/dev/null 2>&1 ||
        die "socat not found. Rebuild the image: podman build -t $TD_IMAGE -f Containerfile ."
    apply_firewall || die "refusing to run without the LAN-only firewall (TD_LAN_ONLY=0 to override)"
    mkdir -p "$TD_WORKDIR/jobs" "$TD_CONFIG_DIR" 2>/dev/null

    local ip
    ip=$(lan_ip)
    if [ "${TD_DISTCCD:-0}" = 1 ]; then
        command -v distccd >/dev/null 2>&1 || die "distccd not found in the image"
        distccd --daemon --no-detach --listen 0.0.0.0 --port "$TD_DISTCC_PORT" \
            --allow 10.0.0.0/8 --allow 172.16.0.0/12 --allow 192.168.0.0/16 \
            --jobs "$(slots_for)" --nice "$TD_NICE" &
        log "distccd on 0.0.0.0:$TD_DISTCC_PORT (jobs=$(slots_for))"
    fi

    log "listening on $ip:$TD_PORT  slots=$(slots_for)  cpu=${TD_CPU}%"
    log "the master finds this automatically; to pin it: TD_SLAVES=\"$ip\""
    exec "$TD_SOCAT" "TCP4-LISTEN:$TD_PORT,fork,reuseaddr" \
        "SYSTEM:bash $SELF --handle"
}

# ---------------------------------------------------------------------------
# one connection from the master
handle_job() {
    mkdir -p "$TD_WORKDIR/jobs" "$TD_CONFIG_DIR" 2>/dev/null
    exec 2>>"$TD_WORKDIR/jobs/handler.err"

    local line _a _b nonce ts auth id tmo b64cwd cmdlen syncsize syncname
    IFS= read -r -t 10 line || exit 1
    case $line in
        "TD1 PING "*)
            printf 'TD1 PONG %s %s %s %s %s\n' "$(td_hostname)" "$(slots_for)" "$TD_PORT" "$VERSION" "$(td_user)"
            exit 0
            ;;
        "TD1 JOB "*) ;;
        *) printf 'TD1 ERR bad request\n'; exit 1 ;;
    esac

    read -r _a _b nonce ts auth id tmo b64cwd cmdlen syncsize syncname <<<"$line"
    [ -n "${tmo:-}" ] || tmo=$TD_TIMEOUT
    case $cmdlen in ''|*[!0-9]*) printf 'TD1 ERR bad cmdlen\n'; exit 1 ;; esac
    case $syncsize in ''|*[!0-9]*) printf 'TD1 ERR bad syncsize\n'; exit 1 ;; esac

    # The master sends the payload right after the header, so consume it before
    # anything else (the secret handshake below may need a round trip).
    local cmdfile="$TD_WORKDIR/jobs/.cmd.$$"
    local tarfile="$TD_WORKDIR/jobs/.sync.$$"
    head -c "$cmdlen" >"$cmdfile" 2>/dev/null || { printf 'TD1 ERR short cmd\n'; exit 1; }
    if [ "$syncsize" -gt 0 ]; then
        head -c "$syncsize" >"$tarfile" 2>/dev/null || { printf 'TD1 ERR short sync\n'; exit 1; }
    fi

    # secret: enrolled on first contact (trust-on-first-use), then enforced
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
    data=$(printf 'v1\njob\n%s\n%s\n%s\n%s\n%s\n%s\n%s\n%s' \
        "$nonce" "$ts" "$id" "$tmo" "$b64cwd" "$cmdlen" "$syncsize" "$syncname")
    want=$(hmac "$secret" "$data")
    [ "$auth" = "$want" ] || { printf 'TD1 ERR bad auth\n'; exit 1; }

    # workspace
    local jobdir rundir out rc
    if [ -n "${syncname:-}" ]; then
        jobdir="$TD_WORKDIR/jobs/$syncname"
        mkdir -p "$jobdir"
        if [ "$syncsize" -gt 0 ]; then
            local have
            have=$(sha256_of "$tarfile")
            if [ "$have" != "$(cat "$TD_WORKDIR/jobs/.$syncname.sha" 2>/dev/null)" ]; then
                tar -xf "$tarfile" -C "$jobdir" 2>/dev/null ||
                    { printf 'TD1 ERR bad tar\n'; exit 1; }
                printf '%s\n' "$have" >"$TD_WORKDIR/jobs/.$syncname.sha"
            fi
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
    # The master cannot know this slave's paths, so it leaves {dir} literal and
    # the slave fills it in with the directory the job actually runs in.
    cmd=${cmd//\{dir\}/$rundir}

    out="$jobdir/.out"
    (
        cd "$rundir" 2>/dev/null || cd "$jobdir"
        exec timeout -k 5 "$tmo" bash -lc "$cmd"
    ) >"$out" 2>&1
    rc=$?

    # normalise the trailing newline so the DONE trailer owns its own line
    if [ -s "$out" ] && [ "$(tail -c 1 "$out" | od -An -tx1 | tr -d ' \n')" != "0a" ]; then
        printf '\n' >>"$out"
    fi

    printf 'TD1 OK %s %s %s\n' "$nonce" "$(date +%s)" "$(hmac "$secret" "v1
ok
$nonce
$id")"
    cat "$out" 2>/dev/null
    printf 'TD1 DONE %s %s\n' "$nonce" "$rc"

    rm -f "$cmdfile" "$tarfile" 2>/dev/null
    [ "${TD_KEEP:-0}" = 1 ] || [ -n "${syncname:-}" ] || rm -rf "$jobdir" 2>/dev/null
    exit 0
}

# ---------------------------------------------------------------------------
usage() {
    cat >&2 <<'EOF'
podman-distcc - slave.sh

Worker node. It listens on the LAN and waits for the master to connect.
The master runs inside a NAT'd VM, so it is the master that dials out.

  ./slave.sh            listen, 100% of this machine
  ./slave.sh 70         listen, never exceed 70% of this machine
  ./slave.sh --status   show the container
  ./slave.sh --stop     stop the container

The container has no access to the host filesystem (only its own volume) and
no internet: nftables leaves only the LAN reachable. The first time the
master connects, the slave stores the shared secret (trust-on-first-use).
EOF
}

# ---------------------------------------------------------------------------
# main
case ${1:-} in
    --handle) shift; handle_job ;;
esac

# optional CPU cap: ./slave.sh 70   or   ./slave.sh --cpu 70
CPU_FROM_CLI=0
case ${1:-} in
    --cpu) TD_CPU=${2:-100}; CPU_FROM_CLI=1; shift; shift || true ;;
    [1-9]|[1-9][0-9]|100) TD_CPU=$1; CPU_FROM_CLI=1; shift ;;
esac
[ "$CPU_FROM_CLI" = 1 ] && export TD_CPU
[ "$TD_CPU" -ge 1 ] && [ "$TD_CPU" -le 100 ] 2>/dev/null ||
    die "CPU percent must be 1-100 (got '$TD_CPU')"

case ${1:-} in
    --status)
        printf 'host=%s user=%s slots=%s port=%s cpu=%s%% version=%s\n' \
            "$(td_hostname)" "$(td_user)" "$(slots_for)" "$TD_PORT" "$TD_CPU" "$VERSION"
        podman ps --filter "name=$TD_CONTAINER_NAME" 2>/dev/null || true
        exit 0
        ;;
    --stop)
        podman stop "$TD_CONTAINER_NAME" 2>/dev/null && log "stopped" || log "not running"
        exit 0
        ;;
    --distccd) TD_DISTCCD=1; export TD_DISTCCD; shift; serve "$@" ;;
    -h|--help|help) usage ;;
    '')             serve ;;
    *)              die "unknown option: $1 (try --help)" ;;
esac
