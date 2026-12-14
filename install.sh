#!/bin/sh
# Alpine LXC NAT VPS: sing-box VLESS + Reality + Vision
set -eu
VERSION="1.14.9"
ARCHIVE="sing-box-${VERSION}-linux-amd64-musl.tar.gz"
DOWNLOAD_URL="https://github.com/SagerNet/sing-box/releases/download/v${VERSION}/${ARCHIVE}"
# Default NAT mapping: public TCP 38889 -> internal TCP 23456.
INTERNAL_PORT="23456"
PUBLIC_PORT="38889"
say() { printf '%s\n' "$*"; }
fail() { say "ERROR: $*" >&2; exit 1; }
[ "$(id -u)" -eq 0 ] || fail "请使用 root 运行。"
[ -f /etc/alpine-release ] || fail "仅支持 Alpine Linux。"
[ "$(uname -m)" = "x86_64" ] || fail "仅支持 x86_64。"
command -v rc-service >/dev/null 2>&1 || fail "未检测到 OpenRC。"
say "=== Alpine LXC VLESS Reality + Vision 安装器 ==="
say "请输入公网 IPv4:"
read -r PUBLIC_IP
[ -n "$PUBLIC_IP" ] || fail "公网 IP 不能为空。"
printf '%s' "$PUBLIC_IP" | grep -Eq '^[0-9]{1,3}(\.[0-9]{1,3}){3}$' || fail "IPv4 格式不正确。"
say "请输入 Reality SNI（例如 deb.debian.org）:"
read -r REALITY_SNI
[ -n "$REALITY_SNI" ] || fail "SNI 不能为空。"
printf '%s' "$REALITY_SNI" | grep -Eq '^[A-Za-z0-9.-]+$' || fail "SNI 格式不正确。"
say "公网入口: ${PUBLIC_IP}:${PUBLIC_PORT}"
say "内部监听: TCP ${INTERNAL_PORT}"
say "Reality SNI: ${REALITY_SNI}"
printf "确认安装？(y/N): "
read -r CONFIRM
case "$CONFIRM" in y|Y|yes|YES) ;; *) say "已取消。"; exit 0 ;; esac
apk add --no-cache ca-certificates curl tar openssl
update-ca-certificates >/dev/null 2>&1 || true
TMP_DIR="$(mktemp -d)"
cleanup() { rm -rf "$TMP_DIR"; }
trap cleanup EXIT INT TERM
say "下载 sing-box ${VERSION} musl..."
curl -fL --retry 3 --connect-timeout 15 -o "$TMP_DIR/sing-box.tar.gz" "$DOWNLOAD_URL"
tar -tzf "$TMP_DIR/sing-box.tar.gz" >/dev/null || fail "压缩包校验失败。"
tar -xzf "$TMP_DIR/sing-box.tar.gz" -C "$TMP_DIR"
BIN="$(find "$TMP_DIR" -type f -name sing-box | head -n 1)"
[ -n "$BIN" ] || fail "压缩包中没有 sing-box。"
install -m 0755 "$BIN" /usr/local/bin/sing-box
/usr/local/bin/sing-box version
mkdir -p /etc/sing-box /var/lib/sing-box
if [ -f /etc/sing-box/config.json ]; then
  cp -p /etc/sing-box/config.json "/etc/sing-box/config.json.bak.$(date +%Y%m%d%H%M%S)"
fi
say "生成 UUID 和 Reality 密钥..."
UUID="$(/usr/local/bin/sing-box generate uuid)"
KEYPAIR="$(/usr/local/bin/sing-box generate reality-keypair)"
PRIVATE_KEY="$(printf '%s\n' "$KEYPAIR" | awk -F': ' '/PrivateKey/ {print $2; exit}')"
PUBLIC_KEY="$(printf '%s\n' "$KEYPAIR" | awk -F': ' '/PublicKey/ {print $2; exit}')"
SHORT_ID="$(openssl rand -hex 8)"
[ -n "$UUID" ] && [ -n "$PRIVATE_KEY" ] && [ -n "$PUBLIC_KEY" ] || fail "密钥生成失败。"
cat > /etc/sing-box/config.json <<EOF
{
  "log": {"level": "warn", "timestamp": true},
  "inbounds": [{
    "type": "vless",
    "tag": "vless-reality-in",
    "listen": "0.0.0.0",
    "listen_port": ${INTERNAL_PORT},
    "users": [{"uuid": "${UUID}", "flow": "xtls-rprx-vision"}],
    "tls": {
      "enabled": true,
      "server_name": "${REALITY_SNI}",
      "reality": {
        "enabled": true,
        "handshake": {"server": "${REALITY_SNI}", "server_port": 443},
        "private_key": "${PRIVATE_KEY}",
        "short_id": ["${SHORT_ID}"]
      }
    }
  }],
  "outbounds": [{"type": "direct", "tag": "direct"}]
}
EOF
chmod 600 /etc/sing-box/config.json
cat > /etc/init.d/sing-box <<'EOF'
#!/sbin/openrc-run
name="sing-box"
description="sing-box VLESS Reality service"
command="/usr/local/bin/sing-box"
command_args="run -D /var/lib/sing-box -C /etc/sing-box"
command_background=true
pidfile="/run/${RC_SVCNAME}.pid"
output_log="/var/log/sing-box.log"
error_log="/var/log/sing-box.err"
depend() {
    need net
    after firewall
}
start_pre() {
    /usr/local/bin/sing-box check -D /var/lib/sing-box -C /etc/sing-box
}
EOF
chmod +x /etc/init.d/sing-box
/usr/local/bin/sing-box check -D /var/lib/sing-box -C /etc/sing-box || fail "配置检查失败。"
rc-update add sing-box default
if rc-service sing-box status >/dev/null 2>&1; then
  rc-service sing-box restart
else
  rc-service sing-box start
fi
sleep 1
rc-service sing-box status >/dev/null 2>&1 || fail "服务启动失败，请检查 /var/log/sing-box.err"
URI="vless://${UUID}@${PUBLIC_IP}:${PUBLIC_PORT}?encryption=none&flow=xtls-rprx-vision&security=reality&sni=${REALITY_SNI}&fp=firefox&pbk=${PUBLIC_KEY}&sid=${SHORT_ID}&type=tcp#Alpine-Reality"
cat > /root/vless-reality-client.txt <<EOF
Server: ${PUBLIC_IP}
Public port: ${PUBLIC_PORT}
Internal port: ${INTERNAL_PORT}
SNI: ${REALITY_SNI}
UUID: ${UUID}
PublicKey: ${PUBLIC_KEY}
ShortID: ${SHORT_ID}
Client URI:
${URI}
EOF
chmod 600 /root/vless-reality-client.txt
say ""
say "===== 安装完成 ====="
rc-service sing-box status
say "客户端链接已保存到 /root/vless-reality-client.txt"
say "确认 NAT 映射：公网 TCP ${PUBLIC_PORT} -> 内部 TCP ${INTERNAL_PORT}"
say "Reality 私钥仅保存在 /etc/sing-box/config.json。"
