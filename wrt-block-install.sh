#!/bin/sh
#
# ============================================================
#  wrt-block 一键安装脚本  (自包含, 不需要任何外部依赖)
# ============================================================
#
#  适用: OpenWrt / iStoreOS (fw4 + nftables, 含 OpenClash 等透明代理场景)
#  用法:
#     sh wrt-block-install.sh                              # 只装工具
#     sh wrt-block-install.sh 192.168.1.123                # 装好并顺手拉黑
#     sh wrt-block-install.sh 192.168.1.123 192.168.1.124  # 可给多个目标
#     sh wrt-block-install.sh AA:BB:CC:DD:EE:FF
#
#  装完会得到:
#     /usr/bin/wrt-block          主程序 (命令名就是 wrt-block)
#     /etc/wrt-block.list         黑名单数据
#     /etc/init.d/wrt-block       开机自启
#     /etc/rc.local               追加幂等兜底调用
#     /etc/sysupgrade.conf        登记到固件升级保留清单
#
#  卸载见文件末尾说明。
# ============================================================

set -u

[ "$(id -u)" = "0" ] || { echo "错误: 请用 root 运行" >&2; exit 1; }
command -v nft >/dev/null 2>&1 || { echo "错误: 没有 nft 命令, 这台不是 fw4/nftables 系统" >&2; exit 1; }

echo "[1/6] 写入主程序 /usr/bin/wrt-block"
cat > /usr/bin/wrt-block <<'WRTBLOCK_MAIN_EOF'
#!/bin/sh
#
# wrt-block —— OpenWrt / iStoreOS 一键拉黑设备
#
# 适用: OpenWrt 21.02+ / 24.10 (fw4 + nftables)，以及装了 OpenClash 等
#       透明代理(会无条件劫持全部 TCP 到本地端口)的场景。
#
# 原理: 不写进 fw4 的 forward 链，而是在独立的 nft 表里挂 prerouting 钩子，
#       优先级用 raw(-300)，早于 OpenClash 的 dstnat(-100) 重定向。
#       匹配项用 ether saddr(源 MAC)，而非 IP —— 换 IP 也绕不过，且同时
#       覆盖 IPv4 / IPv6。
#
#       钩子优先级顺序(nftables 按数值升序执行):
#         raw(-300)  ← 本脚本拦截点
#         mangle(-150)
#         dstnat(-100) ← 透明代理在这里把包改道给本机进程
#         filter(0)    ← fw4 的 forward 链，此时包早没了
#
# 用法:
#   wrt-block block   <IP|MAC> [备注]     拉黑
#   wrt-block unblock <IP|MAC>            解封
#   wrt-block list                        查看黑名单 + 实时命中计数
#   wrt-block probe   <IP|MAC>            诊断该设备流量是否真的经过本机
#   wrt-block status                      规则表状态
#   wrt-block selftest <IP|MAC> [秒数]    自检拦截钩子是否生效(仅拦 ICMP，不影响其它)
#   wrt-block replay                      按状态文件重建规则(开机/修复用)
#   wrt-block check                       检查状态文件与 nft 规则是否一致
#   wrt-block restore                     从备份恢复名单
#
set -u

TABLE=blockdev
STATE=/etc/wrt-block.list
BAK=/etc/wrt-block.list.bak
NFT=$(command -v nft || echo /usr/sbin/nft)

# 本机 LAN 地址(仅用于提示文案，不写死任何具体 IP)
LANIP=$(uci -q get network.lan.ipaddr 2>/dev/null)
[ -n "${LANIP:-}" ] || LANIP=$(ip -4 addr show br-lan 2>/dev/null | \
	awk '/inet /{sub(/\/.*/,"",$2); print $2; exit}')
[ -n "${LANIP:-}" ] || LANIP="路由器地址"

die()  { echo "错误: $*" >&2; exit 1; }
info() { echo "$*"; }

# ---------------------------------------------------------------- 工具函数

