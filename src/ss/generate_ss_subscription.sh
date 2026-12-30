#!/usr/bin/env bash

set -euo pipefail

OUTPUT_DIR="${1:-./ss-subscription}"
PORT="${SS_PORT:-8388}"
METHOD="${SS_METHOD:-chacha20-ietf-poly1305}"
NAME="${SS_NAME:-company-intranet-ss}"

if ! command -v openssl >/dev/null 2>&1; then
  echo "错误：缺少 openssl。请先安装 openssl。" >&2
  exit 1
fi

if ! command -v apt-get >/dev/null 2>&1; then
  echo "错误：当前脚本只支持使用 apt 的 Debian/Ubuntu 系统。" >&2
  exit 1
fi

if ! [[ "${PORT}" =~ ^[0-9]+$ ]] || (( PORT < 1 || PORT > 65535 )); then
  echo "错误：端口必须是 1-65535 范围内的数字。" >&2
  exit 1
fi

TAILSCALE_IP=""
if command -v tailscale >/dev/null 2>&1; then
  TAILSCALE_IP="$(tailscale ip -4 2>/dev/null | head -n1 || true)"
fi
if [[ -z "${TAILSCALE_IP}" ]] && command -v ip >/dev/null 2>&1; then
  TAILSCALE_IP="$(ip -4 -o addr show dev tailscale0 2>/dev/null | awk '{sub(/\/.*/,"",$4); print $4; exit}')"
fi
if [[ -z "${TAILSCALE_IP}" ]]; then
  echo "错误：未找到 Tailscale IPv4 地址，请确认 tailscaled 已运行。" >&2
  exit 1
fi

PASSWORD="$(openssl rand -hex 32)"
USERINFO="$(printf '%s' "${METHOD}:${PASSWORD}" | base64 -w0 | tr '+/' '-_' | tr -d '=')"
URI="ss://${USERINFO}@${TAILSCALE_IP}:${PORT}#${NAME}"

umask 077
mkdir -p "${OUTPUT_DIR}"

echo "请求 sudo 权限并安装 Shadowsocks 服务……"
sudo -v
sudo apt-get update
sudo DEBIAN_FRONTEND=noninteractive apt-get install -y shadowsocks-libev

CONFIG_FILE="/etc/shadowsocks-libev/config.json"
SERVICE_USER="ss-tailscale"
OVERRIDE_DIR="/etc/systemd/system/shadowsocks-libev-server@config.service.d"
OVERRIDE_FILE="${OVERRIDE_DIR}/tailscale.conf"
BACKUP_FILE=""
if sudo test -f "${CONFIG_FILE}"; then
  BACKUP_FILE="/etc/shadowsocks-libev/config.json.backup.$(date +%Y%m%d%H%M%S)"
  sudo cp -a "${CONFIG_FILE}" "${BACKUP_FILE}"
fi

CONFIG_TMP="$(mktemp)"
cleanup() {
  local status=$?
  rm -f "${CONFIG_TMP}"
  if (( status != 0 )); then
    echo "错误：Shadowsocks 配置或启动失败。最近的服务日志如下：" >&2
    sudo -n systemctl --no-pager --full status shadowsocks-libev-server@config >&2 || true
    sudo -n journalctl --no-pager -u shadowsocks-libev-server@config -n 30 >&2 || true
  fi
  exit "${status}"
}
trap cleanup EXIT
cat > "${CONFIG_TMP}" <<EOF
{
  "server": "${TAILSCALE_IP}",
  "server_port": ${PORT},
  "password": "${PASSWORD}",
  "method": "${METHOD}",
  "mode": "tcp_and_udp",
  "fast_open": false
}
EOF
if ! getent group "${SERVICE_USER}" >/dev/null; then
  sudo groupadd --system "${SERVICE_USER}"
fi
if ! id -u "${SERVICE_USER}" >/dev/null 2>&1; then
  sudo useradd --system --gid "${SERVICE_USER}" --no-create-home --shell /usr/sbin/nologin "${SERVICE_USER}"
fi
sudo install -o root -g "${SERVICE_USER}" -m 640 "${CONFIG_TMP}" "${CONFIG_FILE}"
sudo -u "${SERVICE_USER}" test -r "${CONFIG_FILE}"
sudo install -d -o root -g root -m 755 "${OVERRIDE_DIR}"
printf '%s\n' \
  '[Unit]' \
  'After=tailscaled.service network-online.target' \
  'Wants=tailscaled.service network-online.target' \
  '' \
  '[Service]' \
  'DynamicUser=false' \
  "User=${SERVICE_USER}" \
  "Group=${SERVICE_USER}" \
  'Restart=on-failure' \
  'RestartSec=5s' | sudo tee "${OVERRIDE_FILE}" >/dev/null
