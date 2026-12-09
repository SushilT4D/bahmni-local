#!/usr/bin/env python3
"""Sample the clinic stack's memory every INTERVAL seconds for MINUTES minutes.

Writes three CSVs to OUT_DIR:
  containers.csv  ts, container, mem_mib, limit_mib    (podman stats)
  vm.csv          ts, used_mib, cache_mib, available_mib, total_mib   (free -m inside the podman machine)
  openmrs_gc.csv  ts, eden_mib, old_mib, old_cap_mib, meta_mib, ygc, fgc, fgc_s   (jstat -gc on Tomcat)

usage: load/record_memory.py --minutes 70 --interval 20 --out load-results
"""
import argparse
import csv
import json
import os
import re
import subprocess
import time

UNITS = {'B': 1 / 2**20, 'kB': 1000 / 2**20, 'KB': 1000 / 2**20, 'MB': 1e6 / 2**20, 'GB': 1e9 / 2**20,
         'KiB': 1 / 1024, 'MiB': 1, 'GiB': 1024}


def mib(text):
    m = re.match(r'([\d.]+)\s*([A-Za-z]+)', text.strip())
    return round(float(m.group(1)) * UNITS.get(m.group(2), 1), 1) if m else None


def run(*cmd, timeout=60):
    try:
        return subprocess.run(cmd, capture_output=True, text=True, timeout=timeout).stdout
    except subprocess.TimeoutExpired:
        return ''


def tomcat_pid():
    out = run('podman', 'exec', 'clinic_openmrs_1', 'sh', '-c',
              'for p in /proc/[0-9]*; do tr "\\0" " " < $p/cmdline 2>/dev/null | grep -q catalina.startup.Bootstrap && basename $p; done')
    pids = [p for p in out.split() if p.isdigit()]
    return min(pids, key=int) if pids else None


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument('--minutes', type=float, default=70)
    ap.add_argument('--interval', type=float, default=20)
    ap.add_argument('--out', default='load-results')
    a = ap.parse_args()
    os.makedirs(a.out, exist_ok=True)
    files = {n: open(os.path.join(a.out, n), 'a', newline='') for n in ('containers.csv', 'vm.csv', 'openmrs_gc.csv')}
    writers = {n: csv.writer(f) for n, f in files.items()}
    for n, header in (('containers.csv', ['ts', 'container', 'mem_mib', 'limit_mib']),
                      ('vm.csv', ['ts', 'used_mib', 'cache_mib', 'available_mib', 'total_mib']),
                      ('openmrs_gc.csv', ['ts', 'eden_mib', 'old_mib', 'old_cap_mib', 'meta_mib', 'ygc', 'fgc', 'fgc_s'])):
        if files[n].tell() == 0:
            writers[n].writerow(header)

    pid = tomcat_pid()
    deadline = time.time() + a.minutes * 60
    while time.time() < deadline:
        started = time.time()
        ts = int(started)
        try:
            for c in json.loads(run('podman', 'stats', '--no-stream', '--format', 'json') or '[]'):
                used, _, limit = c['mem_usage'].partition(' / ')
                writers['containers.csv'].writerow([ts, c['name'], mib(used), mib(limit)])
        except ValueError:
            pass
        free = run('podman', 'machine', 'ssh', 'free -m')
        m = re.search(r'Mem:\s+(\d+)\s+(\d+)\s+\d+\s+\d+\s+(\d+)\s+(\d+)', free)
        if m:
            total, used, cache, avail = map(int, m.groups())
            writers['vm.csv'].writerow([ts, used, cache, avail, total])
        if pid:
            lines = run('podman', 'exec', 'clinic_openmrs_1', 'jstat', '-gc', pid).split('\n')
            if len(lines) >= 2 and lines[1].strip():
                v = dict(zip(lines[0].split(), lines[1].split()))
                writers['openmrs_gc.csv'].writerow([ts, round(float(v['EU']) / 1024, 1), round(float(v['OU']) / 1024, 1),
                                                    round(float(v['OC']) / 1024, 1), round(float(v['MU']) / 1024, 1),
                                                    v['YGC'], v['FGC'], v['FGCT']])
            else:
                pid = tomcat_pid()
        for f in files.values():
            f.flush()
        time.sleep(max(0, a.interval - (time.time() - started)))


if __name__ == '__main__':
    main()
