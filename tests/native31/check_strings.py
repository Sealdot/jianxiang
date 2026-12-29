"""Compare Mac resources and the positional arguments passed to both variants."""
import json
from pathlib import Path
import re
import subprocess

mac = Path(__file__).resolve().parents[2] / 'apple' / 'Mac'


def read(language, table):
    path = mac / (language + '.lproj') / (table + '.strings')
    raw = subprocess.check_output(['plutil', '-convert', 'json', '-o', '-', str(path)])
    pairs = json.loads(raw)
    if len(pairs) != len(path.read_text().splitlines()):
        raise ValueError(f'Duplicate or multiline keys in {path.name} ({language})')
    return pairs


def fields(value):
    if '%' in re.sub(r'%[1-9]\$@', '', value):
        raise ValueError('Unexpected format specifier')
    return sorted(re.findall(r'%[1-9]\$@', value))


for name in ('InfoPlist', 'Localizable'):
    english = read('en', name)
    chinese = read('zh-Hans', name)
    if english.keys() != chinese.keys():
        raise ValueError(f'Unpaired language keys in {name}')
    for key, value in english.items():
        if not chinese[key].strip() or fields(chinese[key]) != fields(value):
            raise ValueError(f'Invalid localization for {key}')
    print(f'{name}: {len(english)} paired keys')