# 把 MAC 统一成 aa:bb:cc:dd:ee:ff（小写、冒号分隔）
norm_mac() {
	printf '%s' "$1" | tr 'A-Z' 'a-z' | tr -d ' \t' | tr -d '.:-' | \
		sed 's/^\(..\)\(..\)\(..\)\(..\)\(..\)\(..\)$/\1:\2:\3:\4:\5:\6/'
}

is_mac() {
	printf '%s' "$1" | grep -Eq '^([0-9a-f]{2}:){5}[0-9a-f]{2}$'
}

# 从邻居表取某个 IP 的 MAC
neigh_mac() {
	ip neigh show "$1" 2>/dev/null | grep -o 'lladdr [0-9a-fA-F:]*' | \
		awk '{print $2}' | head -1
}

# 从邻居表反查 MAC 对应的 IP
neigh_ip() {
	ip neigh show 2>/dev/null | grep -i "lladdr $1" | awk '{print $1}' | head -1
}

# 归一化输入：IP 或 MAC 都能接受，输出 MAC
resolve_mac() {
	_in=$1
	_m=$(norm_mac "$_in")
	if is_mac "$_m"; then
		printf '%s' "$_m"
		return 0
	fi
	# 当 IP 处理
	_m=$(neigh_mac "$_in")
	if [ -z "$_m" ]; then
		# 邻居表没有就用 ping 触发一次 ARP（1 秒超时，失败也无妨）
		ping -c 1 -W 1 "$_in" >/dev/null 2>&1
		_m=$(neigh_mac "$_in")
	fi
	[ -n "$_m" ] || return 1
	norm_mac "$_m"
}

