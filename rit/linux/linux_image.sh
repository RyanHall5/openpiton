#!/usr/bin/env bash
# linux_image.sh: build, keep, describe and compare Linux boot images
# (OpenSBI fw_payload.bin) for OpenPiton+Ariane.
#
#   linux_image.sh check                 is this machine ready to build? (tools, disk, network)
#   linux_image.sh build [NAME] [--bg]   build Balkind's ariane-sdk image at pinned versions,
#                                        then store it as $LINUX_IMAGES/NAME
#                                        (--bg: keep running after logout; log path printed)
#   linux_image.sh import FILE NAME      store someone else's fw_payload.bin as $LINUX_IMAGES/NAME
#   linux_image.sh status                is the build running, finished or stopped? current step
#   linux_image.sh list                  stored images
#   linux_image.sh info NAME             what's in a stored image
#   linux_image.sh compare NAME1 NAME2   what differs between two stored images
#
# Settings (environment variables):
#   LINUX_BUILD   where sources and build output go  (default ~/linux_build, needs ~20 GB)
#   LINUX_IMAGES  where finished images are kept     (default ~/linux_images)
#   JOBS          parallel compile jobs              (default 16; the lab machine has 48 CPUs)
#
# What gets built (see rit/docs/linux_sim.md, "Building the Linux image"):
#   github.com/Jbalkind/ariane-sdk, branch openpiton-opensbi, unchanged except that the kernel
#   source is pinned to a commit instead of a branch name. Buildroot 2024.05.2 builds a
#   compiler, BusyBox and Linux 6.2 (github.com/openpiton/linux, cva6platform-6.2) with the root
#   file system built into the kernel; OpenSBI 1.2 (PLATFORM=fpga/openpiton) wraps it into
#   fw_payload.bin, which starts at 0x80000000.
set -euo pipefail

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
INFO="$HERE/image_info.py"

# ---- pinned sources -------------------------------------------------------------------------
SDK_URL=https://github.com/Jbalkind/ariane-sdk
SDK_COMMIT=0d927b3363533affc6f08c59c37ed09430ed3b30     # branch openpiton-opensbi ("opensbi 1.2 seems to work")
# The SDK pins its submodules: buildroot 078f99a (= Buildroot 2024.05.2), opensbi 6b5188c (= OpenSBI 1.2).
# The buildroot submodule's own URL (git://git.buildroot.net) uses a port firewalls often block;
# GitHub's official mirror has the same commits.
BUILDROOT_URL=https://github.com/buildroot/buildroot
BUILDROOT_COMMIT=078f99a31528e27b97cc49d51bca9da95a6a036c
OPENSBI_COMMIT=6b5188ca14e59ce7bf71afe4e7d3d557c3d31bf8
# The SDK downloads the kernel as "the current tip of branch cva6platform-6.2". That branch
# hasn't moved since 2023-11-04 ("feat: functioning 6.2 driver"), so this is the same source,
# but pinned so a rebuild next year still gets it.
LINUX_COMMIT=8b59027439ca0dad9ddf843715fccb7b9dc7e877
LINUX_TARBALL_BRANCH=https://github.com/openpiton/linux/archive/cva6platform-6.2.tar.gz
LINUX_TARBALL=https://github.com/openpiton/linux/archive/${LINUX_COMMIT}.tar.gz

LINUX_BUILD=${LINUX_BUILD:-$HOME/linux_build}
LINUX_IMAGES=${LINUX_IMAGES:-$HOME/linux_images}
JOBS=${JOBS:-16}
SDK="$LINUX_BUILD/ariane-sdk"
HOSTBIN="$LINUX_BUILD/hostbin"

die() { echo "linux_image: $*" >&2; exit 1; }
say() { echo "== $*"; }

