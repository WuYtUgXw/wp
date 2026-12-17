#!/bin/sh
# Debian 12, ens5 x 2. Paste the entire block into a root SSH shell or run sh aws-tokyo.sh
(
    set -eu
    [ "$(id -u)" = 0 ] || { echo 'Run as root: sudo sh aws-tokyo.sh' >&2; exit 1; }
    umask 077
    tmp=$(mktemp /run/aws-tokyo-install.XXXXXXXX)
    trap 'rm -f "$tmp"' EXIT
    cat > "$tmp" <<'AWS_TOKYO_PYTHON_END'
#!/usr/bin/python3
"""Debian 12 / ens5 / two TX queues. Run as root: python3 aws-tokyo.py"""
import json
import os
import re
import subprocess
import sys
from pathlib import Path

os.environ.update(PATH='/usr/sbin:/usr/bin:/sbin:/bin', LC_ALL='C')
DEV = 'ens5'
DIR = Path('/var/lib/aws-tokyo-fq')
APP = DIR / 'manage.py'
BACKUP = DIR / 'before.json'
UNIT = Path('/etc/systemd/system/aws-tokyo-fq.service')
SERVICE = """[Unit]
Description=Tokyo ens5 TCP tuning
After=systemd-sysctl.service network.target sys-subsystem-net-devices-ens5.device
Wants=sys-subsystem-net-devices-ens5.device
ConditionPathExists=/sys/class/net/ens5

[Service]
Type=oneshot
ExecStart=/usr/bin/python3 -I /var/lib/aws-tokyo-fq/manage.py boot
RemainAfterExit=yes

[Install]
WantedBy=multi-user.target
"""
CC = 'net.ipv4.tcp_congestion_control'
MTU = 'net.ipv4.tcp_mtu_probing'
IDLE = 'net.ipv4.tcp_slow_start_after_idle'
GOAL = {CC:'bbr', MTU:'1', IDLE:'0', 'queue':'fq'}

def run(*args):
    result = subprocess.run(args, capture_output=True, text=True, timeout=30)
    if result.returncode:
        raise RuntimeError(' '.join(args)+': '+(result.stderr or result.stdout).strip())
    return result.stdout.strip()

def require(ok, msg):
    if not ok:
        raise RuntimeError(msg)

def queues():
    return run('tc','qdisc','show','dev',DEV)

def layout(raw):
    lines = [s.split() for s in raw.splitlines() if s.strip()]
    require(len(lines)==3 and all(len(s)>=4 for s in lines), '队列数量不符或有额外规则，停止')
    roots = [s for s in lines if s[3]=='root']
    require(len(roots)==1 and roots[0][1]=='mq', '根队列不是 mq，停止')
    handle = roots[0][2]
    require(handle in ('0:', '1:'), '自定义根队列，停止')
    kids = [s for s in lines if s[3]=='parent' and len(s)>=5]
    require({s[4].lstrip('0') for s in kids}=={handle.lstrip('0')+n for n in '12'},
            '需要 ens5 双发送队列')
    if handle=='0:' and all(s[1:3]==['fq_codel','0:'] for s in kids):
        return 'fq_codel'
    if handle=='1:' and all(s[1]=='fq' and 'maxrate' not in s for s in kids):
        return 'fq'
    raise RuntimeError('检测到其他队列配置，未覆盖')

def snapshot():
    raw = queues()
    state = {'queue':layout(raw)}
    for key in (CC,MTU,IDLE):
        state[key] = run('sysctl','-n',key)
    require(state[CC] in ('cubic','bbr','reno') and state[MTU] in ('0','1')
            and state[IDLE] in ('0','1'), '存在非预期 TCP 设置，停止')
    return state, raw

def set_queue(kind):
    base = ('tc','qdisc')
    if kind=='fq_codel':
        run(*base,'del','dev',DEV,'root')
    else:
        run(*base,'replace','dev',DEV,'root','handle','1:','mq')
        for leaf in ('1:1','1:2'):
            run(*base,'replace','dev',DEV,'parent',leaf,'fq')

def apply(old, target):
    if old==target:
        print('运行参数已符合目标，保留现有队列。')
        return
    if 'bbr' not in run('sysctl','-n','net.ipv4.tcp_available_congestion_control').split() and target[CC]=='bbr':
        run('modprobe','tcp_bbr')
    change = old['queue']!=target['queue']
    if change:
        require(run('sysctl','-n','net.core.default_qdisc')=='fq_codel',
                '系统默认队列已改变，停止')
        require(not run('tc','filter','show','dev',DEV,'root'), '发现流量过滤规则，停止')
        if target['queue']=='fq':
            run('modprobe','sch_fq')
    changed = []
    started = False
    try:
        for key in (CC,MTU,IDLE):
            if old[key]!=target[key]:
                run('sysctl','-w',key+'='+target[key])
                changed.append(key)
        if change:
            started = True
            set_queue(target['queue'])
        require(snapshot()[0]==target, '应用后校验失败')
    except BaseException:
        if started:
            try:
                if queues().find('qdisc mq 1: root')>=0 or old['queue']=='fq':
                    set_queue(old['queue'])
            except Exception as err:
                print('队列回退失败:',err,file=sys.stderr)
        for key in reversed(changed):
            try:
                run('sysctl','-w',key+'='+old[key])
            except Exception as err:
                print('参数回退失败:',err,file=sys.stderr)
        raise

def cleanup():
    run('systemctl','disable','--now',UNIT.name)
    UNIT.unlink()
    run('systemctl','daemon-reload')
    APP.unlink()
    BACKUP.unlink()
    DIR.rmdir()

def main(action):
    if action=='status':
        print(run('sysctl',CC,MTU,IDLE))
        print(queues())
        subprocess.run(['systemctl','is-enabled',UNIT.name])
        return
    require(action in ('install','boot','undo','restore'), 'install | status | undo | restore')
    require(os.geteuid()==0, '请使用 root 运行')
    import fcntl
    lock = open('/run/aws-tokyo-fq.lock','a')
    fcntl.flock(lock,fcntl.LOCK_EX|fcntl.LOCK_NB)
    require(Path('/run/systemd/system').is_dir(), '需要 systemd')
    require(Path('/sys/class/net/ens5').exists(), '未找到 ens5')
    current,raw = snapshot()
    if DIR.exists() or UNIT.exists():
        require(UNIT.is_file() and UNIT.read_text()==SERVICE and APP.is_file()
                and BACKUP.is_file() and APP.read_bytes()==Path(__file__).read_bytes(),
                '安装文件不完整或版本不同，请检查 /var/lib/aws-tokyo-fq 和服务文件')
        original = json.loads(BACKUP.read_text())['state']
        if action in ('undo','restore'):
            target = dict(original)
            if action=='restore':
                target.update({MTU:'0',IDLE:'1','queue':'fq_codel'})
            apply(current,target)
            cleanup()
            print('已移除本工具和开机配置，原有 V1 配置未改动。')
            return
        if action=='install':
            run('systemctl','enable',UNIT.name)
        apply(current,GOAL)
    else:
        require(action=='install','尚未安装，无需回滚')
        require(UNIT.name not in run('systemctl','list-unit-files','--no-legend','--no-pager').split(),
                '已存在同名服务')
        DIR.mkdir(mode=0o700)
        try:
            BACKUP.write_text(json.dumps({'state':current,'tc':raw},indent=2))
            APP.write_bytes(Path(__file__).read_bytes())
            with UNIT.open('x') as out:
                out.write(SERVICE)
            UNIT.chmod(0o644)
            run('systemctl','daemon-reload')
            run('systemctl','enable',UNIT.name)
            apply(current,GOAL)
        except BaseException:
            if UNIT.is_file() and UNIT.read_text()==SERVICE:
                cleanup()
            else:
                APP.unlink(missing_ok=True)
                BACKUP.unlink(missing_ok=True)
                DIR.rmdir()
            raise
    print('生效：ens5 双队列 FQ，BBR，MTU 探测 1，空闲慢启动 0。已启用开机加载。')
    print('查看：python3 /var/lib/aws-tokyo-fq/manage.py status')
    print('卸载并恢复安装前状态：python3 /var/lib/aws-tokyo-fq/manage.py undo')
    print('卸载并恢复手调前队列和 TCP 选项：python3 /var/lib/aws-tokyo-fq/manage.py restore')

if __name__=='__main__':
    try:
        main(sys.argv[1] if len(sys.argv)>1 else 'install')
    except Exception as err:
        sys.exit('操作失败：'+str(err))
AWS_TOKYO_PYTHON_END
    /usr/bin/python3 -I "$tmp" install
)
