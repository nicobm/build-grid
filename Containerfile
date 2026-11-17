# recomp-farm image (rootless podman, Arch Linux).
#
# Build once on every machine (this is the ONLY step that needs internet):
#
#   podman build -t localhost/recomp-farm:arch -f Containerfile .
#
# After that the whole farm runs offline on the LAN.
#
# Arch is rolling and ships current upstream toolchains (zig 0.17.1 today).
# It is glibc, like the Fedora/Debian hosts, so distcc objects are compatible
# with the host and with every other node running this same image. Alpine was
# dropped: it is musl and its zig was two releases behind.
FROM docker.io/library/archlinux:latest

ENV LANG=C.UTF-8

# Arch images are point-in-time snapshots: sync the databases and upgrade the
# base in the same transaction as the install, so a stale layer never mixes
# old and new packages. --needed skips what the base already has.
#
# --disable-sandbox: pacman 7 downloads as the `alpm` user (DownloadUser in
# pacman.conf).  In a rootless `podman build` that chown fails with
# "failed to chown temporary download directory ... Operation not permitted"
# because the build user namespace cannot switch to alpm.  The sandbox is
# pointless for a throwaway build container, so keep downloads in-process.
RUN pacman -Syu --noconfirm --needed --disable-sandbox \
        bash \
        socat \
        openssl \
        nftables \
        iproute2 \
        inetutils \
        tar \
        gzip \
        coreutils \
        findutils \
        procps-ng \
        util-linux \
        grep \
        sed \
        gawk \
        diffutils \
        ca-certificates \
        base-devel \
        cmake \
        distcc \
        zig \
    && pacman -Scc --noconfirm

# What the farm uses:
#   gcc/g++ - default TD_CC/TD_CXX (local and distcc)
#   distcc  - distributed compilation; workers run distccd
#   zig     - 0.17.1 (rolling: a later rebuild may move it forward)
#   cmake   - projects that do not use make/zig directly
#
# NOTE: glibc, not musl. Binaries link against this image's glibc, so run them
# here (or on a host with a glibc at least as new); use -static when a binary
# has to run on an older host.

# The scripts are mounted read-only at run time, nothing else is baked in.
WORKDIR /workspace
CMD ["/bin/bash"]