# Buildroot refuses to run with some environments (e.g. '.' in PATH or LD_LIBRARY_PATH, which
# tool setup scripts like openpiton_env.sh can leave behind). Builds run with a minimal,
# fixed environment instead, which also keeps the openpiton RISC-V tools out of the way.
clean_env() {
    local path="/usr/local/bin:/usr/bin:/bin"
    [ -x "$HOSTBIN/wget" ] && path="$HOSTBIN:$path"
    local -a e=(HOME="$HOME" USER="${USER:-$(id -un)}" LOGNAME="${USER:-$(id -un)}"
                TERM=dumb LANG=C LC_ALL=C PATH="$path"
                BR2_DL_DIR="$LINUX_BUILD/dl" BR_CACHE_DIR="$LINUX_BUILD/ccache")
    local v
    for v in http_proxy https_proxy no_proxy HTTP_PROXY HTTPS_PROXY NO_PROXY; do
        [ -n "${!v:-}" ] && e+=("$v=${!v}")
    done
    env -i "${e[@]}" "$@"
}

# ---- check ----------------------------------------------------------------------------------
cmd_check() {
    local bad=0 warn=0 p
    say "Programs"
    local missing=()
    for p in which sed make gcc g++ bash patch gzip bzip2 perl tar cpio unzip rsync bc file \
             find xargs cmp git python3; do
        command -v "$p" >/dev/null 2>&1 || missing+=("$p")
    done
    if ! command -v wget >/dev/null 2>&1; then
        if command -v curl >/dev/null 2>&1; then
            echo "   wget missing: build will use a small curl-based stand-in (fine)"
        else
            missing+=("wget (or curl)")
        fi
    fi
    if [ ${#missing[@]} -eq 0 ]; then
        echo "   all present (gcc $(gcc -dumpfullversion 2>/dev/null || gcc -dumpversion))"
    else
        echo "   MISSING: ${missing[*]}"; bad=1
    fi

    say "Perl modules (Buildroot needs these; RHEL ships some as separate packages)"
    local pm pmiss=()
    for pm in Data::Dumper English ExtUtils::MakeMaker Thread::Queue FindBin IPC::Cmd; do
        perl -M"$pm" -e1 >/dev/null 2>&1 || pmiss+=("$pm")
    done
    if [ ${#pmiss[@]} -eq 0 ]; then
        echo "   all present"
    else
        echo "   MISSING: ${pmiss[*]}"
        echo "   (RHEL packages: $(printf 'perl-%s ' "${pmiss[@]//::/-}"))"
        bad=1
    fi

    say "Disk space for $LINUX_BUILD"
    local d="$LINUX_BUILD"; while [ ! -d "$d" ]; do d=$(dirname "$d"); done
    local avail_gb=$(( $(df -Pk "$d" | awk 'NR==2{print $4}') / 1024 / 1024 ))
    local fstype; fstype=$(stat -f -c %T "$d" 2>/dev/null || echo unknown)
    if [ "$avail_gb" -gt 100000 ]; then
        # Network storage often reports the whole server's size, not what you may use.
        echo "   network storage ($fstype): reports ${avail_gb} GB, which is the server, not your share."
        echo "   Your limit is your quota: check 'quota -s' (need ~20 GB)."
        warn=1
    elif [ "$avail_gb" -lt 20 ]; then
        echo "   only ${avail_gb} GB free on $(df -P "$d" | awk 'NR==2{print $6}'); need ~20 GB"
        echo "   (set LINUX_BUILD to a roomier place)"; bad=1
    else
        echo "   ${avail_gb} GB free on $fstype (need ~20 GB)"
    fi
    if command -v quota >/dev/null 2>&1 && quota -s 2>/dev/null | grep -q '\*'; then
        echo "   WARNING: 'quota -s' shows you at or over a quota"; warn=1
    fi

    say "Network (source downloads)"
    local url code
    for url in https://github.com https://sources.buildroot.net https://ftpmirror.gnu.org \
               https://cdn.kernel.org https://busybox.net; do
        if command -v curl >/dev/null 2>&1; then
            code=$(curl -s -o /dev/null -m 15 -I -w '%{http_code}' "$url" 2>/dev/null || true)
        else
            code=$(wget -q -T 15 --spider -S "$url" 2>&1 | awk '/HTTP\//{c=$2} END{print c}' || true)
        fi
        if [[ "$code" =~ ^[1-5][0-9][0-9]$ ]]; then          # any HTTP answer = reachable
            echo "   ok   $url"
        else
            echo "   FAIL $url (${code:-no answer})"; warn=1
        fi
    done
    echo "   (Buildroot falls back to sources.buildroot.net when a project's own site fails;"
    echo "    github.com and that one are the two that matter)"

    echo
    if [ $bad -ne 0 ]; then
        echo "NOT READY: fix the items marked MISSING / need above."
        return 1
    fi
    [ $warn -ne 0 ] && echo "Ready, with warnings above." || echo "Ready to build."
}

# ---- build ----------------------------------------------------------------------------------
make_wget_standin() {
    command -v wget >/dev/null 2>&1 && return 0
    command -v curl >/dev/null 2>&1 || die "neither wget nor curl found"
    mkdir -p "$HOSTBIN"
    cat > "$HOSTBIN/wget" <<'EOF'
#!/bin/sh
# Stand-in for wget, enough for Buildroot's downloads: wget [-q] [-nd] [-t N] -O FILE URL
out=; url=; q=
while [ $# -gt 0 ]; do
    case "$1" in
        -O) out=$2; shift 2 ;;
        -t|-T) shift 2 ;;
        -q) q=-s; shift ;;
        -*) shift ;;
        *) url=$1; shift ;;
    esac
done
exec curl $q -fL --retry 3 -o "$out" "$url"
EOF
    chmod +x "$HOSTBIN/wget"
}

fetch_sources() {
    if [ ! -d "$SDK/.git" ]; then
        say "Downloading ariane-sdk"
        git clone -q "$SDK_URL" "$SDK"
    fi
    cd "$SDK"
    git -c advice.detachedHead=false checkout -q "$SDK_COMMIT"
    say "Downloading Buildroot and OpenSBI (pinned by the SDK)"
    git submodule init -q                                   # copies URLs from .gitmodules...
    git config submodule.buildroot.url "$BUILDROOT_URL"     # ...then point buildroot at the mirror
    git submodule update -q
    [ "$(git -C buildroot rev-parse HEAD)" = "$BUILDROOT_COMMIT" ] || die "unexpected buildroot commit"
    [ "$(git -C opensbi rev-parse HEAD)" = "$OPENSBI_COMMIT" ] || die "unexpected opensbi commit"
    # The one change to the SDK: kernel source by commit instead of by branch name.
    if grep -q "$LINUX_TARBALL_BRANCH" configs/buildroot_defconfig; then
        sed -i "s#$LINUX_TARBALL_BRANCH#$LINUX_TARBALL#" configs/buildroot_defconfig
    fi
    grep -q "$LINUX_TARBALL" configs/buildroot_defconfig || die "couldn't pin the kernel source"
}

cmd_build() {
    local name="" bg=0 a
    for a in "$@"; do
        case "$a" in
            --bg) bg=1 ;;
            -*) die "unknown option $a" ;;
            *) name=$a ;;
        esac
    done
    # No name: resume an unfinished build if there is one, else a new name with today's date.
    if [ -z "$name" ]; then
        name=$(unfinished_build)
        [ -n "$name" ] && echo "Resuming unfinished build: $name"
    fi
    [ -n "$name" ] || name="ariane-sdk-6.2_rit_$(date +%Y%m%d)"
    [[ "$name" =~ ^[A-Za-z0-9._-]+$ ]] || die "image names: letters, digits, . _ - only"
    [ -e "$LINUX_IMAGES/$name" ] && die "$LINUX_IMAGES/$name already exists (pick another name)"

    mkdir -p "$LINUX_BUILD/logs"
    local log="$LINUX_BUILD/logs/build_${name}.log"
    if [ $bg -eq 1 ]; then
        LINUX_IMAGE_LOGGING=1 setsid nohup "$0" build "$name" >> "$log" 2>&1 < /dev/null &
        echo "Building in the background (pid $!). Follow it with:"
        echo "    tail -f $log"
        echo "If the machine reboots, run the same command again: it picks up where it stopped."
        return 0
    fi
    if [ -z "${LINUX_IMAGE_LOGGING:-}" ]; then
        export LINUX_IMAGE_LOGGING=1
        exec > >(tee -a "$log") 2>&1
    fi
    echo "---- $(date '+%Y-%m-%d %H:%M:%S') build $name"
    echo "$name" > "$LINUX_BUILD/unfinished"

    cmd_check || die "machine not ready (see above)"
    make_wget_standin
    fetch_sources
    cd "$SDK"
    local t0=$SECONDS

    say "Buildroot: compiler, BusyBox, kernel ($JOBS jobs). About 1-2 hours the first time."
    clean_env make -C buildroot defconfig BR2_DEFCONFIG=../configs/buildroot_defconfig
    clean_env make -C buildroot BR2_JLEVEL="$JOBS"
    cp buildroot/output/images/Image Image

    say "OpenSBI: wrap the kernel into fw_payload.bin"
    clean_env PATH="$SDK/buildroot/output/host/bin:/usr/local/bin:/usr/bin:/bin" \
        make -C opensbi PLATFORM=fpga/openpiton FW_PAYLOAD_PATH=../Image \
             ARCH=riscv CROSS_COMPILE=riscv64-linux- -j"$JOBS"
    cp opensbi/build/platform/fpga/openpiton/firmware/fw_payload.bin fw_payload.bin

    store "$name" "$SDK/fw_payload.bin" built
    rm -f "$LINUX_BUILD/unfinished"
    local mins=$(( (SECONDS - t0) / 60 ))
    echo "Build took ${mins} min."
}

