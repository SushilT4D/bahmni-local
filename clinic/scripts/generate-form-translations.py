#!/usr/bin/env python3
"""Generate missing English translations from the clinic form definitions."""
import argparse
import json
import os

HERE = os.path.dirname(os.path.abspath(__file__))

CONCEPT_TYPES = {'obsControl', 'obsGroupControl'}


# Collect labels and coded answer names from nested controls.
def collect(controls, concepts, labels):
    for ctl in controls:
        label = ctl.get('label') or {}
        key, text = label.get('translationKey'), label.get('value')
        if key and text is not None:
            (concepts if ctl.get('type') in CONCEPT_TYPES else labels)[key] = text
        for answer in (ctl.get('concept') or {}).get('answers') or []:
            akey = answer.get('translationKey')
            name = answer.get('displayString') or (answer.get('name') or {}).get('display')
            if akey and name:
                concepts[akey] = name
        collect(ctl.get('controls') or [], concepts, labels)


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('--forms-dir', default=os.path.join(HERE, '..', 'bahmni_home', 'clinical_forms'))
    parser.add_argument('uuids', nargs='*')
    args = parser.parse_args()
    FORMS_DIR = args.forms_dir
    OUT_DIR = os.path.join(FORMS_DIR, 'translations')
    only = set(args.uuids)
    os.makedirs(OUT_DIR, exist_ok=True)
    written = 0
    # Create translation files only for forms that do not already have one.
    for entry in sorted(os.listdir(FORMS_DIR)):
        if not entry.endswith('.json'):
            continue
        path = os.path.join(FORMS_DIR, entry)
        try:
            with open(path) as f:
                form = json.load(f)
        except (OSError, ValueError):
            continue
        # Files are named by the form's database uuid, the one the translation lookup uses;
        # the uuid inside the JSON can differ.
        uuid = entry[:-len('.json')]
        if not isinstance(form.get('controls'), list) or (only and uuid not in only):
            continue
        out = os.path.join(OUT_DIR, uuid + '.json')
        if os.path.exists(out):
            continue
        concepts, labels = {}, {}
        collect(form['controls'], concepts, labels)
        locale = form.get('defaultLocale') or 'en'
        with open(out, 'w') as f:
            json.dump({locale: {'concepts': concepts, 'labels': labels}}, f, ensure_ascii=False)
        written += 1
        print(f"  wrote translations/{uuid}.json  {form.get('name')}  ({len(concepts)} concepts, {len(labels)} labels)")
    print(f"  {written} translation file(s) written")


if __name__ == '__main__':
    main()
