#!/usr/bin/env python3
"""Turn one load run (record_memory.py CSVs + steps.jsonl) into report data.

Writes RUN_DIR/report-data.json: time series (minutes from the run's start), phase
boundaries, per-service trends, OpenMRS GC events, step latencies per 5-minute
window, and a steady-state capacity projection against the podman machine.

usage: load/analyze.py load-results/run [--sleep START-END ...] [--mysql-pool-data-mib N]
  --sleep takes epoch-second ranges the host was asleep; samples inside them are
  dropped from trend fits.
"""
import argparse
import collections
import csv
import json
import os
import statistics as st
from datetime import datetime

# Ceilings that cap a service's memory, from docker-compose.yml defaults and the run's .env.
HEAP_MAX_MIB = {'clinic_openmrs_1': 2048}
MYSQL_POOL_MIB = 3072


def rows(path):
    with open(path) as f:
        return list(csv.DictReader(f))


def fit(points):
    """Least-squares slope in MiB per hour over (epoch, MiB) points."""
    if len(points) < 3:
        return 0.0
    xs, ys = [p[0] for p in points], [p[1] for p in points]
    mx, my = st.mean(xs), st.mean(ys)
    den = sum((x - mx) ** 2 for x in xs)
    return 0.0 if den == 0 else sum((x - mx) * (y - my) for x, y in points) / den * 3600


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument('run')
    ap.add_argument('--sleep', nargs='*', default=[])
    ap.add_argument('--mysql-pool-data-mib', type=int, default=500, help='InnoDB buffer pool pages in use at the end of the run, in MiB')
    a = ap.parse_args()
    d = a.run
    asleep = [tuple(map(int, s.split('-'))) for s in a.sleep]
    awake = lambda t: not any(s <= t <= e for s, e in asleep)

    phases = {r['phase']: int(r['ts']) for r in rows(os.path.join(d, 'phases.csv'))}
    t0, tl, tc, te = phases['idle'], phases['load'], phases['cooldown'], phases['end']
    minute = lambda t: round((t - t0) / 60, 2)
    steady = lambda t: tl + 10 * 60 <= t <= tc and awake(t)   # skip the first 10 minutes of warm-up

    containers = collections.defaultdict(list)
    limits = {}
    for r in rows(os.path.join(d, 'containers.csv')):
        t = int(r['ts'])
        if t > te:
            continue
        containers[r['container']].append((t, float(r['mem_mib'])))
        limits[r['container']] = float(r['limit_mib'])
    vm = [(int(r['ts']), int(r['used_mib']), int(r['cache_mib']), int(r['available_mib']), int(r['total_mib']))
          for r in rows(os.path.join(d, 'vm.csv')) if int(r['ts']) <= te]
    gc = [(int(r['ts']), float(r['old_mib']), float(r['old_cap_mib']), float(r['eden_mib']), float(r['meta_mib']), int(r['ygc']), int(r['fgc']))
          for r in rows(os.path.join(d, 'openmrs_gc.csv')) if int(r['ts']) <= te]
    vm_total = vm[-1][4]

    services = []
    for name, pts in containers.items():
        idle = [y for t, y in pts if t < tl]
        end_load = [y for t, y in pts if tc - 180 <= t <= tc]
        end = [y for t, y in pts if t >= te - 180]
        services.append({
            'name': name.removeprefix('clinic_').removesuffix('_1'),
            'container': name,
            'limit_mib': None if limits[name] >= vm_total - 50 else limits[name],
            'idle_mib': round(st.mean(idle)) if idle else None,
            'load_end_mib': round(st.mean(end_load)) if end_load else None,
            'peak_mib': round(max(y for _, y in pts)),
            'end_mib': round(st.mean(end)) if end else None,
            'slope_mib_per_h': round(fit([(t, y) for t, y in pts if steady(t)]), 1),
            'series': [[minute(t), round(y, 1)] for t, y in pts],
        })
    services.sort(key=lambda s: -s['peak_mib'])

    gc_events = []
    for prev, cur in zip(gc, gc[1:]):
        if cur[6] > prev[6]:
            gc_events.append({'minute': minute(cur[0]), 'old_before': prev[1], 'old_after': cur[1]})
    old_floor = min(g[1] for g in gc if gc_events and g[0] >= t0 + gc_events[-1]['minute'] * 60) if gc_events else None

    steps = collections.defaultdict(lambda: collections.defaultdict(list))
    outcomes = collections.Counter()
    failures = collections.Counter()
    cycles = set()
    for line in open(os.path.join(d, 'steps.jsonl')):
        x = json.loads(line)
        t = datetime.fromisoformat(x['ts'].replace('Z', '+00:00')).timestamp()
        cycles.add((x['user'], x['iteration']))
        outcomes[(x['step'], x['ok'])] += 1
        if x['ok']:
            steps[x['step']][int((t - tl) // 300)].append(x['ms'])
        else:
            failures[x['step']] += 1
    latency = {}
    for step, windows in steps.items():
        latency[step] = [[round((w * 300 + 150 + tl - t0) / 60, 1), sorted(v)[len(v) // 2]] for w, v in sorted(windows.items())]
    step_table = []
    for step in steps:
        ok = outcomes[(step, True)]
        allms = sorted(m for w in steps[step].values() for m in w)
        step_table.append({'step': step, 'ok': ok, 'failed': failures[step],
                           'p50': allms[len(allms) // 2], 'p95': allms[int(len(allms) * 0.95)]})

    # Per service: measured at the end of steady load, expected once known growth has
    # happened, and the hard limit. Services with no growth during steady load are expected
    # to stay where they were measured.
    projection = []
    for s in services:
        c, measured = s['container'], s['load_end_mib']
        if c == 'clinic_bahmni-mysql_1':
            overhead = max(0, measured - a.mysql_pool_data_mib)
            expected, basis = MYSQL_POOL_MIB + overhead, f'buffer pool fills to {MYSQL_POOL_MIB // 1024} GB ({a.mysql_pool_data_mib} MiB cached now), plus {overhead} MiB measured outside the pool'
        else:
            expected, basis = measured, 'no growth during steady load'
        projection.append({'name': s['name'], 'measured_mib': measured, 'expected_mib': round(expected),
                           'limit_mib': s['limit_mib'], 'basis': basis})
    for name, limit, estimate, why in (('mirrormaker-connect', 768, 650, 'not running in this test; 512 MiB heap plus JVM overhead'),
                                       ('odoo-connect', 768, 550, 'not running in this test; 384 MiB heap plus JVM overhead')):
        if not any(p['name'] == name for p in projection):
            projection.append({'name': name, 'measured_mib': None, 'expected_mib': estimate, 'limit_mib': limit, 'basis': why})
    projection.sort(key=lambda p: -p['expected_mib'])

    out = {
        'phases': {k: minute(v) for k, v in phases.items()},
        'asleep': [[minute(s), minute(e)] for s, e in asleep],
        'started': datetime.fromtimestamp(t0).isoformat(timespec='minutes'),
        'vm': {'total_mib': vm_total,
               'used': [[minute(t), u] for t, u, *_ in vm],
               'cache': [[minute(t), c] for t, _, c, *_ in vm],
               'available': [[minute(t), a] for t, _, _, a, _ in vm],
               'idle_used_mib': round(st.mean(u for t, u, *_ in vm if t < tl)),
               'peak_used_mib': max(u for _, u, *_ in vm),
               'end_used_mib': vm[-1][1],
               'min_available_mib': min(a for *_, a, _ in vm),
               'slope_used_mib_per_h': round(fit([(t, u) for t, u, *_ in vm if steady(t)]), 1)},
        'openmrs_gc': {'old': [[minute(t), o] for t, o, *_ in gc],
                       'old_capacity': [[minute(t), c] for t, _, c, *_ in gc],
                       'events': gc_events,
                       'old_floor_after_full_gc': old_floor,
                       'old_start': gc[0][1], 'old_end': gc[-1][1], 'old_peak': max(g[1] for g in gc),
                       'young_gcs': gc[-1][5] - gc[0][5], 'full_gcs': gc[-1][6] - gc[0][6],
                       'meta_start': gc[0][4], 'meta_end': gc[-1][4],
                       'heap_max_mib': HEAP_MAX_MIB['clinic_openmrs_1']},
        'services': services,
        'latency': latency,
        'steps': step_table,
        'cycles': len(cycles),
        'projection': projection,
    }
    with open(os.path.join(d, 'report-data.json'), 'w') as f:
        json.dump(out, f)
    print(json.dumps({k: out[k] for k in ('phases', 'cycles')}), 'VM', {k: v for k, v in out['vm'].items() if not isinstance(v, list)})
    print('GC', {k: v for k, v in out['openmrs_gc'].items() if not isinstance(v, list)})
    for s in services[:9]:
        print(f"  {s['name']:22} idle {s['idle_mib']} load-end {s['load_end_mib']} peak {s['peak_mib']} end {s['end_mib']} slope {s['slope_mib_per_h']}/h limit {s['limit_mib']}")
    tot = lambda k: sum(p[k] or 0 for p in projection)
    print('totals: measured', tot('measured_mib'), 'expected', tot('expected_mib'), 'limits', sum((p['limit_mib'] or p['expected_mib']) for p in projection), 'VM', vm_total)


if __name__ == '__main__':
    main()
