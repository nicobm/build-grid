# podman-distcc image (rootless podman, Alpine latest).
#
# Build once on every machine (this is the ONLY step that needs internet):
#
#   podman build -t localhost/podman-distcc:alpine -f Containerfile .
#
# After that the whole farm runs offline on the LAN.
FROM docker.io/library/alpine:latest

# bash is required (the scripts use arrays, read -N, mapfile).
# socat + openssl are the transport, nftables enforces LAN-only egress,
# the rest is what the scripts call.
RUN apk add --no-cache \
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
RUN apk add --no-cache build-base make cmake distcc

# The scripts are mounted read-only at run time, nothing else is baked in.
WORKDIR /workspace
CMD ["/bin/bash"]