# Keep an image with everything needed to tell later what it was.
store() {
    local name=$1 file=$2 how=$3
    local dir="$LINUX_IMAGES/$name"
    mkdir -p "$dir"
    cp "$file" "$dir/fw_payload.bin"
    {
        echo "name: $name"
        echo "stored: $(date '+%Y-%m-%d %H:%M %Z') by ${USER:-?} on $(hostname)"
        if [ "$how" = built ]; then
            echo "how: built with rit/linux/linux_image.sh"
            echo "ariane_sdk: $SDK_URL @ $SDK_COMMIT (branch openpiton-opensbi)"
            echo "buildroot: $BUILDROOT_COMMIT (2024.05.2)"
            echo "opensbi: $OPENSBI_COMMIT (1.2), PLATFORM=fpga/openpiton"
            echo "linux: github.com/openpiton/linux @ $LINUX_COMMIT (branch cva6platform-6.2)"
            echo "host_gcc: $(gcc -dumpfullversion 2>/dev/null || gcc -dumpversion)"
            echo "change_to_sdk: kernel tarball URL pinned to the commit (same source)"
        else
            echo "how: imported from $file"
        fi
    } > "$dir/build_info.txt"

    if [ "$how" = built ]; then
        cp "$SDK/Image" "$dir/Image"
        mkdir -p "$dir/configs"
        cp "$SDK/buildroot/.config" "$dir/configs/buildroot.config"
        cp "$SDK/buildroot/output/build/linux-custom/.config" "$dir/configs/linux.config" 2>/dev/null || true
        cp "$SDK"/buildroot/output/build/busybox-*/.config "$dir/configs/busybox.config" 2>/dev/null || true
        (cd "$SDK" && git diff) > "$dir/configs/sdk_changes.diff"
        local log="$LINUX_BUILD/logs/build_${name}.log"
        [ -f "$log" ] && gzip -c "$log" > "$dir/build.log.gz"
        # Same bytes as an ELF loaded at 0x80000000, for the simulator's loader (sims -precompiled).
        "$SDK/buildroot/output/host/bin/riscv64-linux-objcopy" -I binary -O elf64-littleriscv \
            -B riscv --change-addresses 0x80000000 --set-start 0x80000000 \
            "$dir/fw_payload.bin" "$dir/fw_payload.elf" || true
    fi

    python3 "$INFO" describe "$dir/fw_payload.bin" "$dir/info" > /dev/null
    (cd "$dir" && sha256sum fw_payload.bin $( [ -f Image ] && echo Image ) > sha256sums.txt)
    echo
    echo "Stored: $dir"
    sed 's/^/    /' "$dir/info/summary.txt"
}

