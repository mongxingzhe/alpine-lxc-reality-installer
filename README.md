# Alpine LXC Reality Installer

独立的 Alpine Linux x86_64（OpenRC / LXC NAT VPS）一键安装器，部署 sing-box VLESS + Reality + Vision。本仓库与旧的 alpine-warp-toolkit 分开维护，不包含 WARP 或 Hysteria2。

## 功能

- 安装 sing-box 1.14.9 Linux amd64 musl 版本（固定官方压缩包与二进制 SHA256）
- 下载到临时文件，校验压缩包哈希、二进制大小和二进制哈希
- 在替换旧文件前先测试临时二进制；测试失败时不会覆盖现有 sing-box
- 替换前备份旧二进制，并通过同目录临时文件完成替换
- 自动生成 UUID、Reality 密钥对和 Short ID
- 配置 VLESS + Reality + Vision
- 创建 OpenRC 服务并设置开机启动
- 内核支持且容器有权限时自动启用 BBR；不支持时跳过并提示
- 自动安装 `iproute2`，尝试为主网卡启用 FQ，并配置 Alpine local 开机脚本
- 生成 NekoBox 可导入链接
- 覆盖现有配置前自动备份；Reality 私钥只保存在 VPS 上

## 使用条件

1. Alpine Linux x86_64，root 登录，使用 OpenRC。
2. 准备公网 IPv4 和服务商允许的 Reality SNI；输入 SNI 时留空默认使用 `deb.debian.org`。
3. 服务商 NAT 面板设置 TCP 公网端口 38889 -> VPS 内部 TCP 23456。

## 一键安装

    apk add --no-cache curl
    curl -fL https://raw.githubusercontent.com/mongxingzhe/alpine-lxc-reality-installer/main/install.sh -o install.sh
    chmod +x install.sh
    ./install.sh

按提示输入公网 IPv4 和 SNI（SNI 留空时默认使用 `deb.debian.org`，但仍须以服务商白名单为准），确认后安装任务会自动转入后台，SSH 断开不会主动终止安装。进度和错误信息写入 `/var/log/alpine-reality-install.log`，可用 `tail -f /var/log/alpine-reality-install.log` 查看。脚本会先校验官方发布包和二进制，再在临时路径运行 `sing-box version`；只有测试通过才备份并替换现有程序。安装过程中还会尝试启用 BBR + FQ：BBR 需要宿主机内核提供并允许容器切换；FQ 需要容器具备 `tc` 队列规则修改权限。若 LXC 权限受限，脚本会提示并跳过，不会尝试安装或替换宿主机内核。

## 端口说明

脚本默认内部监听 TCP 23456，客户端连接公网 TCP 38889。脚本不会修改服务商面板的 NAT 映射。如果你的公网端口不是 38889，请先修改 install.sh 顶部 PUBLIC_PORT，并在服务商面板配置对应映射到内部 23456。

## 安装完成后

客户端链接保存在 /root/vless-reality-client.txt。将链接导入 NekoBox。请勿公开该文件或 /etc/sing-box/config.json。

## BBR + FQ 检查

    sysctl net.ipv4.tcp_congestion_control
    tc qdisc show

BBR 配置写入 `/etc/sysctl.conf`；FQ 由 `/etc/local.d/fq.start` 在启动时重新应用。容器重启后是否仍能生效，取决于宿主机内核和 LXC 权限。

## 服务管理

    rc-service sing-box status
    rc-service sing-box restart
    rc-service sing-box stop
    rc-service sing-box start

查看日志：

    tail -n 50 /var/log/sing-box.err
    tail -n 50 /var/log/sing-box.log

## 低内存容器注意事项

官方 1.14.9 amd64 musl 二进制约 88.7 MiB（文件大小不等于运行时内存）。后台安装只解决 SSH 会话断开导致前台任务退出的问题，并不增加容器内存，也不能保证 90 MiB 限额的容器一定有足够余量。脚本会在替换前执行临时二进制版本测试；测试失败时不会覆盖现有 `/usr/local/bin/sing-box`。运行时仍可能触及内存限制，建议观察 `/sys/fs/cgroup/memory.current`、`memory.max` 和 `memory.events`，不要在内存紧张时反复运行测试。

## 安全提示

客户端链接含 UUID、PublicKey 和 Short ID，应视为个人连接凭据。Reality 私钥不会写入客户端文件，也不会上传 GitHub。
