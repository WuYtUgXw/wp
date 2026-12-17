#!/usr/bin/env python3
"""Debian 12: python3 aws-direct-v2.py [trial]"""
import collections, os, re, signal, subprocess, sys, time
from pathlib import Path

os.environ['PATH']='/usr/sbin:/usr/bin:/sbin:/bin'
def cmd(*args, optional=False):
    try:
        return subprocess.check_output(args, text=True, stderr=subprocess.DEVNULL, timeout=4)
    except (OSError, subprocess.SubprocessError):
        if optional:
            return ''
        raise SystemExit('无法运行 '+args[0])

def flows(raw):
    records={}
    for line in raw.splitlines():
        key=re.search(r'\bsk:([0-9a-f]+)',line)
        if not key:
            continue
        fields=dict(re.findall(r'\b(bytes_sent|bytes_retrans|sndbuf_limited|rwnd_limited|busy|rtt):([0-9.]+)',line))
        cc=re.search(r'\b(bbr|cubic|reno|dctcp|vegas)\b',line)
        records[key[1]]=(cc[1] if cc else '?',*[float(fields.get(k,0)) for k in
            ('bytes_sent','bytes_retrans','sndbuf_limited','rwnd_limited','busy','rtt')])
    return records

def counters():
    data={'TX':int(Path('/sys/class/net/ens5/statistics/tx_bytes').read_text())}
    tc=cmd('tc','-s','qdisc','show','dev','ens5',optional=True)
    tc=' '.join(x for x in re.split(r'(?m)^qdisc ',tc) if x.startswith('fq_codel '))
    for name in ('dropped','ecn_mark'):
        values=re.findall(r'\b'+name+r' (\d+)',tc)
        if values:
            data[name]=sum(map(int,values))
    ena=cmd('ethtool','-S','ens5',optional=True)
    data.update({k:int(v) for k,v in re.findall(r'(\w+_allowance_exceeded):\s*(\d+)',ena)})
    return data

def sample():
    print('持续播放视频或下载 30 秒。仅输出汇总，无 IP 和端口。',flush=True)
    start=counters()
    t=time.monotonic()
    sums=collections.defaultdict(lambda:[0]*6)
    for i in range(16):
        now=flows(cmd('ss','-HOntei','state','established'))
        if i:
            for key in now.keys() & prev.keys():
                cc,*vals=now[key]
                delta=[max(0,a-b) for a,b in zip(vals[:5],prev[key][1:6])]
                if delta[0]:
                    for j,n in enumerate(delta+[vals[-1]*delta[0]]):
                        sums[cc][j]+=n
        prev=now
        if i<15:
            time.sleep(2)
    end=counters()
    dt=time.monotonic()-t
    print('ens5 TX %.2f Mbps'%((end['TX']-start['TX'])*8e-6/dt))
    for k in sorted(start.keys() & end.keys()-{'TX'}):
        print(k,end[k]-start[k])
    if not any('allowance' in k for k in end):
        print('ENA 计数不可用')
    if not sums:
        print('未捕获跨采样点的活跃 TCP 发送流，请核实协议和流量路径')
    for cc,(sent,ret,snd,rwnd,busy,rtt) in sums.items():
        limits=('发送缓存受限 %.1f%% 接收窗口受限 %.1f%%'%(snd*100/busy,rwnd*100/busy)
                if busy else '受限时间未知')
        print('%s 发送 %.2f Mbps 重传字节占比 %.2f%% 加权RTT %.1f ms %s'%
              (cc,sent*8e-6/dt,ret*100/sent,rtt/sent,limits))

def main():
    if sys.argv[1:]==[]:
        sample()
        return
    if sys.argv[1:]!=['trial'] or os.geteuid()!=0:
        raise SystemExit('用法: python3 aws-direct-v2.py 或 sudo python3 aws-direct-v2.py trial')
    path=Path('/proc/sys/net/ipv4/tcp_wmem')
    old=path.read_text().split()
    if old!=['4096','16384','4194304']:
        raise SystemExit('tcp_wmem 与原始配置不符，未更改')
    target=old[:2]+['8388608']
    def stop(*args):
        raise SystemExit('测试中止')
    for sig in (signal.SIGHUP,signal.SIGTERM,signal.SIGINT):
        signal.signal(sig,stop)
    try:
        path.write_text(' '.join(target)+'\n')
        print('全机 TCP 发送缓冲自动调节上限暂调至 8 MiB，10 秒内重新连接并播放同一视频',flush=True)
        time.sleep(10)
        sample()
    finally:
        if path.read_text().split()==target:
            path.write_text(' '.join(old)+'\n')
            print('已恢复 tcp_wmem 原值')
        else:
            print('配置与试验值不同，未覆盖')

if __name__=='__main__':
    main()
