#!/usr/bin/env bash
# Install the pinned NoMachine server package on Linux.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
readonly RELEASE_URL="https://github.com/DashBear/nomachine-9.8.2-archive/releases/download/NoMachine_9.8.2"
readonly VERSION="9.8.2-1"
readonly NXSERVER=/etc/NX/nxserver

log() {
    printf '[nomachine] %s\n' "$*"
}

die() {
    printf '[nomachine][ERROR] %s\n' "$*" >&2
    exit 1
}

usage() {
    cat <<'HELP'
用法：bash src/nomachine/install.sh [--dry-run]
安装 NoMachine 9.8.2-1，启用开机自启并允许 NX 连接。需要已有桌面环境。
  --dry-run   仅显示当前系统对应的安装包和 SHA-256
  -h, --help  显示帮助
HELP
}

detect_format() {
    [[ "$(uname -s)" == Linux ]] || die "仅支持 Linux。"
    [[ -r /etc/os-release ]] || die "无法读取 /etc/os-release。"
    # shellcheck source=/dev/null
    source /etc/os-release
    package_format "${ID:-}" "${ID_LIKE:-}"
}

package_format() {
    # Both rpm and dpkg can be installed on the same machine.
    case " $1 $2 " in
        *" debian "*|*" ubuntu "*) echo deb ;;
        *" fedora "*|*" rhel "*|*" centos "*|*" suse "*|*" opensuse "*|*" sles "*|*" amzn "*) echo rpm ;;
        *) die "不支持的 Linux 发行版：$1" ;;
    esac
}

select_package() {
    local arch
    case "$1" in
        deb) arch="$(dpkg --print-architecture)" ;;
        rpm) arch="$(rpm --eval '%{_arch}')" ;;
    esac
    # Use the userspace ABI, including 32-bit systems running a 64-bit kernel.
    case "$1:$arch" in
        deb:amd64|deb:i386|deb:arm64|deb:armhf|rpm:x86_64|rpm:i686|rpm:aarch64|rpm:armv7hl) ;;
        *) die "此版本没有适用于 $arch 的 $1 安装包。" ;;
    esac
    printf 'nomachine_%s_%s.%s\n' "${VERSION/-/_}" "$arch" "$1"
}

installed_version() {
    local state
    if [[ "$1" == deb ]]; then
        state="$(dpkg-query -W -f='${Status} ${Version}' nomachine 2>/dev/null)" || return 0
        if [[ "$state" == *" ok installed "* ]]; then
            printf '%s\n' "${state##* }"
        fi
    else
        # rpm also prints its "not installed" diagnostic to stdout.
        state="$(rpm -q --qf '%{VERSION}-%{RELEASE}' nomachine 2>/dev/null)" || return 0
        printf '%s\n' "$state"
    fi
}

as_root() {
    if (( EUID == 0 )); then
        "$@"
    else
        sudo "$@"
    fi
}

download_package() {
    local url="$1" destination="$2" attempt
    if command -v curl >/dev/null; then
        for attempt in 1 2 3; do
            log "下载尝试 $attempt/3"
            if curl -fSL --http1.1 --proto '=https' --connect-timeout 20 \
                --speed-time 60 --speed-limit 1024 -C - -o "$destination" "$url"; then
                return 0
            elif [[ $? == 33 ]]; then
                # A proxy may reject range requests. Retry from the beginning.
                rm -f -- "$destination"
            fi
        done
        die "下载失败：$url"
    elif command -v wget >/dev/null; then
        wget --https-only --tries=3 --timeout=30 -O "$destination" "$url"
    else
        die "请先安装 curl 或 wget。"
    fi
}

install_package() (
    local format="$1" file="$2" digest="$3" tmp
    command -v sha256sum >/dev/null || die "未找到 sha256sum，请安装 coreutils。"
    tmp="$(mktemp -d)"
    trap 'rm -rf -- "$tmp"' EXIT

    download_package "$RELEASE_URL/$file" "$tmp/$file"
    (cd "$tmp" && printf '%s  %s\n' "$digest" "$file" | sha256sum -c -) ||
        die "SHA-256 校验失败，已终止安装。"

    if [[ "$format" == deb ]]; then
        as_root dpkg -i "$tmp/$file"
    else
        as_root rpm -Uvh "$tmp/$file"
    fi
)

nxserver() {
    as_root "$NXSERVER" "$@"
}

configure_server() {
    local status
    log "正在配置开机自启和 NX 连接"
    if [[ -d /run/systemd/system ]]; then
        as_root systemctl enable nxserver.service
    else
        nxserver --startmode automatic
    fi
    status="$(nxserver --status)" || status=""
    if [[ "$status" != *"Enabled service: nxserver"* ]]; then
        nxserver --startup --start-mode automatic
    fi
    # The NX listener has its own start mode, independent of nxserver.service.
    nxserver --startmode nxd automatic
    status="$(nxserver --status)" || log "服务尚未就绪，检查 NX 监听和连接状态。"
    if [[ "$status" == *"Disabled service: nxd"* ]]; then
        nxserver --start nxd
    fi
    if [[ "$status" == *"New connections"*"disabled"* ]]; then
        nxserver --start
    fi

    status="$(nxserver --status)" || {
        printf '%s\n' "$status" >&2
        die "无法查询 NX 服务状态，请检查 /usr/NX/var/log/。"
    }
    printf '%s\n' "$status"
    [[ "$status" == *"Enabled service: nxserver"* && "$status" == *"Enabled service: nxd"* &&
        "$status" != *"New connections"*"disabled"* ]] ||
        die "NX 服务未就绪，请检查 sudo $NXSERVER --status 和 /usr/NX/var/log/。"
    log "服务已启动。请用 NoMachine 客户端连接本机 IP（NX 默认端口 4000），使用系统账号登录。"
}

main() {
    local format file digest current
    case "${1:-}" in
        -h|--help) usage; return ;;
        ''|--dry-run) (( $# <= 1 )) || die "参数过多，请查看 --help。" ;;
        *) die "未知参数：$1，请查看 --help。" ;;
    esac
    format="$(detect_format)"
    file="$(select_package "$format")"
    digest="$(awk -v file="$file" '$2 == file {print $1}' "$SCRIPT_DIR/SHA256SUMS")"
    [[ "$digest" =~ ^[0-9a-f]{64}$ ]] || die "$file 缺少有效的 SHA-256。"
    log "安装包：$RELEASE_URL/$file"
    log "SHA-256：$digest"
    if [[ "${1:-}" == --dry-run ]]; then
        return
    fi

    log "NoMachine 默认可能自动放行防火墙端口，请确保仅可信网络可以访问。"
    if (( EUID != 0 )); then
        command -v sudo >/dev/null || die "需要 sudo 或 root 权限。"
    fi
    current="$(installed_version "$format")"
    if [[ "$current" == "$VERSION" ]]; then
        log "已安装 ${VERSION}，跳过下载和安装。"
    elif [[ -n "$current" ]]; then
        die "已安装 NoMachine ${current}，保留现有版本，未进行更改。"
    else
        install_package "$format" "$file" "$digest"
        [[ "$(installed_version "$format")" == "$VERSION" ]] || die "安装后未检测到 NoMachine ${VERSION}。"
    fi
    configure_server
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    main "$@"
fi
