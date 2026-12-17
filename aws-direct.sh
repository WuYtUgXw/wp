#!/bin/sh
# Linux 4.20+ | sh aws-direct.sh check|sample|try|save|undo
set -eu
PATH=/usr/sbin:/usr/bin:/sbin:/bin
export PATH
umask 077
key=net.ipv4.tcp_congestion_control
state=/var/lib/aws-direct-bbr
conf=/etc/sysctl.d/99-zz-aws-direct-bbr.conf
die() { echo "$*" >&2; exit 1; }
current() { sysctl -n "$key"; }
dev=$(ip -o route show default 2>/dev/null | awk '{for(i=1;i<NF;i++) if($i=="dev"){print $(i+1);exit}}')
info() {
    echo "Kernel $(uname -r) | default NIC ${dev:-unknown}"
    sysctl "$key" net.ipv4.tcp_available_congestion_control net.ipv4.tcp_mtu_probing net.core.default_qdisc || :
    if [ -n "$dev" ]; then
        ip -s link show dev "$dev" | sed '/link\//d' || :
        tc qdisc show dev "$dev" 2>/dev/null || :
        ethtool -S "$dev" 2>/dev/null | grep 'allowance_exceeded' || echo "ENA counters unavailable"
    fi
    if [ -f "$state/original" ]; then echo "Rollback value: $(cat "$state/original")"; fi
}
snapshot() {
    awk '/^Tcp:/ {if(!n++){for(i=2;i<=NF;i++) a[i]=$i}
        else for(i=2;i<=NF;i++) if(a[i]=="OutSegs" || a[i]=="RetransSegs") print a[i],$i}' /proc/net/snmp
    if [ -n "$dev" ]; then
        ethtool -S "$dev" 2>/dev/null | awk '/allowance_exceeded:/ {print $1,$2}'
        if [ -r "/sys/class/net/$dev/statistics/tx_bytes" ]; then
            echo "tx_bytes $(cat "/sys/class/net/$dev/statistics/tx_bytes")"
        fi
    fi
}
case ${1:-check} in
    check) info; exit ;;
    sample)
        echo "请保持下载 15 秒。以下为整机 TCP 和默认网卡计数增量。"
        { snapshot; sleep 15; snapshot; } | awk '
        $1 in prev {d=$2-prev[$1]; printf "%s +%.0f\n",$1,d
            if($1=="tx_bytes") printf "NIC TX ~%.2f Mbps\n",d*8/15000000}
        {prev[$1]=$2}'
        exit ;;
    try|save|undo) ;;
    *) die "Usage: sh $0 check|sample|try|save|undo" ;;
esac
[ "$(id -u)" = 0 ] || die "请使用 sudo sh $0 $1"
mkdir -p "$state"
exec 9>"$state/lock"
flock -n 9 || die "需要 flock，或已有脚本运行中"
old=$state/original
line="$key = bbr"
case $1 in
    try)
        [ "$(current)" != bbr ] || { echo "已启用 BBR，无需重复修改"; exit 0; }
        [ ! -e "$old" ] || die "已有备份，请先执行 undo"
        [ ! -e "$conf" ] && [ ! -L "$conf" ] || die "存在同名配置，停止"
        uname -r | awk -F. '$1+0>4 || ($1==4 && $2+0>=20){ok=1} END{exit !ok}' || die "此脚本仅在 4.20+ 试用 BBR"
        if ! sysctl -n net.ipv4.tcp_available_congestion_control | grep -qw bbr; then
            modprobe tcp_bbr || die "内核未提供可加载的 BBR，保留原设置"
        fi
        current > "$state/tmp"
        mv "$state/tmp" "$old"
        if ! sysctl -w "$key=bbr"; then rm -f "$old"; die "启用失败"; fi
        echo "临时启用成功。请新建连接测试，有改善再执行 save，否则 undo。"
        ;;
    save)
        [ -s "$old" ] && [ "$(current)" = bbr ] || die "请先执行 try 并验证效果"
        (set -C; echo "$line" > "$conf") || die "无法创建配置，未覆盖已有文件"
        echo "已写入 $conf，重启后用 check 确认生效"
        ;;
    undo)
        [ -s "$old" ] || die "没有本脚本的备份"
        orig=$(cat "$old")
        now=$(current)
        [ "$now" = bbr ] || [ "$now" = "$orig" ] || die "当前算法已被其他程序更改，停止"
        if [ -e "$conf" ]; then
            [ "$(cat "$conf")" = "$line" ] || die "配置已被修改，停止"
        fi
        sysctl -w "$key=$orig"
        rm -f "$conf" "$old"
        echo "已恢复原 TCP 默认算法"
        ;;
esac
