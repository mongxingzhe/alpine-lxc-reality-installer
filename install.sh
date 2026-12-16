#!/bin/sh
# Alpine LXC NAT VPS: sing-box VLESS + Reality + Vision
set -eu
VERSION="1.14.9"
ARCHIVE_SHA256="c2fb424dcdea87e0e17df60dfc87d42bed3e729c8b5ef01d3343c26ac3509f71"
BINARY_SHA256="2e5c5c5084e301806508deca3c9b81b32f08a7d0f0b4f29f4a3e58fe83ba4eee"
BINARY_SIZE="93037392"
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
# The interactive front-end collects inputs, then detaches the actual install
# so a dropped SSH session does not terminate the installation.
if [ "${1:-}" = "--worker" ]; then
  shift
  [ "$#" -eq 2 ] || fail "后台参数错误。"
  PUBLIC_IP="$1"
  REALITY_SNI="$2"
else
  say "=== Alpine LXC VLESS Reality + Vision 安装器 ==="
  say "请输入公网 IPv4:"
  read -r PUBLIC_IP
  [ -n "$PUBLIC_IP" ] || fail "公网 IP 不能为空。"
  printf '%s' "$PUBLIC_IP" | grep -Eq '^[0-9]{1,3}(\.[0-9]{1,3}){3}apk add --no-cache ca-certificates curl tar openssl iproute2
update-ca-certificates >/dev/null 2>&1 || true

say "后台安装日志：/var/log/alpine-reality-install.log"
if [ -r /sys/fs/cgroup/memory.max ]; then
  say "容器内存当前值：$(cat /sys/fs/cgroup/memory.current 2>/dev/null || echo unknown)"
  say "容器内存上限：$(cat /sys/fs/cgroup/memory.max 2>/dev/null || echo unknown)"
  say "提示：低内存 LXC 运行官方二进制时仍可能触及内存上限，请勿同时启动其他大型任务。"
fi

# Enable BBR when the host kernel exposes it; configure FQ on the container's
# first non-loopback interface. LXC providers may restrict either operation.
say "配置 TCP BBR + FQ..."
if [ -r /proc/sys/net/ipv4/tcp_available_congestion_control ] && \
   grep -qw bbr /proc/sys/net/ipv4/tcp_available_congestion_control; then
  if sysctl -w net.ipv4.tcp_congestion_control=bbr >/dev/null 2>&1; then
    touch /etc/sysctl.conf
    if ! grep -Eq '^[[:space:]]*net\.ipv4\.tcp_congestion_control[[:space:]]*=' /etc/sysctl.conf; then
      printf '%s\n' 'net.ipv4.tcp_congestion_control=bbr' >> /etc/sysctl.conf
    else
      sed -i 's/^[[:space:]]*net\.ipv4\.tcp_congestion_control[[:space:]]*=.*/net.ipv4.tcp_congestion_control=bbr/' /etc/sysctl.conf
    fi
    say "BBR 已启用并写入 /etc/sysctl.conf。"
  else
    say "警告：内核支持 BBR，但当前容器无权启用；跳过 BBR。"
  fi
else
  say "警告：当前内核未提供 BBR；跳过 BBR，不安装或替换内核。"
fi

mkdir -p /etc/local.d
if [ -f /etc/local.d/fq.start ]; then
  cp -p /etc/local.d/fq.start "/etc/local.d/fq.start.bak.$(date +%Y%m%d%H%M%S)"
fi
cat > /etc/local.d/fq.start <<'FQEOF'
#!/bin/sh
# Apply FQ to the first non-loopback interface after networking is up.
n=0
while [ "$n" -lt 10 ]; do
    IFACE="$(ip -o link show 2>/dev/null | awk -F': ' '$2 !~ /^lo/ {sub(/@.*/, "", $2); print $2; exit}')"
    if [ -n "$IFACE" ] && tc qdisc replace dev "$IFACE" root fq; then
        exit 0
    fi
    n=$((n + 1))
    sleep 1
done
exit 0
FQEOF
chmod +x /etc/local.d/fq.start
rc-update add local default >/dev/null 2>&1 || true
if /etc/local.d/fq.start; then
  IFACE="$(ip -o link show 2>/dev/null | awk -F': ' '$2 !~ /^lo/ {sub(/@.*/, "", $2); print $2; exit}')"
  if [ -n "$IFACE" ] && tc qdisc show dev "$IFACE" 2>/dev/null | grep -q 'qdisc fq'; then
    say "FQ 已应用到 $IFACE，并配置为开机重试应用。"
  else
    say "警告：当前无法确认 FQ 生效；已保留开机重试脚本。"
  fi
