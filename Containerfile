# podman-distcc image (rootless podman, Alpine latest).
#
# Build once on every machine (this is the ONLY step that needs internet):
#
#   podman build -t localhost/podman-distcc:alpine -f Containerfile .
#
# After that the whole farm runs offline on the LAN.
FROM docker.io/library/alpine:latest

# --no-chown: in a rootless build on some filesystems (VMs, virtiofs,
# fuse-overlayfs) apk cannot chown the setuid binaries from util-linux/linux-pam
# and aborts with "failed to preserve owner". Inside the image everything is
# already root, so skipping the chown is harmless. The second command is the
# fallback for apk versions that do not know the flag.
RUN apk add --no-cache --no-chown \
        bash \
        socat \
        openssl \
        nftables \
        iproute2 \
        tar \
        gzip \
        coreutils \
        findutils \
        procps \
        util-linux \
        grep \
        sed \
        gawk \
        diffutils \
        ca-certificates \
    || apk add --no-cache \
        bash \
        socat \
        openssl \
        nftables \
        iproute2 \
        tar \
        gzip \
        coreutils \
        findutils \
        procps \
        util-linux \
        grep \
        sed \
        gawk \
        diffutils \
        ca-certificates

# Build toolchain. Remove this block if the workers only run tests.
# NOTE: Alpine is musl, Fedora is glibc. Binaries built here will not run on
# a glibc host unless they are static (-static).
RUN apk add --no-cache --no-chown build-base make cmake distcc \
    || apk add --no-cache build-base make cmake distcc

# The scripts are mounted read-only at run time, nothing else is baked in.
WORKDIR /workspace
CMD ["/bin/bash"]
