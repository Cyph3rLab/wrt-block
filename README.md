# wrt-block

> OpenWrt / iStoreOS 一键拉黑设备 —— 在 nftables `raw` 钩子上按源 MAC 丢包，抢在透明代理（OpenClash / clash / SSRP 等）劫持之前生效。

![platform](https://img.shields.io/badge/platform-OpenWrt%2022.03%2B%20%7C%20iStoreOS-informational)
![shell](https://img.shields.io/badge/shell-POSIX%20sh%20(busybox%20ash)-green)
![license](https://img.shields.io/badge/license-MIT-blue)

```sh
wrt-block block 192.168.1.12 熊孩子的手机   # 拉黑
wrt-block list                               # 看命中计数
wrt-block unblock 192.168.1.12              # 解封
```

---

## 目录

- [为什么需要它](#为什么需要它)
- [工作原理](#工作原理)
- [特性](#特性)
- [环境要求](#环境要求)
- [安装](#安装)
- [用法](#用法)
- [验证拦截是否真的生效](#验证拦截是否真的生效)
- [已知限制](#已知限制)
- [常见问题](#常见问题)
- [卸载](#卸载)
- [文件说明](#文件说明)
- [测试环境](#测试环境)

---

## 为什么需要它

在 OpenWrt 上拉黑一台设备，标准做法是去「网络 → 防火墙 → 通信规则」加一条按源 MAC 的 DROP 规则。**如果你装了透明代理，这条路通常是失效的**，而且失效得毫无提示。

真实的排查过程长这样：

**第一步，规则写进去了，但落错了链。** fw4 里 `option src='lan'` 但没给 `option dest` 时，规则会被放进 `input_lan` 链——只拦「设备 → 路由器自身」，管不到它的出网流量：

```
chain=input_lan -> ether saddr aa:bb:cc:dd:ee:ff counter packets 0 drop
chain=forward_lan -> (空)
```

**第二步，改成 `dest='*'` 后进了 forward 链，计数器依然是 0。** 因为透明代理在 `dstnat` 阶段就把所有 TCP 改道了：

```
chain dstnat {                       # hook prerouting priority dstnat (-100)
    ip protocol tcp counter packets 34 jump openclash
}
chain openclash {
    ip protocol tcp counter redirect to :7892      # 全部 TCP 无例外
}
```

`redirect to :7892` 是 NAT，在 `prerouting(-100)` 就把包改道给了**路由器本机的代理进程**。包从此走 input 路径进本地 socket，**根本不进 forward 链**；之后由代理用路由器自己的身份重新发起连接。写在 forward 里的 MAC 规则永远匹配不到——计数器永远是 `packets 0`。

**第三步，必须在更早的钩子上动手。** 本工具在 `prerouting` 的 `raw(-300)` 优先级上独立建表丢包，比 `dstnat(-100)` 早 200 步：

```
ether saddr aa:bb:cc:dd:ee:ff counter packets 1620 bytes 180142 drop
```

计数器开始持续增长，拦截真正生效。

> 另一类同样静默失效的写法：把 `src_ip` 和 `dest_ip` 都填成同一个 IP，规则只在「该设备访问自己」时匹配，`packets` 永远为 0。如果你在机器上见过这种规则，`wrt-block list` 的计数会成为你的第一道防线。

## 工作原理

nftables 的钩子按 **priority 数值升序**执行：

| 钩子 | priority | 谁在这里 |
|---|---|---|
| `raw` prerouting | **-300** | **← 本工具拦截点** |
| `mangle` prerouting | -150 | |
| `dstnat` prerouting | -100 | 透明代理在这里把包改道给本机进程 |
| `filter` forward | 0 | fw4 的 `forward` 链（此时包早没了） |
| `filter` input | 0 | 发往路由器自身的包 |

```
 设备 (MAC = aa:bb:cc:dd:ee:ff)
   │
   ▼
┌─────────────────────────────┐
│ inet blockdev / chain pre   │  priority raw (-300)
│ ether saddr <MAC> drop      │  ← 在这里丢掉，后面全都看不到
└─────────────────────────────┘
   │ (不会走到这里)
   ▼
 dstnat (-100) → transparent proxy → 本机代理进程
```

**为什么按 MAC 而不按 IP：**

- 设备换 IP 也绕不过
- 一条规则同时覆盖 IPv4 与 IPv6（`ether saddr` 是二层匹配）
- 即使设备开了 DHCP 静态分配、或干脆手配 IP 也不受影响

**为什么用独立的 nft 表，而不是写进 `inet fw4`：**

- `fw4 reload` / LuCI 保存应用 / 开机重建时，`inet fw4` 整表会被重新生成，手工 `nft add` 进去的规则会静默消失
- 独立表不受 fw4 生命周期影响，且被 OpenClash 重启、代理模式切换影响不到
- 状态单一来源：`/etc/wrt-block.list` 决定一切，每次变更整表原子重建（`nft -f`），不会叠出重复规则

## 特性

- **穿透透明代理**：在 `raw(-300)` 拦截，比 OpenClash 的 `dstnat` 劫持早 200 步
- **单数据源 + 原子重建**：名单在 `/etc/wrt-block.list`，每次变更整表重建，天然幂等
- **安全护栏**：拒绝拉黑本机任何网卡地址、拒绝拉黑默认网关（防止把自己或整网锁死）
- **命中计数即证据**：`wrt-block list` 显示每条规则的实时命中包数，涨了才算真的拦住了
- **诊断命令**：`probe` 判断目标流量到底经不经过本机；`selftest` 用 ICMP 反向探测钩子，不会断掉你自己的 SSH
- **自动备份与恢复**：每次变更前存 `.bak`，`check` 发现漂移会告警，`restore` 一键恢复
- **开机持久化 + 固件升级保留**：init.d + `rc.local` 双保险，并自动登记到 `/etc/sysupgrade.conf`
- **零依赖**：纯 POSIX sh，只用 busybox 自带的 `nft` / `ip` / `awk` / `sed` / `grep`

## 环境要求

| 项目 | 要求 |
|---|---|
| 系统 | OpenWrt 22.03+（fw4 / nftables）；21.02 需自行安装 `firewall4`；iStoreOS 已内置 |
| 权限 | root |
| 必需命令 | `nft`、`ip`、`awk`、`sed`、`grep`、`mktemp`、`printf`、`tr`（busybox 全集即可） |
| 可选命令 | `uci`（解封时清理 fw4 残留规则）、`bridge`/`brctl`（`probe` 的二层诊断）、`ping`（自动触发 ARP 以反查 MAC） |

不支持 `fw3` / 纯 iptables 的老版本系统。

## 安装

### 方式一：一条命令（推荐）

把仓库里的自包含安装器拷到路由器执行，它会写好所有文件：

```sh
# 在路由器上执行
cd /tmp
wget -O wrt-block-install.sh https://raw.githubusercontent.com/Cyph3rLab/wrt-block/main/wrt-block-install.sh
sh wrt-block-install.sh
```

装完顺手拉黑某台设备，直接给目标即可（可给多个）：

```sh
sh wrt-block-install.sh 192.168.1.12 192.168.1.13
```

> 不建议 `wget ... | sh`。先下载、看一眼内容、再执行，尤其这类要 root 权限改防火墙的脚本。

### 方式二：分开部署（便于后续改脚本）

```sh
# 在电脑上
scp wrt-block.sh root@192.168.1.1:/usr/bin/wrt-block
ssh root@192.168.1.1 'chmod 755 /usr/bin/wrt-block'
```

然后单独建自启，见[方式一](#方式一一条命令推荐)的安装器里 `[3/6]`~`[5/6]` 三段。

### 方式三：只想临时用一次

```sh
scp wrt-block.sh root@192.168.1.1:/tmp/
ssh root@192.168.1.1 'sh /tmp/wrt-block.sh block 192.168.1.12'
```

不装自启，重启即失效。

## 用法

| 命令 | 说明 |
|---|---|
| `wrt-block block <IP\|MAC> [备注]` | 拉黑。给 IP 会自动从邻居表反查 MAC（查不到会 ping 一次触发 ARP） |
| `wrt-block unblock <IP\|MAC>` | 解封，并清理 fw4 里同 MAC 的残留规则 |
| `wrt-block list` | 黑名单 + 实时命中包数 |
| `wrt-block status` | 规则表状态、自启状态、透明代理检测 |
| `wrt-block probe <IP\|MAC>` | 诊断：看邻居表 / 二层桥表 / conntrack，判断它的流量是否经过本机 |
| `wrt-block selftest <IP\|MAC> [秒]` | 自检钩子是否生效。只丢弃该 MAC 的 ICMP echo-request，不影响其 TCP/UDP |
| `wrt-block check` | 比对名单条目数与 nft 实际规则数，发现漂移 |
| `wrt-block restore` | 从 `.bak` 恢复名单并重建 |
| `wrt-block replay` | 按名单重建规则（开机 / 故障修复用） |
| `wrt-block help` | 帮助 |

### 常用示例

```sh
# 按 IP 拉黑，带备注
wrt-block block 192.168.1.12 客厅平板

# 按 MAC 拉黑（格式随意，会自动归一化）
wrt-block block AA-BB-CC-DD-EE-FF
wrt-block block aabbccddeeff

# 看谁在被拦、拦了多少包
wrt-block list
# MAC                IP               命中包  备注
# aa:bb:cc:dd:ee:ff  192.168.1.12    1620    客厅平板

# 解封
wrt-block unblock 192.168.1.12

# 拉黑前先确认它的流量真的经过这台路由器
wrt-block probe 192.168.1.12
```

### 安全护栏

以下两种情况会被**直接拒绝**（退出码 1），避免把网络搞死：

```
$ wrt-block block $默认网关MAC
错误: 拒绝执行: 是默认网关 192.168.1.78 的地址，拉黑会导致本机及全部下级设备断网

$ wrt-block block $本机网卡MAC
错误: 拒绝执行: 是本机网卡地址（br-lan），拉黑会切断路由器自身
```

## 验证拦截是否真的生效

**规则写对了 ≠ 拦截生效了。** 判据只有一个：命中计数在涨。

```sh
# 1. 看计数（间隔几秒看两次）
wrt-block list
sleep 10
wrt-block list

# 2. 名单与 nft 是否一致
wrt-block check

# 3. 钩子本身是否工作（用你自己的设备做反向探测）
wrt-block selftest <你电脑的MAC> 10
#    然后在 10 秒内从电脑上 ping 路由器，应当 100% 丢包
#    该规则只匹配 ICMP，不会断掉你的 SSH 会话，结束后自动清理
```

`selftest` 的输出会明确告诉你结论：

```
命中计数: 4
✓ 钩子生效，且该 MAC 的帧确实到达本机
临时规则已清理
```

如果计数一直是 0，先跑 `wrt-block probe <目标>`，它会告诉你原因。

## 已知限制

### 1. 只能拦住「经过这台路由器」的流量

如果被拦设备和其它设备处在**同一个二层网段**，它们之间的帧由 AP / 交换机直接交换，**根本不经过这台路由器**，防火墙级别的任何规则都管不到。`probe` 会把这一点显式暴露出来：

```
[2] 二层桥接表
    ✗ 不在桥表 —— 该设备的帧不经过本机二层转发
[3] 三层连接跟踪
    ✓ conntrack 中有 5 条连接，说明它的流量确实经过本机做路由

结论提示: 它靠本机做网关上网, 本工具能断它的外网,
          但拦不住它与同网段设备之间的二层直连流量。
```

要连内网访问一起断，只能去它实际接入的 **AP / 可管理交换机**上做（AP 客户端隔离、端口隔离、MAC ACL），或者启用 WPA-Enterprise 按账号认证。

### 2. MAC 过滤天然可绕

iOS / Android / Windows 默认开启「私有 Wi-Fi 地址 / 随机 MAC」，换一次网络或定期就会变。脚本会检查 MAC 的 U/L 位（第一字节 bit1）并在 `probe` 中给出提示，但**这不是认证机制**——真要防住得靠 802.1X 或端口安全。

### 3. 不处理二级路由背后的设备

如果目标自己又接了一台路由器（NAT），它的下游设备 MAC 会被替换成上游路由器的 MAC，本工具看到的是那台路由器的地址。

### 4. 状态文件在易失环境下的风险

`/etc` 在 OpenWrt 上通常持久，但**恢复系统快照、刷固件、重置配置**都会让它消失。脚本已做两件事缓解：

- 每次变更前备份 `/etc/wrt-block.list.bak`，`check` 会告警、`restore` 可恢复
- 自动把自身登记进 `/etc/sysupgrade.conf`，固件升级时保留（唯一例外是 `/etc/rc.d/` 下的自启符号链接，升级后跑一次 `/etc/init.d/wrt-block enable` 即可，`rc.local` 里有兜底调用）

## 常见问题

**Q：为什么我在 fw4 里加了按 MAC 的规则，计数器一直是 0？**

装透明代理了。规则进的是 `input_lan` 链（只管设备访问路由器本身），或者虽然进了 `forward` 链，但 TCP 早在 `dstnat` 阶段就被 `redirect` 给本机代理进程了，进不了 forward。用本工具，或者自己去 `raw` 钩子上写规则。

**Q：能不能直接 `nft add rule inet fw4 forward ...`？**

能生效，但 `fw4 reload`、LuCI 保存应用、开机时 `inet fw4` 整表重建，你的规则会**静默消失**，没有任何提示。本工具用独立表就是为了绕开这个生命周期。

**Q：`wrt-block` 报 `not found`？**

三个条件缺一不可：文件在 `PATH` 目录里（如 `/usr/bin/`）、有执行位（`chmod 755`）、第一行有 shebang（`#!/bin/sh`）。另外**命令名就是文件名**——文件叫 `wrt-block.sh`，敲的就是 `wrt-block.sh`。

**Q：为什么脚本是 `#!/bin/sh` 而不是 `#!/bin/bash`？**

原版 OpenWrt 不自带 bash（只用 busybox ash）。写成 POSIX sh 才能在任何 OpenWrt 上跑；`#!/bin/sh` 指向 busybox，`bash` 存在与否都不影响。另外 init / cron 走 `execve()`，没有 shell 的「shebang 缺失兜底」，shebang 必须存在。

**Q：改了名单但规则没变？**

```sh
wrt-block replay    # 按名单强制重建
wrt-block check     # 看是否漂移
```

**Q：拦了之后目标还是能上网？**

```sh
wrt-block probe <目标>   # 看它的流量到底经不经过本机
```

常见原因：它改用另一台路由器做网关了；或者它走了 IPv6 而你的环境里 IPv6 绕开了本机。MAC 匹配本身是二层的，不区分 v4/v6，所以只要能经过本机就会被拦。

**Q：会不会误伤我自己？**

拦截规则只匹配目标 MAC，不影响其它设备。`selftest` 只丢弃 ICMP，不会断你的 SSH。所有护栏都会在拉黑网关 / 本机网卡时直接拒绝。

## 卸载

```sh
# 1. 清空名单（会让所有拦截立即失效）
wrt-block unblock "$(awk '{print $1}' /etc/wrt-block.list)"

# 2. 关自启
/etc/init.d/wrt-block disable

# 3. 删文件
rm -f /usr/bin/wrt-block /etc/init.d/wrt-block /etc/wrt-block.list /etc/wrt-block.list.bak

# 4. 手工清理
#    /etc/rc.local       中带 "wrt-block replay" 的那一行
#    /etc/sysupgrade.conf 中登记过的 3 行
```

## 文件说明

| 路径 | 作用 |
|---|---|
| `/usr/bin/wrt-block` | 主程序 |
| `/etc/wrt-block.list` | 黑名单数据，每行 `<MAC> <IP> <备注>`，权限 600 |
| `/etc/wrt-block.list.bak` | 变更前自动备份 |
| `/etc/init.d/wrt-block` | 开机自启（`START=99`） |
| `/etc/rc.local` | 追加幂等兜底调用，防止代理启动时刷新 nft 表 |
| `/etc/sysupgrade.conf` | 登记上面三个文件，固件升级时保留 |
| nft 表 `inet blockdev` | 实际规则，链 `pre`，hook `prerouting`，priority `raw` |

仓库内文件：

| 文件 | 说明 |
|---|---|
| `wrt-block.sh` | 主脚本源码，改动用这个 |
| `wrt-block-install.sh` | 自包含安装器（内嵌主脚本，单文件部署） |

## 测试环境

- iStoreOS 24.10.5（OpenWrt 24.10 底座），x86/64，kernel 6.6.119
- 已启用 OpenClash（无差别 TCP 重定向到本地 7892 端口）
- busybox 1.36.1，`/bin/sh -> busybox`

在此环境上验证通过的项目：`block` / `unblock` / `list` / `probe` / `status` / `selftest` / `check` / `restore` / `replay`，MAC 格式归一化，重复拉黑幂等，网关与本机网卡护栏，命中计数实时增长，`selftest` 临时规则自动清理，干净环境一键安装全流程。

## 安全与合规

本工具用于管理**你自己拥有或已获授权管理**的网络。请注意：

- 拦截规则作用于整个网段的三层转发，误操作可能影响其他设备
- 部分国家和地区对网络访问控制有法律规定，使用前请确认合规
- 不要用于切断他人合法通信

## License

[MIT](LICENSE)