else
  say "警告：当前无法应用 FQ；已保留开机重试脚本。"
fi
TMP_DIR="$(mktemp -d)"
cleanup() { rm -rf "$TMP_DIR"; }
trap cleanup EXIT INT TERM
say "下载 sing-box ${VERSION} musl..."
curl -fL --retry 3 --retry-all-errors --connect-timeout 15 --max-time 600 \
  -o "$TMP_DIR/sing-box.tar.gz.part" "$DOWNLOAD_URL" || fail "下载失败；原有 sing-box 未修改。"
mv "$TMP_DIR/sing-box.tar.gz.part" "$TMP_DIR/sing-box.tar.gz"
printf '%s  %s\n' "$ARCHIVE_SHA256" "$TMP_DIR/sing-box.tar.gz" | sha256sum -c - >/dev/null || fail "官方压缩包 SHA256 不匹配；拒绝安装。"
tar -tzf "$TMP_DIR/sing-box.tar.gz" >/dev/null || fail "压缩包结构损坏。"
tar -xzf "$TMP_DIR/sing-box.tar.gz" -C "$TMP_DIR" || fail "解压失败。"
BIN="$TMP_DIR/sing-box-${VERSION}-linux-amd64-musl/sing-box"
[ -f "$BIN" ] || fail "压缩包中没有预期路径的 sing-box。"
ACTUAL_SIZE="$(wc -c < "$BIN" | tr -d ' ')"
[ "$ACTUAL_SIZE" = "$BINARY_SIZE" ] || fail "二进制大小异常：$ACTUAL_SIZE；拒绝安装。"
printf '%s  %s\n' "$BINARY_SHA256" "$BIN" | sha256sum -c - >/dev/null || fail "官方二进制 SHA256 不匹配；拒绝安装。"
chmod 0755 "$BIN"

# Run the staged binary before touching the installed copy. If it crashes or
# cannot run in this container, the existing binary remains untouched.
say "验证临时二进制（尚未替换现有文件）..."
"$BIN" version || fail "临时二进制无法正常运行；原有 sing-box 未修改。"

mkdir -p /usr/local/bin
if [ -f /usr/local/bin/sing-box ]; then
  cp -p /usr/local/bin/sing-box "/usr/local/bin/sing-box.bak.$(date +%Y%m%d%H%M%S)" || fail "旧二进制备份失败；拒绝替换。"
fi
install -m 0755 "$BIN" /usr/local/bin/sing-box.new || fail "安装到临时目标失败。"
mv -f /usr/local/bin/sing-box.new /usr/local/bin/sing-box || fail "原子替换失败。"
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
 || fail "IPv4 格式不正确。"
  say "请输入 Reality SNI（留空默认 deb.debian.org；请以服务商白名单为准）:"
  read -r REALITY_SNI
  REALITY_SNI="${REALITY_SNI:-deb.debian.org}"
  printf '%s' "$REALITY_SNI" | grep -Eq '^[A-Za-z0-9.-]+apk add --no-cache ca-certificates curl tar openssl iproute2
update-ca-certificates >/dev/null 2>&1 || true

# Enable BBR when the host kernel exposes it; configure FQ on the container's
# first non-loopback interface. LXC providers may restrict either operation.
say "配置 TCP BBR + FQ..."
if [ -r /proc/sys/net/ipv4/tcp_available_congestion_control ] && \
   grep -qw bbr /proc/sys/net/ipv4/tcp_available_congestion_control; then
  if sysctl -w net.ipv4.tcp_congestion_control=bbr >/dev/null 2>&1; then
    touch /etc/sysctl.conf
    if ! grep -Eq '^[[:space:]]*net\.ipv4\.tcp_congestion_control[[:space:]]*=' /etc/sysctl.conf; then
      printf '%s\n' 'net.ipv4.tcp_congestion_control=bbr' >> /etc/sysctl.conf
    else
      sed -i 's/^[[:space:]]*net\.ipv4\.tcp_congestion_control[[:space:]]*=.*/net.ipv4.tcp_congestion_control=bbr/' /etc/sysctl.conf
    fi
    say "BBR 已启用并写入 /etc/sysctl.conf。"
  else
    say "警告：内核支持 BBR，但当前容器无权启用；跳过 BBR。"
  fi