sudo systemctl enable --now tailscaled
sudo systemctl daemon-reload
sudo systemctl disable --now shadowsocks-libev.service
sudo systemctl enable shadowsocks-libev-server@config
sudo systemctl restart shadowsocks-libev-server@config
sudo systemctl is-active --quiet shadowsocks-libev-server@config

printf '%s\n' "${URI}" > "${OUTPUT_DIR}/ss-node.txt"
printf '%s\n' "${URI}" | base64 -w0 > "${OUTPUT_DIR}/ss-subscription.txt"

cat > "${OUTPUT_DIR}/ss-subscription.md" <<EOF
# Shadowsocks 内网代理

生成时间：$(date -Is)

## 节点信息

- 服务器：\`${TAILSCALE_IP}\`
- 端口：\`${PORT}\`
- 加密：\`${METHOD}\`
- 用途：通过 Tailscale 访问公司内网
- 服务配置：\`${CONFIG_FILE}\`
- systemd 配置：\`${OVERRIDE_FILE}\`
- 服务用户：\`${SERVICE_USER}\`
- 旧配置备份：\`${BACKUP_FILE:-无}\`

## 导入 v2rayN

### 直接导入节点

复制 [ss-node.txt](./ss-node.txt) 中的完整 \`ss://\` 链接，在 v2rayN 中选择“从剪贴板导入服务器”。

### 使用订阅内容

将 [ss-subscription.txt](./ss-subscription.txt) 通过仅 Tailscale 可访问的 HTTPS/HTTP 服务发布，然后把对应 URL 添加到 v2rayN 订阅中。该文件是 Base64 编码的订阅内容，不是公网订阅地址。

## Shadowsocks 服务配置

脚本已经安装并启动 shadowsocks-libev。当前配置如下：

\`\`\`json
{
  "server": "${TAILSCALE_IP}",
  "server_port": ${PORT},
  "password": "${PASSWORD}",
  "method": "${METHOD}",
  "mode": "tcp_and_udp",
  "fast_open": false
}
\`\`\`

服务只应监听 Tailscale 地址，不要监听公网地址或做端口映射。

## 后续维护

- 查看服务状态：\`sudo systemctl status shadowsocks-libev-server@config\`
- 启动服务：\`sudo systemctl start shadowsocks-libev-server@config\`
- 停止服务：\`sudo systemctl stop shadowsocks-libev-server@config\`
- 重启服务：\`sudo systemctl restart shadowsocks-libev-server@config\`
- 设置开机启动：\`sudo systemctl enable shadowsocks-libev-server@config\`
- 取消开机启动：\`sudo systemctl disable shadowsocks-libev-server@config\`
- 查看实时日志：\`sudo journalctl -u shadowsocks-libev-server@config -f\`
- 查看监听端口：\`sudo ss -lntup | grep ${PORT}\`
- 查看日志：\`sudo journalctl -u shadowsocks-libev-server@config -e\`
- 修改端口或密码后，必须同步更新服务配置，并重新生成节点链接和订阅内容。
- 密码或订阅内容泄露后，应立即生成新密码、重启服务，并重新导入 v2rayN。
- 原配置备份在 \`${BACKUP_FILE:-无}\`；恢复前先停止服务，再执行 \`sudo cp -a <备份文件> ${CONFIG_FILE}\`。
- 升级软件包：\`sudo apt-get update && sudo apt-get install --only-upgrade shadowsocks-libev\`
- 卸载服务：\`sudo systemctl disable --now shadowsocks-libev-server@config && sudo apt-get remove shadowsocks-libev\`
- 完全清理本脚本创建的 systemd 配置：\`sudo rm -rf ${OVERRIDE_DIR} && sudo systemctl daemon-reload\`
- 如果确定不再使用，可删除专用用户：\`sudo userdel ${SERVICE_USER} && sudo groupdel ${SERVICE_USER}\`
- 保持 Tailscale ACL 只允许必要的设备访问该节点；不要把订阅文件发布到公网。

## v2rayN 路由建议

将以下目标设置为代理：

- \`10.10.4.0/22\`
- 公司内部域名（例如 \`git.lightwheel.ai\`）

将以下目标设置为直连：

- \`100.64.0.0/10\`
- Tailscale 控制面板和 Tailscale 节点通信地址
EOF

chmod 600 "${OUTPUT_DIR}/ss-node.txt" "${OUTPUT_DIR}/ss-subscription.txt" "${OUTPUT_DIR}/ss-subscription.md"

echo "已生成 Shadowsocks 节点与订阅文件："
echo "  节点链接：${OUTPUT_DIR}/ss-node.txt"
echo "  订阅内容：${OUTPUT_DIR}/ss-subscription.txt"
echo "  维护文档：${OUTPUT_DIR}/ss-subscription.md"
