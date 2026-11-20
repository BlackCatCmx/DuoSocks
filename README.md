# DuoSocks

适用于小内存 Alpine Linux 的双出口 SOCKS5：一个端口走机器原有网络，另一个端口走 Cloudflare WARP。两个入口分别由 OpenRC 监管，任一入口安装失败或停止，不会停止另一个入口。

代理程序来自 [microsocks](https://github.com/rofl0r/microsocks)，构建产物和运行程序命名为 `ds-relay`。WARP 使用 Linux 内核 WireGuard，通过源地址策略路由隔离，不修改主路由表的默认出口。

当前支持 Alpine/OpenRC、amd64 和 arm64、TCP SOCKS5。WARP 入口为 IPv4 出站，需要宿主内核支持 WireGuard，并允许容器创建网络接口和配置路由。仅存在 `/dev/net/tun` 并不足以证明满足这些条件。

## 安装

下载后执行，端口顺序为 `直连:WARP`：

```sh
curl -fL https://raw.githubusercontent.com/BlackCatCmx/DuoSocks/main/install.sh -o install.sh
sh install.sh '41350:41360' '用户名:密码'
```

没有 curl 时可使用 Alpine 自带的 wget 下载同一地址。

第二个参数也可以使用整段 `用户名:密码` 的 Base64：

```sh
sh install.sh '41350:41360' --auth-b64 '整段鉴权的Base64'
```

两个入口共用初始鉴权，拒绝匿名访问。用户名不能包含冒号，密码可以包含冒号；两者各为 1～255 字节，允许空格和引号，不支持控制字符。Base64 是编码，不是加密。

安装器使用 `/bin/sh`、BusyBox、curl，WARP 额外使用 jq、iproute2 和 WireGuard 配置工具。缺少的软件包通过当前 Alpine 软件源安装，不需要 Python、本机编译器或额外容器。

代理监听 `0.0.0.0`，NAT 小鸡需要自行在服务商面板映射对应 TCP 端口。遇到其他服务占用端口时，该入口安装失败并报告占用，不自动换端口或停止其他程序。

WARP 隧道使用固定的 UDP 本地端口 `49174`，连接 `162.159.192.1:4500`；该 UDP 连接的回包依靠正常 NAT 状态返回，无需新增公网入站端口映射。

## 管理

```sh
ds
ds test
ds restart direct
ds restart warp
ds reinstall direct
ds reinstall warp
```

`ds` 打开测试、独立重启和独立重装菜单。`ds test` 携带鉴权，从 localhost 分别访问两个代理，显示实际出口 IP 和 WARP 状态。

重装保留各入口端口、鉴权以及已有 WARP 账号与密钥，不重新注册有效账号。重新运行原安装命令可以修改端口和鉴权。安装结果现场输出，不持久化失败状态。

OpenRC 在代理进程退出后自动拉起。WireGuard 保活间隔为 25 秒；项目不添加周期性出口探测或网络 watchdog。

配置和 WARP 设备身份保存于 `/etc/duosocks`，仅 root 可读。服务名分别为 `duosocks-direct` 和 `duosocks-warp`。

## 构建

GitHub Actions 在 Alpine 容器中构建 amd64、arm64 静态 musl 二进制，附带上游许可证并发布到 Releases。安装器修改不触发二进制重编译；修改构建工作流或手动运行工作流时构建。

所有文本文件统一使用 LF。`temp/` 和 `dist/` 不纳入版本控制。