else
  say "警告：当前内核未提供 BBR；跳过 BBR，不安装或替换内核。"
fi

mkdir -p /etc/local.d
if [ -f /etc/local.d/fq.start ]; then
  cp -p /etc/local.d/fq.start "/etc/local.d/fq.start.bak.$(date +%Y%m%d%H%M%S)"
fi
cat > /etc/local.d/fq.start <<'FQEOF'
#!/bin/sh
# Apply FQ to the first non-loopback interface after networking is up.
n=0
while [ "$n" -lt 10 ]; do
    IFACE="$(ip -o link show 2>/dev/null | awk -F': ' '$2 !~ /^lo/ {sub(/@.*/, "", $2); print $2; exit}')"
    if [ -n "$IFACE" ] && tc qdisc replace dev "$IFACE" root fq; then
        exit 0
    fi
    n=$((n + 1))
    sleep 1
done
exit 0
FQEOF
chmod +x /etc/local.d/fq.start
rc-update add local default >/dev/null 2>&1 || true
if /etc/local.d/fq.start; then
  IFACE="$(ip -o link show 2>/dev/null | awk -F': ' '$2 !~ /^lo/ {sub(/@.*/, "", $2); print $2; exit}')"
  if [ -n "$IFACE" ] && tc qdisc show dev "$IFACE" 2>/dev/null | grep -q 'qdisc fq'; then
    say "FQ 已应用到 $IFACE，并配置为开机重试应用。"
  else
    say "警告：当前无法确认 FQ 生效；已保留开机重试脚本。"
  fi
else
  say "警告：当前无法应用 FQ；已保留开机重试脚本。"
fi
TMP_DIR="$(mktemp -d)"
cleanup() { rm -rf "$TMP_DIR"; }
trap cleanup EXIT INT TERM
say "下载 sing-box ${VERSION} musl..."
curl -fL --retry 3 --retry-all-errors --connect-timeout 15 --max-time 600 \
  -o "$TMP_DIR/sing-box.tar.gz.part" "$DOWNLOAD_URL" || fail "下载失败；原有 sing-box 未修改。"
mv "$TMP_DIR/sing-box.tar.gz.part" "$TMP_DIR/sing-box.tar.gz"
printf '%s  %s\n' "$ARCHIVE_SHA256" "$TMP_DIR/sing-box.tar.gz" | sha256sum -c - >/dev/null || fail "官方压缩包 SHA256 不匹配；拒绝安装。"
tar -tzf "$TMP_DIR/sing-box.tar.gz" >/dev/null || fail "压缩包结构损坏。"
tar -xzf "$TMP_DIR/sing-box.tar.gz" -C "$TMP_DIR" || fail "解压失败。"
BIN="$TMP_DIR/sing-box-${VERSION}-linux-amd64-musl/sing-box"
[ -f "$BIN" ] || fail "压缩包中没有预期路径的 sing-box。"
ACTUAL_SIZE="$(wc -c < "$BIN" | tr -d ' ')"
[ "$ACTUAL_SIZE" = "$BINARY_SIZE" ] || fail "二进制大小异常：$ACTUAL_SIZE；拒绝安装。"
printf '%s  %s\n' "$BINARY_SHA256" "$BIN" | sha256sum -c - >/dev/null || fail "官方二进制 SHA256 不匹配；拒绝安装。"
chmod 0755 "$BIN"

# Run the staged binary before touching the installed copy. If it crashes or
# cannot run in this container, the existing binary remains untouched.
say "验证临时二进制（尚未替换现有文件）..."
"$BIN" version || fail "临时二进制无法正常运行；原有 sing-box 未修改。"

mkdir -p /usr/local/bin
if [ -f /usr/local/bin/sing-box ]; then
  cp -p /usr/local/bin/sing-box "/usr/local/bin/sing-box.bak.$(date +%Y%m%d%H%M%S)" || fail "旧二进制备份失败；拒绝替换。"
