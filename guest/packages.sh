#!/bin/sh
# Install what the platform needs and the guest lacks. Nothing else is upgraded, except a cloud-init
# older than the release that reads the platform's password users.
. ./lib.sh

REPO_DIR=$PM_DIR/repos
REPO_URL=${PM_REPO_URL%/}
# chpasswd.users requires cloud-init 22.3.
CLOUD_INIT_FLOOR=22.3

if [ "$FAMILY" = el ]; then
    # Metadata and downloaded packages stay in the scratch directory, off the guest's disk.
    PM_OPTS="-y --setopt=timeout=30 --setopt=retries=3 --setopt=cachedir=$PM_DIR/cache --setopt=keepcache=0 --setopt=install_weak_deps=False"
    if [ -n "$REPO_URL" ]; then
        mkdir -p "$REPO_DIR"
        for tree in BaseOS AppStream; do
            printf '[petasus-%s]\nname=%s\nbaseurl=%s/%s\ngpgcheck=0\n\n' "$tree" "$tree" "$REPO_URL" "$tree"
        done >"$REPO_DIR/petasus.repo"
        # Repositories in dnf.conf stay off too; the subscription plugins would record these as product sources.
        PM_OPTS="$PM_OPTS --setopt=reposdir=$REPO_DIR --disablerepo=* --enablerepo=petasus-BaseOS,petasus-AppStream"
        PM_OPTS="$PM_OPTS --disableplugin=subscription-manager,product-id"
        info repos "packages come from $REPO_URL only"
    fi
    pm_install() { dnf $PM_OPTS install "$@"; }
    pm_reinstall() { dnf $PM_OPTS reinstall "$@"; }
    pm_upgrade() { dnf $PM_OPTS upgrade "$@"; }
else
    # Package installation must run unattended, including needrestart.
    export DEBIAN_FRONTEND=noninteractive NEEDRESTART_SUSPEND=1
    # Package lists, downloaded packages and APT's caches stay in the scratch directory.
    mkdir -p "$PM_DIR/cache/lists/partial" "$PM_DIR/cache/archives/partial"
    APT_OPTS="-y -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold -o Acquire::http::Timeout=30 -o Acquire::https::Timeout=30 -o Acquire::Retries=2 -o Acquire::ForceIPv4=true -o APT::Sandbox::User=root -o Dir::State::lists=$PM_DIR/cache/lists -o Dir::Cache=$PM_DIR/cache -o Dir::Cache::archives=$PM_DIR/cache/archives"
    if [ -n "$REPO_URL" ]; then
        [ -n "$OS_CODENAME" ] || fail repos "the guest's os-release names no VERSION_CODENAME for the APT suite"
        mkdir -p "$REPO_DIR"
        # The platform's packages are in main, qemu-guest-agent in universe. APT skips a missing component.
        printf 'deb [trusted=yes] %s %s main universe\n' "$REPO_URL" "$OS_CODENAME" >"$REPO_DIR/petasus.list"
        if [ -n "$PM_PACKAGES" ]; then
            printf 'deb [trusted=yes] file:%s ./\n' "$PM_PACKAGES" >>"$REPO_DIR/petasus.list"
            info repos "packages come from $REPO_URL and the packages stored for $OS_CODENAME only"
        else
            info repos "packages come from $REPO_URL only"
        fi
        APT_OPTS="$APT_OPTS -o Dir::Etc::sourcelist=$REPO_DIR/petasus.list -o Dir::Etc::sourceparts=/dev/null"
    fi
    # Suppress service starts in the chroot.
    if [ ! -e /usr/sbin/policy-rc.d ]; then
        printf '#!/bin/sh\nexit 101\n' >/usr/sbin/policy-rc.d
        chmod 755 /usr/sbin/policy-rc.d
        trap 'rm -f /usr/sbin/policy-rc.d' EXIT
    fi
    APT_UPDATED=
    apt_update() {
        [ -n "$APT_UPDATED" ] && return 0
        # shellcheck disable=SC2086
        apt-get $APT_OPTS update && APT_UPDATED=1
    }
    # shellcheck disable=SC2086
    pm_install() { apt_update && apt-get $APT_OPTS --no-install-recommends install "$@"; }
    # shellcheck disable=SC2086
    pm_upgrade() { apt_update && apt-get $APT_OPTS --no-install-recommends install --only-upgrade "$@"; }
