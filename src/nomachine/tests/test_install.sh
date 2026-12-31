#!/usr/bin/env bash
# Offline tests. Mock all downloads, package manager calls and service changes.
set -euo pipefail
# shellcheck source=src/nomachine/install.sh
source "$(dirname "${BASH_SOURCE[0]}")/../install.sh"

sandbox="$(mktemp -d)"
trap 'rm -rf -- "$sandbox"' EXIT
if ! command -v sha256sum >/dev/null; then
    sha256sum() { shasum -a 256 "$@"; }
fi

detect_format() { echo "$family"; }
dpkg() { [[ "$*" == --print-architecture ]] && echo "$machine"; }
dpkg-query() { [[ -f "$sandbox/version" ]] && echo "install ok installed $(cat "$sandbox/version")"; }
rpm() {
    if [[ "$1" == --eval ]]; then
        echo "$machine"
    elif [[ -f "$sandbox/version" ]]; then
        cat "$sandbox/version"
    else
        echo "package nomachine is not installed"
        return 1
    fi
}
curl() {
    while [[ "$1" != -o ]]; do shift; done
    echo "$3" >> "$sandbox/downloads"
    printf '%s' "${payload:-test}" > "$2"
}
sudo() { exit 99; }
as_root() {
    echo "$*" >> "$sandbox/calls"
    case "$*" in
        "dpkg -i "*|"rpm -Uvh "*) echo '9.8.2-1' > "$sandbox/version" ;;
        "systemctl enable nxserver.service"|"$NXSERVER --startmode automatic") ;;
        "$NXSERVER --startmode nxd automatic") ;;
        "$NXSERVER --startup --start-mode automatic") touch "$sandbox/started" ;;
        "$NXSERVER --start nxd")
            if [[ ! -f "$sandbox/blocked" ]]; then touch "$sandbox/nxd"; fi
            ;;
        "$NXSERVER --start") touch "$sandbox/accept" ;;
        "$NXSERVER --status")
            [[ -f "$sandbox/started" ]] || return 1
            echo 'NX> 122 Enabled service: nxserver.'
            if [[ -f "$sandbox/nxd" ]]; then echo 'NX> 122 Enabled service: nxd.'
            else echo 'NX> 123 Disabled service: nxd.'; fi
            if [[ ! -f "$sandbox/accept" ]]; then echo 'NX> 111 New connections to NoMachine server are disabled.'; fi
            ;;
        *) return 99 ;;
    esac
}

[[ "$(package_format ubuntu debian)" == deb ]]
[[ "$(package_format rocky 'rhel centos fedora')" == rpm ]]
if (package_format alpine '') >/dev/null 2>&1; then exit 1; fi
for target in amd64.deb i386.deb armhf.deb arm64.deb x86_64.rpm aarch64.rpm i686.rpm armv7hl.rpm; do
    family="${target##*.}"
    machine="${target%.*}"
    output="$(main --dry-run)"
    [[ "$output" == *"$RELEASE_URL/nomachine_9.8.2_1_$target"* ]]
done
machine=riscv64
if (main --dry-run) 2>/dev/null; then exit 1; fi
[[ ! -e "$sandbox/downloads" && ! -e "$sandbox/calls" ]]

# Use a known fixture digest without changing the pinned release manifest.
SCRIPT_DIR="$sandbox"
for target in amd64.deb aarch64.rpm; do
    family="${target##*.}"
    machine="${target%.*}"
    file="nomachine_9.8.2_1_$target"
    printf '9f86d081884c7d659a2feaa0c55ad015a3bf4f1b2b0b822cd15d6c15b0f00a08  %s\n' "$file" > "$sandbox/SHA256SUMS"
    if (payload=corrupt main) >/dev/null 2>&1; then exit 1; fi
    [[ ! -e "$sandbox/calls" ]]
    rm "$sandbox/downloads"
    main >/dev/null
    main >/dev/null
    [[ "$(cat "$sandbox/downloads")" == "$RELEASE_URL/$file" ]]
    [[ "$(grep -cE '^(rpm|dpkg) ' "$sandbox/calls")" == 1 ]]
    [[ "$(grep -c -- '--startup' "$sandbox/calls")" == 1 ]]
    grep -q -- '--startmode nxd automatic' "$sandbox/calls"
    [[ -f "$sandbox/accept" && -f "$sandbox/nxd" ]]
    rm "$sandbox/nxd"
    touch "$sandbox/blocked"
    if (main) >/dev/null 2>&1; then exit 1; fi
    rm "$sandbox/blocked"
    echo '10.0.0-1' > "$sandbox/version"
    rm "$sandbox/calls" "$sandbox/downloads"
    if (main) >/dev/null 2>&1; then exit 1; fi
    [[ ! -e "$sandbox/downloads" && ! -e "$sandbox/calls" ]]
    rm "$sandbox"/{version,started,accept}
done
echo 'NoMachine installer tests passed.'