# 安全护栏：绝不允许拉黑本机网卡或默认网关，否则等于自断网
guard_mac() {
	_m=$1
	for _f in /sys/class/net/*/address; do
		_a=$(cat "$_f" 2>/dev/null)
		[ "$_a" = "$_m" ] && \
			die "拒绝执行: $_m 是本机网卡地址（$(basename "$(dirname "$_f")")），拉黑会切断路由器自身"
	done
	for _gw in $(ip -4 route show default 2>/dev/null | \
			awk '{for(i=1;i<=NF;i++) if($i=="via") print $(i+1)}'); do
		_gm=$(neigh_mac "$_gw")
		if [ -n "$_gm" ] && [ "$_gm" = "$_m" ]; then
			die "拒绝执行: $_m 是默认网关 $_gw 的地址，拉黑会导致本机及全部下级设备断网"
		fi
	done
	return 0
}

state_has() {
	[ -s "$STATE" ] && awk '{print $1}' "$STATE" | grep -qx "$1"
}

# 每次修改前留一份备份，防止状态文件被意外清空后无从恢复
backup_state() {
	[ -s "$STATE" ] && cp -f "$STATE" "$BAK" 2>/dev/null
	return 0
}

# 状态文件与 nft 实际规则是否一致
state_count() { [ -s "$STATE" ] && grep -c . "$STATE" 2>/dev/null || echo 0; }
nft_count() {
	$NFT list table inet $TABLE 2>/dev/null | grep -c "ether saddr" || true
}

# 按状态文件原子重建 nft 表
rebuild() {
	_tmp=$(mktemp /tmp/wrt-block.XXXXXX) || die "mktemp 失败"
	{
		echo "table inet $TABLE"
		echo "delete table inet $TABLE"
		echo "table inet $TABLE {"
		echo "	chain pre {"
		echo "		type filter hook prerouting priority raw; policy accept;"
		if [ -s "$STATE" ]; then
			while IFS=' ' read -r _m _i _n; do
				[ -n "${_m:-}" ] || continue
				case "$_m" in \#*) continue ;; esac
				is_mac "$_m" || continue
				echo "		ether saddr $_m counter drop comment \"wrt-block ${_i:--} ${_n:-}\""
			done < "$STATE"
		fi
		echo "	}"
		echo "}"
	} > "$_tmp"
	$NFT -f "$_tmp" || { rm -f "$_tmp"; die "nft 应用失败（用 $NFT -c -f 可检查语法）"; }
	rm -f "$_tmp"
}

# 清理 fw4 里 residue：早期手工加的 uci 规则如果不一起删，解封会只解一半
clean_fw4() {
	_m=$1
	_chg=0
	for _s in $(uci show firewall 2>/dev/null | grep '=rule$' | \
			cut -d. -f2 | cut -d= -f1); do
		if [ "$(uci -q get "firewall.$_s.src_mac")" = "$_m" ]; then
			uci delete "firewall.$_s" && _chg=1
			info "  已删除 fw4 里同 MAC 的残留规则段: $_s"
		fi
	done
	if [ "$_chg" = "1" ]; then
		uci commit firewall
		/etc/init.d/firewall reload >/dev/null 2>&1
	fi
}

# ---------------------------------------------------------------- 子命令

cmd_block() {
	[ $# -ge 1 ] || die "用法: wrt-block block <IP|MAC> [备注]"
	_mac=$(resolve_mac "$1") || \
		die "无法从 '$1' 解析出 MAC。邻居表里没有这个 IP，请先在设备上访问一次网络，或直接传 MAC"
	is_mac "$_mac" || die "解析结果不是合法 MAC: $_mac"
	guard_mac "$_mac"

	_ip=$(neigh_ip "$_mac")
	[ -n "$_ip" ] || _ip="-"
	_note=$(printf '%s' "${2:-}" | tr -d '"' | tr ' \t' '__')

	if state_has "$_mac"; then
		info "已存在: $_mac 已在黑名单中，无需重复添加"
		cmd_list
		return 0
	fi

	backup_state
	printf '%s %s %s\n' "$_mac" "$_ip" "$_note" >> "$STATE"
	rebuild
	info "已拉黑: $_mac  ${_ip}  ${_note}"
	info "拦截点: inet $TABLE / chain pre / hook prerouting priority raw(-300)"
	info "提示: 用 'wrt-block list' 看命中计数，计数在涨才是真的拦住了"
}

cmd_unblock() {
	[ $# -ge 1 ] || die "用法: wrt-block unblock <IP|MAC>"
	_in=$1
	_mac=$(norm_mac "$_in")
	if ! is_mac "$_mac"; then
		_mac=$(resolve_mac "$_in") || _mac="-"
	fi
	[ -s "$STATE" ] || die "黑名单为空（$STATE 不存在或没有内容），无需解封"

	backup_state
	_tmp=$(mktemp /tmp/wrt-block.XXXXXX) || die "mktemp 失败"
	_before=$(wc -l < "$STATE")
	awk -v m="$_mac" -v i="$_in" '($1!=m) && ($2!=i)' "$STATE" > "$_tmp"
	_after=$(wc -l < "$_tmp")
	mv "$_tmp" "$STATE"
	[ "$_before" = "$_after" ] && { info "黑名单里没有匹配 $_in 的条目"; cmd_list; return 1; }

	rebuild
	info "已从黑名单移除 $_in（清理 $_before → $_after 条）"
	[ "$_mac" != "-" ] && clean_fw4 "$_mac"
	info "当前黑名单:"
	cmd_list
}

cmd_list() {
	if [ ! -s "$STATE" ]; then
		info "黑名单为空"
		if [ -s "$BAK" ]; then
			info "⚠ 但备份文件 $BAK 里有 $(grep -c . "$BAK") 条记录 —— 名单可能被误清空"
			info "  用 'wrt-block restore' 恢复，或 'wrt-block check' 查看差异"
		fi
		return 0
	fi
	nft list table inet $TABLE >/dev/null 2>&1 || rebuild
	_live=$($NFT list table inet $TABLE 2>/dev/null)
	printf '%-18s %-16s %-10s %s\n' "MAC" "IP" "命中包" "备注"
	printf '%-18s %-16s %-10s %s\n' "------------------" "----------------" "----------" "----"
	while IFS=' ' read -r _m _i _n; do
		[ -n "${_m:-}" ] || continue
		case "$_m" in \#*) continue ;; esac
		_cnt=$(printf '%s\n' "$_live" | awk -v m="$_m" \
			'/ether saddr/ && index($0,m) {for(j=1;j<=NF;j++) if($j=="packets"){print $(j+1); exit}}')
		[ -n "$_cnt" ] || _cnt=0
		printf '%-18s %-16s %-10s %s\n' "$_m" "${_i:--}" "$_cnt" "${_n:-}"
	done < "$STATE"
}

cmd_status() {
	info "状态文件: $STATE"
	if [ -s "$STATE" ]; then
		info "  条目数: $(grep -c . "$STATE")"
	else
		info "  条目数: 0（文件不存在或为空）"
	fi
	info "nft 表: inet $TABLE"
	if $NFT list table inet $TABLE >/dev/null 2>&1; then
		$NFT list chain inet $TABLE pre 2>/dev/null | sed -n '2,4p'
		_tot=$(printf '%s\n' "$($NFT list table inet $TABLE)" | \
			awk '/ether saddr/ {for(j=1;j<=NF;j++) if($j=="packets"){s+=$(j+1); break}} END{print s+0}')
		info "  累计丢弃: $_tot 个包"
	else
		info "  表不存在（执行 'wrt-block replay' 重建）"
	fi
	info "开机自启: $([ -x /etc/init.d/wrt-block ] && echo '已安装 /etc/init.d/wrt-block' || echo '未安装')"
	info "OpenClash 检测: $(ps w 2>/dev/null | grep -q '[c]lash' && echo '运行中 —— 已在 raw 钩子抢在它前面' || echo '未运行')"
}

cmd_probe() {
	[ $# -ge 1 ] || die "用法: wrt-block probe <IP|MAC>"
	_mac=$(resolve_mac "$1") || die "无法解析 '$1' 的 MAC"
	_ip=$(neigh_ip "$_mac")
	info "目标: ${_ip:-未知IP}  MAC: $_mac"
	echo
	info "[1] 邻居表(ARP)"
	if [ -n "$_ip" ] && ip neigh show "$_ip" 2>/dev/null | grep -q lladdr; then
		info "    ✓ 在路由器 ARP 表里：$(ip neigh show "$_ip" | head -1)"
	else
		info "    ✗ 不在 ARP 表（可能离线，或与本机不同网段）"
	fi
	echo
	info "[2] 二层桥接表（帧是否经过本机交换）"
	if command -v bridge >/dev/null 2>&1; then
		_f=$(bridge fdb show 2>/dev/null | grep -i "$_mac")
		[ -n "$_f" ] && info "    ✓ $_f" || info "    ✗ 不在桥表 —— 该设备的帧不经过本机二层转发"
	elif command -v brctl >/dev/null 2>&1; then
		_f=$(brctl showmacs br-lan 2>/dev/null | grep -i "$_mac")
		[ -n "$_f" ] && info "    ✓ $_f" || info "    ✗ 不在桥表"
	else
		info "    - 本机没有 bridge/brctl 命令，跳过"
	fi
	echo
	info "[3] 三层连接跟踪（是否以本机为网关出网）"
	_n=$(grep -c "$_ip" /proc/net/nf_conntrack 2>/dev/null)
	[ -n "$_n" ] || _n=0
	if [ "$_n" -gt 0 ] 2>/dev/null; then
		info "    ✓ conntrack 中有 $_n 条连接，说明它的流量确实经过本机做路由"
	else
		info "    - conntrack 中无记录（可能空闲，或走二层直连不经本机）"
	fi
	echo
	info "[4] 黑名单状态"
	if state_has "$_mac"; then
		_c=$(printf '%s\n' "$($NFT list table inet $TABLE 2>/dev/null)" | awk -v m="$_mac" \
			'/ether saddr/ && index($0,m) {for(j=1;j<=NF;j++) if($j=="packets"){print $(j+1); exit}}')
		info "    ✓ 已拉黑，累计丢弃 ${_c:-0} 个包"
		info "    再等 5 秒看计数是否增长..."
		sleep 5
		_c2=$(printf '%s\n' "$($NFT list table inet $TABLE 2>/dev/null)" | awk -v m="$_mac" \
			'/ether saddr/ && index($0,m) {for(j=1;j<=NF;j++) if($j=="packets"){print $(j+1); exit}}')
		if [ "${_c2:-0}" -gt "${_c:-0}" ] 2>/dev/null; then
			info "    ✓ 计数 ${_c} → ${_c2}，拦截正在实时生效"
		else
			info "    - 计数 ${_c} → ${_c2}，没涨（设备可能空闲/离线）"
		fi
	else
		info "    - 未在黑名单中"
	fi
	echo
	info "结论提示: 若[2]显示不在桥表、而[3]有连接，说明它是靠本机做网关上网的，"
	info "          本脚本能断它的外网，但拦不住它与同网段设备之间的二层直连流量。"
}

# 删除所有临时自检规则（可能因中断而累积多条）
del_selftest_rules() {
	$NFT -a list table inet $TABLE 2>/dev/null | grep wrt-selftest | \
	while read -r _line; do
		_h=$(printf '%s' "$_line" | sed 's/.*# handle //')
		[ -n "$_h" ] && $NFT delete rule inet $TABLE pre handle "$_h" 2>/dev/null
	done
}

cmd_selftest() {
	[ $# -ge 1 ] || die "用法: wrt-block selftest <IP|MAC> [等待秒数]"
	_mac=$(resolve_mac "$1") || die "无法解析 '$1' 的 MAC"
	_secs=${2:-10}
	nft list table inet $TABLE >/dev/null 2>&1 || rebuild
	del_selftest_rules
	$NFT add rule inet $TABLE pre icmp type echo-request ether saddr "$_mac" counter drop comment "wrt-selftest"
	info "已加临时规则：仅丢弃 $_mac 的 ICMP echo-request（不影响它的 TCP/UDP/SSH）"
	info "请现在从该设备执行: ping $LANIP —— 应当 100% 丢包"
	info "等待 ${_secs} 秒..."
	sleep "$_secs"
	_line=$($NFT list table inet $TABLE | grep wrt-selftest)
	_cnt=$(printf '%s\n' "$_line" | awk '{for(i=1;i<=NF;i++) if($i=="packets"){print $(i+1); exit}}')
	info "命中计数: ${_cnt:-0}"
	if [ "${_cnt:-0}" -gt 0 ] 2>/dev/null; then
		info "✓ 钩子生效，且该 MAC 的帧确实到达本机"
	else
		info "✗ 计数为 0：要么该设备没 ping，要么它的帧根本不经过本机（见 'wrt-block probe'）"
	fi
	del_selftest_rules
	if $NFT list table inet $TABLE 2>/dev/null | grep -q wrt-selftest; then
		info "⚠ 临时规则清理失败，请手动执行: nft -a list table inet $TABLE"
	else
		info "临时规则已清理"
	fi
}

cmd_check() {
	_s=$(state_count); _n=$(nft_count)
	info "状态文件条目数: $_s"
	info "nft 中实际规则数: $_n"
	if [ "$_s" = "$_n" ]; then
		info "✓ 一致，无需修复"
	else
		info "✗ 不一致（可能有规则未生效或被误删）"
		info "  修复: wrt-block replay"
	fi
	if [ ! -s "$STATE" ] && [ -s "$BAK" ]; then
		info "⚠ 状态文件为空但备份有 $(grep -c . "$BAK") 条 —— 可用 'wrt-block restore' 恢复"
	fi
}

cmd_restore() {
	[ -s "$BAK" ] || die "备份文件 $BAK 不存在或为空，无从恢复"
	info "备份内容:"
	cat "$BAK"
	cp -f "$BAK" "$STATE"
	chmod 600 "$STATE"
	rebuild
	info "已从备份恢复并重建规则"
	cmd_list
}

cmd_replay() {
	rebuild
	info "已按 $STATE 重建规则表 inet $TABLE$([ -s "$STATE" ] && echo "（$(grep -c . "$STATE") 条）" || echo "（空表）")"
}

# ---------------------------------------------------------------- 入口

# 打印文件头部的注释作为帮助（遇到第一行非注释即停）
show_help() {
	awk 'NR>2 { if (/^#/) { sub(/^# ?/,""); print } else { exit } }' "$0"
	exit "${1:-0}"
}

case "${1:-}" in
	block|b)        shift; cmd_block "$@" ;;
	unblock|u|del)  shift; cmd_unblock "$@" ;;
	list|ls|l)      cmd_list ;;
	probe|p)        shift; cmd_probe "$@" ;;
	status|st)      cmd_status ;;
	selftest|test)  shift; cmd_selftest "$@" ;;
	replay|reload)  cmd_replay ;;
	check|ck)       cmd_check ;;
	restore)        cmd_restore ;;
	help|-h|--help) show_help 0 ;;
	*)              show_help 1 ;;
esac
WRTBLOCK_MAIN_EOF
chmod 755 /usr/bin/wrt-block || exit 1

echo "[2/6] 准备黑名单文件 /etc/wrt-block.list (已存在则保留)"
[ -f /etc/wrt-block.list ] || : > /etc/wrt-block.list
chmod 600 /etc/wrt-block.list

echo "[3/6] 安装开机自启 /etc/init.d/wrt-block"
cat > /etc/init.d/wrt-block <<'WRTBLOCK_INIT_EOF'
#!/bin/sh /etc/rc.common
# wrt-block: 开机按 /etc/wrt-block.list 重建拦截规则
START=99
USE_PROCD=0

start() {
	/usr/bin/wrt-block replay >/dev/null 2>&1
}

stop() {
	nft delete table inet blockdev 2>/dev/null
}

restart() {
	/usr/bin/wrt-block replay >/dev/null 2>&1
}
WRTBLOCK_INIT_EOF
chmod 755 /etc/init.d/wrt-block
/etc/init.d/wrt-block enable

echo "[4/6] 在 /etc/rc.local 里加幂等兜底调用"
if [ -f /etc/rc.local ] && ! grep -q 'wrt-block replay' /etc/rc.local; then
	if grep -q '^exit 0' /etc/rc.local; then
		awk '/^exit 0/ && !d {print "[ -x /usr/bin/wrt-block ] && /usr/bin/wrt-block replay >/dev/null 2>&1"; print ""; d=1} {print}' \
			/etc/rc.local > /tmp/wrt-rcl.$$ && mv /tmp/wrt-rcl.$$ /etc/rc.local
	else
		echo '[ -x /usr/bin/wrt-block ] && /usr/bin/wrt-block replay >/dev/null 2>&1' >> /etc/rc.local
	fi
	chmod 755 /etc/rc.local
	echo "      已追加"
else
	echo "      已存在, 跳过"
fi

echo "[5/6] 登记到固件升级保留清单 /etc/sysupgrade.conf"
for _f in /usr/bin/wrt-block /etc/wrt-block.list /etc/init.d/wrt-block; do
	grep -qx "$_f" /etc/sysupgrade.conf 2>/dev/null || echo "$_f" >> /etc/sysupgrade.conf
done
echo "      已登记 3 项"

echo "[6/6] 重建规则表"
/usr/bin/wrt-block replay

# 可选: 安装完成后直接拉黑命令行给出的目标
if [ $# -ge 1 ]; then
	echo
	echo "=== 按参数添加黑名单 ==="
	for _t in "$@"; do
		/usr/bin/wrt-block block "$_t"
	done
fi

echo
echo "================ 安装完成 ================"
/usr/bin/wrt-block status
echo
echo "用法:  wrt-block block <IP|MAC> [备注]   拉黑"
echo "       wrt-block unblock <IP|MAC>        解封"
echo "       wrt-block list                    查看黑名单+命中计数"
echo "       wrt-block probe <IP|MAC>          诊断流量是否经过本机"
echo "       wrt-block check / restore        校验 / 从备份恢复"
echo
echo "卸载:  wrt-block unblock \$(awk '{print \$1}' /etc/wrt-block.list)  # 先清名单"
echo "       /etc/init.d/wrt-block disable"
echo "       rm -f /usr/bin/wrt-block /etc/init.d/wrt-block /etc/wrt-block.list \\"
echo "             /etc/wrt-block.list.bak"
echo "       再手工删除 /etc/rc.local 里带 wrt-block 的那行, 以及 /etc/sysupgrade.conf 里 3 行"
