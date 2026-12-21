FROM archlinux:latest
RUN set -eu; \
    printf '%s\n' \
    'Server = https://geo.mirror.pkgbuild.com/$repo/os/$arch' \
    'Server = https://fastly.mirror.pkgbuild.com/$repo/os/$arch' \
    'Server = https://mirrors.mit.edu/archlinux/$repo/os/$arch' \
    'Server = https://mirror.rackspace.com/archlinux/$repo/os/$arch' \
    'Server = https://mirror.fcix.net/archlinux/$repo/os/$arch' \
    'Server = https://ftp.halifax.rwth-aachen.de/archlinux/$repo/os/$arch' \
    > /etc/pacman.d/mirrorlist; \
    i=0; until pacman -Syu --noconfirm; do i=$((i+1)); [ "$i" -lt 6 ] || exit 1; sleep 5; done; \
    i=0; until pacman -S --needed --noconfirm archiso grub git python shellcheck gum gnupg curl zstd; do i=$((i+1)); [ "$i" -lt 6 ] || exit 1; sleep 5; done
WORKDIR /project
ENV PYTHONDONTWRITEBYTECODE=1