fi
install -m 0755 "$BIN" /usr/local/bin/sing-box.new || fail "安装到临时目标失败。"
mv -f /usr/local/bin/sing-box.new /usr/local/bin/sing-box || fail "原子替换失败。"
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
 || fail "SNI 格式不正确。"
  say "公网入口: ${PUBLIC_IP}:${PUBLIC_PORT}"
  say "内部监听: TCP ${INTERNAL_PORT}"
  say "Reality SNI: ${REALITY_SNI}"
  printf "确认安装？(y/N): "
  read -r CONFIRM
  case "$CONFIRM" in y|Y|yes|YES) ;; *) say "已取消。"; exit 0 ;; esac
  mkdir -p /var/log
  nohup /bin/sh "$0" --worker "$PUBLIC_IP" "$REALITY_SNI" \
    >/var/log/alpine-reality-install.log 2>&1 </dev/null &
  say "安装已转入后台运行。"
  say "查看进度：tail -f /var/log/alpine-reality-install.log"
  exit 0
fi
printf '%s' "$PUBLIC_IP" | grep -Eq '^[0-9]{1,3}(\.[0-9]{1,3}){3}apk add --no-cache ca-certificates curl tar openssl iproute2
update-ca-certificates >/dev/null 2>&1 || true

# Enable BBR when the host kernel exposes it; configure FQ on the container's
# first non-loopback interface. LXC providers may restrict either operation.
say "配置 TCP BBR + FQ..."
if [ -r /proc/sys/net/ipv4/tcp_available_congestion_control ] && \
   grep -qw bbr /proc/sys/net/ipv4/tcp_available_congestion_control; then
  if sysctl -w net.ipv4.tcp_congestion_control=bbr >/dev/null 2>&1; then
    touch /etc/sysctl.conf
    if ! grep -Eq '^[[:space:]]*net\.ipv4\.tcp_congestion_control[[:space:]]*=' /etc/sysctl.conf; then
      printf '%s\n' 'net.ipv4.tcp_congestion_control=bbr' >> /etc/sysctl.conf
    else
      sed -i 's/^[[:space:]]*net\.ipv4\.tcp_congestion_control[[:space:]]*=.*/net.ipv4.tcp_congestion_control=bbr/' /etc/sysctl.conf
    fi
    say "BBR 已启用并写入 /etc/sysctl.conf。"
  else
    say "警告：内核支持 BBR，但当前容器无权启用；跳过 BBR。"
  fi
else
  say "警告：当前内核未提供 BBR；跳过 BBR，不安装或替换内核。"
fi

mkdir -p /etc/local.d
if [ -f /etc/local.d/fq.start ]; then
  cp -p /etc/local.d/fq.start "/etc/local.d/fq.start.bak.$(date +%Y%m%d%H%M%S)"
fi
cat > /etc/local.d/fq.start <<'FQEOF'
#!/bin/sh
# Apply FQ to the first non-loopback interface after networking is up.
n=0
while [ "$n" -lt 10 ]; do
    IFACE="$(ip -o link show 2>/dev/null | awk -F': ' '$2 !~ /^lo/ {sub(/@.*/, "", $2); print $2; exit}')"
    if [ -n "$IFACE" ] && tc qdisc replace dev "$IFACE" root fq; then
        exit 0
    fi
    n=$((n + 1))
    sleep 1
done
exit 0
FQEOF
chmod +x /etc/local.d/fq.start
rc-update add local default >/dev/null 2>&1 || true
if /etc/local.d/fq.start; then
  IFACE="$(ip -o link show 2>/dev/null | awk -F': ' '$2 !~ /^lo/ {sub(/@.*/, "", $2); print $2; exit}')"
  if [ -n "$IFACE" ] && tc qdisc show dev "$IFACE" 2>/dev/null | grep -q 'qdisc fq'; then
    say "FQ 已应用到 $IFACE，并配置为开机重试应用。"
  else
    say "警告：当前无法确认 FQ 生效；已保留开机重试脚本。"
  fi
else
  say "警告：当前无法应用 FQ；已保留开机重试脚本。"
fi
TMP_DIR="$(mktemp -d)"
cleanup() { rm -rf "$TMP_DIR"; }
trap cleanup EXIT INT TERM
say "下载 sing-box ${VERSION} musl..."
curl -fL --retry 3 --retry-all-errors --connect-timeout 15 --max-time 600 \
  -o "$TMP_DIR/sing-box.tar.gz.part" "$DOWNLOAD_URL" || fail "下载失败；原有 sing-box 未修改。"
