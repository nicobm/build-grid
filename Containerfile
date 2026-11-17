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

# Arch does NOT support partial upgrades: when Openssl goes 3 -> 4 the whole
# reverse dependency chain is rebuilt (curl, pacman, sudo, libarchive...).
# Installing a new package without `-u` fails with
# "installing openssl breaks dependency 'libcrypto.so=3-64'".
#
# `-Syu` is therefore required.  On top of `base-devel` it only rewrites files
# already present; the package cache is deleted in the same layer so the
# downloaded .pkg files are not committed.
#
# --disable-sandbox: pacman 7 downloads as the `alpm` user (DownloadUser in
# pacman.conf).  In a rootless `podman build` that chown fails with
# "failed to chown temporary download directory ... Operation not permitted"
# because the build user namespace cannot switch to alpm.  The sandbox is
# pointless for a throwaway build container, so keep downloads in-process.
RUN pacman -Syu --noconfirm --disable-sandbox \
    && rm -rf /var/cache/pacman/pkg/*

# Farm runtime + the pieces `base-devel` does not carry.  Split from the zig
# install so each layer stays smaller: rootless buildah commits a huge layer
# very slowly (fuse-overlayfs/vfs), which looks like a hang.
RUN pacman -S --noconfirm --needed --disable-sandbox \
        socat \
        openssl \
        nftables \
        iproute2 \
        inetutils \
        procps-ng \
        cmake \
        distcc \
    && rm -rf /var/cache/pacman/pkg/*

# zig 0.17.1 from extra (pulls clang22, lld22 and llvm22-libs).
RUN pacman -S --noconfirm --needed --disable-sandbox zig \
    && rm -rf /var/cache/pacman/pkg/*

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