cmd_import() {
    [ $# -eq 2 ] || die "usage: linux_image.sh import FILE NAME"
    local file=$1 name=$2
    [ -f "$file" ] || die "no such file: $file"
    [[ "$name" =~ ^[A-Za-z0-9._-]+$ ]] || die "image names: letters, digits, . _ - only"
    [ -e "$LINUX_IMAGES/$name" ] && die "$LINUX_IMAGES/$name already exists"
    store "$name" "$(readlink -f "$file")" imported
}

image_dir() {
    local d="$LINUX_IMAGES/$1"
    [ -f "$d/fw_payload.bin" ] || die "no stored image '$1' (see: linux_image.sh list)"
    [ -f "$d/info/summary.txt" ] || python3 "$INFO" describe "$d/fw_payload.bin" "$d/info" > /dev/null
    echo "$d"
}

# Name of a build that started but wasn't stored (newest first), or nothing.
unfinished_build() {
    if [ -f "$LINUX_BUILD/unfinished" ]; then cat "$LINUX_BUILD/unfinished"; return; fi
    local log n
    for log in $(ls -t "$LINUX_BUILD"/logs/build_*.log 2>/dev/null); do
        n=$(basename "$log" .log); n=${n#build_}
        [ -f "$LINUX_IMAGES/$n/fw_payload.bin" ] || { echo "$n"; return; }
    done
}

cmd_status() {
    local name log
    name=$(unfinished_build)
    if [ -z "$name" ]; then
        log=$(ls -t "$LINUX_BUILD"/logs/build_*.log 2>/dev/null | head -1 || true)
        [ -n "$log" ] || { echo "No builds yet."; return 0; }
        name=$(basename "$log" .log); name=${name#build_}
    fi
    log="$LINUX_BUILD/logs/build_${name}.log"
    local pids
    pids=$(pgrep -f "linux_image.sh build" | grep -vx "$$" | tr '\n' ' ' || true)
    echo "Build:   $name"
    echo "Log:     $log"
    if [ -n "$pids" ]; then
        echo "State:   RUNNING (pid $pids)"
    elif [ -f "$LINUX_IMAGES/$name/fw_payload.bin" ]; then
        echo "State:   FINISHED, stored in $LINUX_IMAGES/$name"
    else
        echo "State:   STOPPED before finishing (error, reboot, or killed)"
        echo "         look at the log's end; to continue: rit/linux/linux_image.sh build --bg"
    fi
    if [ -f "$log" ]; then
        echo "Started: $(sed -n 's/^---- \([0-9-]* [0-9:]*\) build .*/\1/p' "$log" | tail -1)"
        echo "Packages done: $(sed 's/\x1b\[[0-9;]*m//g' "$log" | grep '^>>> .* Installing to' | awk '{print $2}' | sort -u | wc -l)"
        echo "Current/last step:"
        sed 's/\x1b\[[0-9;]*m//g' "$log" | grep '^>>> ' | tail -3 | sed 's/^/    /'
    fi
}

cmd_list() {
    [ -d "$LINUX_IMAGES" ] || { echo "(no images yet in $LINUX_IMAGES)"; return 0; }
    local d n=0
    for d in "$LINUX_IMAGES"/*/; do
        [ -f "$d/fw_payload.bin" ] || continue
        n=$((n + 1))
        printf '%-36s %s  %s\n' "$(basename "$d")" \
            "$(sha256sum "$d/fw_payload.bin" | cut -c1-12)" \
            "$(sed -n 's/^how: //p' "$d/build_info.txt" 2>/dev/null)"
    done
    [ $n -gt 0 ] || echo "(no images yet in $LINUX_IMAGES)"
}

cmd_info() {
    [ $# -eq 1 ] || die "usage: linux_image.sh info NAME"
    local d; d=$(image_dir "$1")
    cat "$d/build_info.txt"; echo; cat "$d/info/summary.txt"
}

cmd_compare() {
    [ $# -eq 2 ] || die "usage: linux_image.sh compare NAME1 NAME2"
    local a b; a=$(image_dir "$1"); b=$(image_dir "$2")
    python3 "$INFO" compare "$a/info" "$b/info"
}

case "${1:-}" in
    check)   shift; cmd_check "$@" ;;
    build)   shift; cmd_build "$@" ;;
    import)  shift; cmd_import "$@" ;;
    list)    shift; cmd_list "$@" ;;
    status)  shift; cmd_status "$@" ;;
    info)    shift; cmd_info "$@" ;;
    compare) shift; cmd_compare "$@" ;;
    *) sed -n '2,14p' "$0" | sed 's/^# \{0,1\}//'; exit 2 ;;
esac