mv "$TMP_DIR/sing-box.tar.gz.part" "$TMP_DIR/sing-box.tar.gz"
printf '%s  %s\n' "$ARCHIVE_SHA256" "$TMP_DIR/sing-box.tar.gz" | sha256sum -c - >/dev/null || fail "官方压缩包 SHA256 不匹配；拒绝安装。"
tar -tzf "$TMP_DIR/sing-box.tar.gz" >/dev/null || fail "压缩包结构损坏。"
tar -xzf "$TMP_DIR/sing-box.tar.gz" -C "$TMP_DIR" || fail "解压失败。"
BIN="$TMP_DIR/sing-box-${VERSION}-linux-amd64-musl/sing-box"
[ -f "$BIN" ] || fail "压缩包中没有预期路径的 sing-box。"
ACTUAL_SIZE="$(wc -c < "$BIN" | tr -d ' ')"
[ "$ACTUAL_SIZE" = "$BINARY_SIZE" ] || fail "二进制大小异常：$ACTUAL_SIZE；拒绝安装。"
printf '%s  %s\n' "$BINARY_SHA256" "$BIN" | sha256sum -c - >/dev/null || fail "官方二进制 SHA256 不匹配；拒绝安装。"
chmod 0755 "$BIN"

# Run the staged binary before touching the installed copy. If it crashes or
# cannot run in this container, the existing binary remains untouched.
say "验证临时二进制（尚未替换现有文件）..."
"$BIN" version || fail "临时二进制无法正常运行；原有 sing-box 未修改。"

mkdir -p /usr/local/bin
if [ -f /usr/local/bin/sing-box ]; then
  cp -p /usr/local/bin/sing-box "/usr/local/bin/sing-box.bak.$(date +%Y%m%d%H%M%S)" || fail "旧二进制备份失败；拒绝替换。"
fi
install -m 0755 "$BIN" /usr/local/bin/sing-box.new || fail "安装到临时目标失败。"
mv -f /usr/local/bin/sing-box.new /usr/local/bin/sing-box || fail "原子替换失败。"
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
 || fail "IPv4 格式不正确。"
[ -n "$REALITY_SNI" ] || fail "SNI 不能为空。"
printf '%s' "$REALITY_SNI" | grep -Eq '^[A-Za-z0-9.-]+apk add --no-cache ca-certificates curl tar openssl iproute2
update-ca-certificates >/dev/null 2>&1 || true

# Enable BBR when the host kernel exposes it; configure FQ on the container's
# first non-loopback interface. LXC providers may restrict either operation.
say "配置 TCP BBR + FQ..."
if [ -r /proc/sys/net/ipv4/tcp_available_congestion_control ] && \
   grep -qw bbr /proc/sys/net/ipv4/tcp_available_congestion_control; then
  if sysctl -w net.ipv4.tcp_congestion_control=bbr >/dev/null 2>&1; then
    touch /etc/sysctl.conf
    if ! grep -Eq '^[[:space:]]*net\.ipv4\.tcp_congestion_control[[:space:]]*=' /etc/sysctl.conf; then
      printf '%s\n' 'net.ipv4.tcp_congestion_control=bbr' >> /etc/sysctl.conf
    else
      sed -i 's/^[[:space:]]*net\.ipv4\.tcp_congestion_control[[:space:]]*=.*/net.ipv4.tcp_congestion_control=bbr/' /etc/sysctl.conf
    fi
    say "BBR 已启用并写入 /etc/sysctl.conf。"
  else
    say "警告：内核支持 BBR，但当前容器无权启用；跳过 BBR。"
  fi
else
  say "警告：当前内核未提供 BBR；跳过 BBR，不安装或替换内核。"
fi

mkdir -p /etc/local.d
if [ -f /etc/local.d/fq.start ]; then
  cp -p /etc/local.d/fq.start "/etc/local.d/fq.start.bak.$(date +%Y%m%d%H%M%S)"
fi
cat > /etc/local.d/fq.start <<'FQEOF'
#!/bin/sh
# Apply FQ to the first non-loopback interface after networking is up.
n=0
while [ "$n" -lt 10 ]; do
    IFACE="$(ip -o link show 2>/dev/null | awk -F': ' '$2 !~ /^lo/ {sub(/@.*/, "", $2); print $2; exit}')"
    if [ -n "$IFACE" ] && tc qdisc replace dev "$IFACE" root fq; then
        exit 0
    fi
    n=$((n + 1))
    sleep 1