fi

retry() {
    _try=1
    while ! "$@"; do
        [ "$_try" -ge 3 ] && return 1
        _try=$((_try + 1))
        sleep 10
    done
}

# The Makefile's UBUNTU_PACKAGES stores the Ubuntu choices for conversions with REPO_URL.
wanted="cloud-init qemu-guest-agent lvm2 xfsprogs openssh-server sudo dosfstools"
if [ "$FAMILY" = el ]; then
    wanted="$wanted cloud-utils-growpart NetworkManager"
    # growpart before 0.31 grows GPT partitions with sgdisk; EL 10 has no gdisk.
    [ "$OS_MAJOR" -lt 10 ] && wanted="$wanted gdisk"
    efi_packages="grub2-efi-$EFI_ARCH shim-$EFI_ARCH"
else
    wanted="$wanted cloud-guest-utils"
    # Ubuntu cloud-init configures the platform NIC through netplan.
    [ "$OS_ID" = ubuntu ] && wanted="$wanted netplan.io"
    efi_packages="grub-efi-$DEB_ARCH"
    if [ "$PM_EFI_INSTALL" = 1 ]; then
        # Every GRUB update also writes the removable-media path and leaves NVRAM alone: the firmware
        # keeps no boot entries.
        printf '%s\n' "grub-efi-$DEB_ARCH grub2/force_efi_extra_removable boolean true" \
            "grub-efi-$DEB_ARCH grub2/update_nvram boolean false" | debconf-set-selections
    fi
fi

missing=
for package in $wanted; do
    pkg_installed "$package" || missing="$missing $package"
done
reinstall=
if [ "$PM_EFI_INSTALL" = 1 ]; then
    for package in $efi_packages; do
        if ! pkg_installed "$package"; then
            missing="$missing $package"
        elif [ "$FAMILY" = el ]; then
            reinstall="$reinstall $package"
        fi
    done
fi

if [ -n "$REPO_URL" ]; then
    HINT="$REPO_URL must serve the installation repositories of the guest's release"
else
    HINT="if the guest's own repositories are unreachable, give REPO_URL"
fi
if [ -n "$missing$reinstall" ]; then
    free_kb=$(df -Pk / | awk 'NR==2 {print $4}')
    [ "${free_kb:-0}" -ge 102400 ] ||
        fail packages "the guest's root filesystem has $((free_kb / 1024)) MiB free; installing$missing$reinstall needs room"
fi
if [ -n "$missing" ]; then
    info packages "installing:$missing"
    # shellcheck disable=SC2086
    retry pm_install $missing || fail packages "could not install:$missing ($HINT)"
else
    info packages "every package the platform needs is installed"
fi
if [ -n "$reinstall" ]; then
    # Reinstalling populates the mounted ESP with the packaged loaders.
    # shellcheck disable=SC2086
    retry pm_reinstall $reinstall || fail packages "could not reinstall:$reinstall ($HINT)"
fi
case " $missing " in *" openssh-server "*) : >"$PM_DIR/installed-openssh-server" ;; esac

ci_version() { cloud-init --version 2>&1 | sed -n 's/.* \([0-9][0-9]*\.[0-9][0-9.]*\).*/\1/p' | head -n 1; }
version=$(ci_version)
if [ -n "$version" ] && version_lt "$version" "$CLOUD_INIT_FLOOR"; then
    info packages "cloud-init $version predates $CLOUD_INIT_FLOOR; trying the newest the repositories carry"
    retry pm_upgrade cloud-init || true
    version=$(ci_version)
fi
if [ -z "$version" ]; then
    fail packages "cloud-init does not run in this guest"
elif version_lt "$version" "$CLOUD_INIT_FLOOR"; then
    restrict password-users "cloud-init $version ignores the password users the platform sets (chpasswd.users needs $CLOUD_INIT_FLOOR); SSH keys work"
fi
info packages "cloud-init $version"

if [ "$FAMILY" = el ]; then
    rm -rf /var/cache/dnf/*
else
    apt-get clean && rm -rf /var/lib/apt/lists/*
fi && info packages "emptied the package caches" || warn packages "could not empty the package caches"
exit 0
