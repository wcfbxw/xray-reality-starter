# xray-reality-starter

## 项目简介 / Introduction

**中文：** 安全优先、可审计的 Xray REALITY 服务器一键部署与自检脚本。支持在 Ubuntu、Debian、Rocky Linux、AlmaLinux、CentOS 等 systemd 服务器上一条命令部署单用户 `VLESS + TCP + XTLS Vision + REALITY`，自动完成随机凭据生成、官方安装器 SHA-256 校验、BBR + fq 加速、配置备份回滚以及**部署后端到端 REALITY 隧道可用性实测**。

**English:** A safety-focused, auditable one-click Xray REALITY deployment and self-verification script for Linux systemd servers (Ubuntu, Debian, Rocky, AlmaLinux, CentOS). Deploys `VLESS + TCP + XTLS Vision + REALITY` with random credentials, SHA-256 verified upstream installer, automatic rollback, BBR + fq, and **built-in end-to-end loopback REALITY tunnel verification**.

部署协议栈 / Protocol stack：

```text
VLESS + TCP + XTLS Vision + REALITY
```

---

## 服务器一键部署 / One-Click Install

登录 Linux 服务器后直接执行以下命令即可全自动完成部署、端到端联通自检并输出 `vless://` 链接与二维码：

```bash
curl -fsSL https://raw.githubusercontent.com/wcfbxw/xray-reality-starter/main/xray-reality.sh | sudo bash
```

自定义端口或伪装域名（SNI）一键部署：

```bash
curl -fsSL https://raw.githubusercontent.com/wcfbxw/xray-reality-starter/main/xray-reality.sh \
  | sudo bash -s -- --port 443 --sni www.bing.com
```

IPv6-only 服务器指定公网地址一键部署：

```bash
curl -fsSL https://raw.githubusercontent.com/wcfbxw/xray-reality-starter/main/xray-reality.sh \
  | sudo bash -s -- --address 2001:db8::10 --listen ::
```

如果需要先下载审查脚本再交互式安装，也可以执行：

```bash
curl -fLO https://raw.githubusercontent.com/wcfbxw/xray-reality-starter/main/xray-reality.sh
less xray-reality.sh
sudo bash xray-reality.sh install
```

---

## 检查节点能不能用 / Availability Check

一键安装完成时会自动运行 **5 步可用性自检**；日常运维中也可以随时运行：

```bash
sudo xray-reality check
```

`check` 会依次验证：
1. **配置文件语法校验**：执行 `xray run -test` 验证配置结构与密钥合法性；
2. **服务与端口监听检查**：确认 `xray.service` 处于 `active` 状态且目标 TCP 端口正在监听；
3. **伪装目标连通性探测**：测试服务器到 `${SNI}:443` 的 TLS 1.3 + ALPN `h2` 握手；
4. **REALITY 协议栈端到端回路实测**：在服务器本地启动临时 Xray 客户端进程，使用刚生成的 `UUID`、`PublicKey`、`ShortID`、`SNI` 建立真实 `VLESS + Vision + REALITY` 连接并转发 HTTPS 请求，确认整条代理链路 100% 可用；
5. **本机防火墙入站诊断**：只读检测 `ufw` / `firewalld` 是否未放行当前端口并给出放行命令提示（不自动篡改防火墙规则）。

---

## 日常管理命令 / Management Commands

安装完成后，脚本会自动安装到 `/usr/local/sbin/xray-reality`：

```bash
sudo xray-reality show                  # 查看节点参数、vless:// 链接与二维码
sudo xray-reality check                 # 运行端到端可用性自检
sudo xray-reality status                # 查看 systemd 服务状态
sudo xray-reality update --version v26.3.27 --yes   # 升级或切换固定 Xray 版本
sudo xray-reality uninstall --yes       # 卸载 Xray 并归档备份原状态至 /root
```

主要文件路径：

```text
/usr/local/etc/xray/config.json          # Xray 服务端配置（0640）
/usr/local/etc/xray-reality/state.json   # 节点公开连接参数状态（0600，不含私钥）
/usr/local/etc/xray-reality/backups/     # 历史配置备份目录
/usr/local/sbin/xray-reality             # 全局管理命令
```

---

## 全部参数说明 / Options

```text
--port PORT          入站端口，默认 443
--sni DOMAIN         REALITY 伪装目标域名，默认 www.bing.com
--address ADDRESS    客户端连接公网地址，默认多源自动探测
--listen ADDRESS     Xray 监听地址，默认自动选择 0.0.0.0 或 ::
--uuid UUID          指定 UUID，默认随机生成
--version VERSION    固定 Xray 版本，默认 v26.3.27
--fingerprint NAME   客户端 TLS 指纹，默认 chrome
--enable-bbr         启用 BBR + fq（默认开启）
--disable-bbr        跳过 BBR 配置
--skip-check         安装或更新后跳过端到端回路自检
--interactive        管道运行时强制从 /dev/tty 进行交互确认
-y, --yes            非交互自动确认
-h, --help           显示帮助
```

同样支持同名环境变量：`PORT`、`SNI`、`ADDRESS`、`LISTEN`、`UUID`、`XRAY_VERSION`、`FINGERPRINT`、`ENABLE_BBR`（`1` 或 `0`）。

---

## 核心安全与可靠性设计

- **拒绝盲目追踪最新版**：固定 Xray 版本与官方安装器 Git Commit，并强制验证 SHA-256。
- **管道安全支持**：完美兼容 `curl | sudo bash` 一键运行，不会因无 TTY 或 `BASH_SOURCE` 为空而崩溃；若端口已被 Nginx/Caddy 等其他服务占用，非强制模式下会自动中止保护现有服务。
- **零第三方泄露**：UUID、X25519 密钥对、Short ID 与终端二维码全部在服务器本地生成。
- **原子替换与自动回滚**：覆盖配置前自动备份并执行 `xray run -test`，服务重启异常自动恢复旧配置。
- **最小侵入原则**：默认不自动篡改宿主机防火墙，也不安装 WARP。

---

## 开发检查

```bash
bash -n xray-reality.sh
shellcheck xray-reality.sh
```

## 上游项目

- [XTLS/Xray-core](https://github.com/XTLS/Xray-core)
- [XTLS/Xray-install](https://github.com/XTLS/Xray-install)
- [XTLS/Xray-examples](https://github.com/XTLS/Xray-examples)

## License

MIT