done
exit 0
FQEOF
chmod +x /etc/local.d/fq.start
rc-update add local default >/dev/null 2>&1 || true
if /etc/local.d/fq.start; then
  IFACE="$(ip -o link show 2>/dev/null | awk -F': ' '$2 !~ /^lo/ {sub(/@.*/, "", $2); print $2; exit}')"
  if [ -n "$IFACE" ] && tc qdisc show dev "$IFACE" 2>/dev/null | grep -q 'qdisc fq'; then
    say "FQ 已应用到 $IFACE，并配置为开机重试应用。"
  else
    say "警告：当前无法确认 FQ 生效；已保留开机重试脚本。"
  fi
else
  say "警告：当前无法应用 FQ；已保留开机重试脚本。"
fi
TMP_DIR="$(mktemp -d)"
cleanup() { rm -rf "$TMP_DIR"; }
trap cleanup EXIT INT TERM
say "下载 sing-box ${VERSION} musl..."
curl -fL --retry 3 --retry-all-errors --connect-timeout 15 --max-time 600 \
  -o "$TMP_DIR/sing-box.tar.gz.part" "$DOWNLOAD_URL" || fail "下载失败；原有 sing-box 未修改。"
mv "$TMP_DIR/sing-box.tar.gz.part" "$TMP_DIR/sing-box.tar.gz"
printf '%s  %s\n' "$ARCHIVE_SHA256" "$TMP_DIR/sing-box.tar.gz" | sha256sum -c - >/dev/null || fail "官方压缩包 SHA256 不匹配；拒绝安装。"
tar -tzf "$TMP_DIR/sing-box.tar.gz" >/dev/null || fail "压缩包结构损坏。"
tar -xzf "$TMP_DIR/sing-box.tar.gz" -C "$TMP_DIR" || fail "解压失败。"
BIN="$TMP_DIR/sing-box-${VERSION}-linux-amd64-musl/sing-box"
[ -f "$BIN" ] || fail "压缩包中没有预期路径的 sing-box。"
ACTUAL_SIZE="$(wc -c < "$BIN" | tr -d ' ')"
[ "$ACTUAL_SIZE" = "$BINARY_SIZE" ] || fail "二进制大小异常：$ACTUAL_SIZE；拒绝安装。"
printf '%s  %s\n' "$BINARY_SHA256" "$BIN" | sha256sum -c - >/dev/null || fail "官方二进制 SHA256 不匹配；拒绝安装。"
chmod 0755 "$BIN"

# Run the staged binary before touching the installed copy. If it crashes or
# cannot run in this container, the existing binary remains untouched.
say "验证临时二进制（尚未替换现有文件）..."
"$BIN" version || fail "临时二进制无法正常运行；原有 sing-box 未修改。"

mkdir -p /usr/local/bin
if [ -f /usr/local/bin/sing-box ]; then
  cp -p /usr/local/bin/sing-box "/usr/local/bin/sing-box.bak.$(date +%Y%m%d%H%M%S)" || fail "旧二进制备份失败；拒绝替换。"
fi
install -m 0755 "$BIN" /usr/local/bin/sing-box.new || fail "安装到临时目标失败。"
mv -f /usr/local/bin/sing-box.new /usr/local/bin/sing-box || fail "原子替换失败。"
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
 || fail "SNI 格式不正确。"
apk add --no-cache ca-certificates curl tar openssl iproute2
update-ca-certificates >/dev/null 2>&1 || true

# Enable BBR when the host kernel exposes it; configure FQ on the container's
# first non-loopback interface. LXC providers may restrict either operation.
say "配置 TCP BBR + FQ..."
if [ -r /proc/sys/net/ipv4/tcp_available_congestion_control ] && \
   grep -qw bbr /proc/sys/net/ipv4/tcp_available_congestion_control; then
  if sysctl -w net.ipv4.tcp_congestion_control=bbr >/dev/null 2>&1; then
    touch /etc/sysctl.conf
    if ! grep -Eq '^[[:space:]]*net\.ipv4\.tcp_congestion_control[[:space:]]*=' /etc/sysctl.conf; then
      printf '%s\n' 'net.ipv4.tcp_congestion_control=bbr' >> /etc/sysctl.conf
    else
      sed -i 's/^[[:space:]]*net\.ipv4\.tcp_congestion_control[[:space:]]*=.*/net.ipv4.tcp_congestion_control=bbr/' /etc/sysctl.conf
    fi
    say "BBR 已启用并写入 /etc/sysctl.conf。"
  else
    say "警告：内核支持 BBR，但当前容器无权启用；跳过 BBR。"
  fi
