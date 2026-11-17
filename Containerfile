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
#
# Base is `base-devel`, not `latest`: gcc, make, the autotools and perl are
# already inside the pulled base layer, so workers do not install (and then
# have to commit) another ~1 GiB of toolchain on top of a minimal base.
FROM docker.io/library/archlinux:base-devel

ENV LANG=C.UTF-8

# Deliberately NOT `pacman -Syu`: a full system upgrade on top of a minimal
# image creates a ~1.4 GiB layer in a single step, and rootless buildah can
# spend a very long time (or look hung) committing it, especially with
# fuse-overlayfs/vfs.  `-Sy --needed <pkg>` only adds the delta; pacman still
# upgrades any dependency a new package requires.
#
# --disable-sandbox: pacman 7 downloads as the `alpm` user (DownloadUser in
# pacman.conf).  In a rootless `podman build` that chown fails with
# "failed to chown temporary download directory ... Operation not permitted"
# because the build user namespace cannot switch to alpm.  The sandbox is
# pointless for a throwaway build container, so keep downloads in-process.
#
# The cache and sync DBs are deleted in the same layer: they are not part of
# the image and deleting them here keeps the commit small.
RUN pacman -Sy --noconfirm --needed --disable-sandbox \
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
        cmake \
        distcc \
        zig \
    && rm -rf /var/cache/pacman/pkg/* /var/lib/pacman/sync/*

# What the farm uses (on top of base-devel: gcc, g++, make, autotools):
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
