#!/usr/bin/env python3
"""Inline a run's report-data.json and a findings text file into the report template.

usage: load/build_report.py RUN_DIR TEXT_JSON OUT_HTML
"""
import json
import os
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
run, text, out = sys.argv[1:4]
with open(os.path.join(HERE, 'report-template.html')) as f:
    page = f.read()
with open(os.path.join(run, 'report-data.json')) as f:
    data = f.read()
with open(text) as f:
    words = json.dumps(json.load(f))
page = page.replace('/*REPORT_DATA*/null', data.replace('</', '<\\/')).replace('/*REPORT_TEXT*/null', words.replace('</', '<\\/'))
os.makedirs(os.path.dirname(out) or '.', exist_ok=True)
with open(out, 'w') as f:
    f.write(page)
print('wrote', out, len(page) // 1024, 'KiB')