else
  say "警告：当前内核未提供 BBR；跳过 BBR，不安装或替换内核。"
fi

mkdir -p /etc/local.d
if [ -f /etc/local.d/fq.start ]; then
  cp -p /etc/local.d/fq.start "/etc/local.d/fq.start.bak.$(date +%Y%m%d%H%M%S)"
fi
cat > /etc/local.d/fq.start <<'FQEOF'
#!/bin/sh
# Apply FQ to the first non-loopback interface after networking is up.
n=0
while [ "$n" -lt 10 ]; do
    IFACE="$(ip -o link show 2>/dev/null | awk -F': ' '$2 !~ /^lo/ {sub(/@.*/, "", $2); print $2; exit}')"
    if [ -n "$IFACE" ] && tc qdisc replace dev "$IFACE" root fq; then
        exit 0
    fi
    n=$((n + 1))
    sleep 1
done
exit 0
FQEOF
chmod +x /etc/local.d/fq.start
rc-update add local default >/dev/null 2>&1 || true
if /etc/local.d/fq.start; then
  IFACE="$(ip -o link show 2>/dev/null | awk -F': ' '$2 !~ /^lo/ {sub(/@.*/, "", $2); print $2; exit}')"
  if [ -n "$IFACE" ] && tc qdisc show dev "$IFACE" 2>/dev/null | grep -q 'qdisc fq'; then
    say "FQ 已应用到 $IFACE，并配置为开机重试应用。"
  else
    say "警告：当前无法确认 FQ 生效；已保留开机重试脚本。"
  fi
else
  say "警告：当前无法应用 FQ；已保留开机重试脚本。"
fi
TMP_DIR="$(mktemp -d)"
cleanup() { rm -rf "$TMP_DIR"; }
trap cleanup EXIT INT TERM
say "下载 sing-box ${VERSION} musl..."
curl -fL --retry 3 --retry-all-errors --connect-timeout 15 --max-time 600 \
  -o "$TMP_DIR/sing-box.tar.gz.part" "$DOWNLOAD_URL" || fail "下载失败；原有 sing-box 未修改。"
mv "$TMP_DIR/sing-box.tar.gz.part" "$TMP_DIR/sing-box.tar.gz"
printf '%s  %s\n' "$ARCHIVE_SHA256" "$TMP_DIR/sing-box.tar.gz" | sha256sum -c - >/dev/null || fail "官方压缩包 SHA256 不匹配；拒绝安装。"
tar -tzf "$TMP_DIR/sing-box.tar.gz" >/dev/null || fail "压缩包结构损坏。"
tar -xzf "$TMP_DIR/sing-box.tar.gz" -C "$TMP_DIR" || fail "解压失败。"
BIN="$TMP_DIR/sing-box-${VERSION}-linux-amd64-musl/sing-box"
[ -f "$BIN" ] || fail "压缩包中没有预期路径的 sing-box。"
ACTUAL_SIZE="$(wc -c < "$BIN" | tr -d ' ')"
[ "$ACTUAL_SIZE" = "$BINARY_SIZE" ] || fail "二进制大小异常：$ACTUAL_SIZE；拒绝安装。"
printf '%s  %s\n' "$BINARY_SHA256" "$BIN" | sha256sum -c - >/dev/null || fail "官方二进制 SHA256 不匹配；拒绝安装。"
chmod 0755 "$BIN"

# Run the staged binary before touching the installed copy. If it crashes or
# cannot run in this container, the existing binary remains untouched.
say "验证临时二进制（尚未替换现有文件）..."
"$BIN" version || fail "临时二进制无法正常运行；原有 sing-box 未修改。"

mkdir -p /usr/local/bin
if [ -f /usr/local/bin/sing-box ]; then
  cp -p /usr/local/bin/sing-box "/usr/local/bin/sing-box.bak.$(date +%Y%m%d%H%M%S)" || fail "旧二进制备份失败；拒绝替换。"
fi
install -m 0755 "$BIN" /usr/local/bin/sing-box.new || fail "安装到临时目标失败。"
mv -f /usr/local/bin/sing-box.new /usr/local/bin/sing-box || fail "原子替换失败。"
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
