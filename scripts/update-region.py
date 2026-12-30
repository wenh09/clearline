#!/usr/bin/env python3
"""Build the shipped routing snapshot. Only release builders contact upstream."""
import argparse
import datetime as dt
import hashlib
import ipaddress
import json
import os
from pathlib import Path
import re
import tempfile
import urllib.request

OUT = Path(__file__).resolve().parents[1] / 'core/region/mainland.txt'
IP = 'gaoyifan/china-operator-ip'
DNS = 'v2fly/domain-list-community'
TODAY = dt.date.today()

def fetch(url):
    with urllib.request.urlopen(url, timeout=25) as response:
        raw = response.read(12_000_001)
        if len(raw) > 12_000_000 or not response.url.startswith('https://'):
            raise ValueError('Invalid download')
        return raw

def domains(raw):
    section = raw.decode().split('  - name: "cn"\n')[1].split('  - name: ')[0]
    items = [x.strip() for x in section.splitlines() if x.startswith('      - ')]
    if len(items) != int(re.search(r'length: (\d+)', section)[1]):
        raise ValueError('Domain count mismatch')
    result = set()
    for item in items:
        if item.startswith('- "regexp:') or '@!cn' in item:
            continue
        match = re.fullmatch(r'- "(domain|full):([a-z0-9.-]+)(?::@[^"]+)?"', item)
        if not match or not all(re.fullmatch('[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?', x) for x in match[2].split('.')):
            raise ValueError('Unexpected domain format')
        result.add(match[1] + ':' + match[2])
    if not 3000 < len(result) < 50000 or not {'domain:cn','domain:qq.com','domain:baidu.com'} <= result:
        raise ValueError('Incomplete domestic domain list')
    for suffix in ['com','net','org','ai','app','dev','io','co','us','uk','jp','hk','tw','mo','cloud','info','edu','me','de','com.hk','openai.com','anthropic.com','google.com','example.com']:
        if 'domain:'+suffix in result:
            raise ValueError('Unexpected domain scope')
    return sorted(result)

def prefixes(raw):
    ranges = [ipaddress.ip_network(line) for line in raw.decode('ascii').split()]
    out = []
    for af, minimum, bits in [(4, 2000, 8), (6, 400, 16)]:
        group = [r for r in ranges if r.version == af]
        if not minimum < len(group) < 40000 or any(not r.is_global or r.is_multicast or r.prefixlen < bits for r in group):
            raise ValueError('Unexpected IP coverage')
        if any(ipaddress.ip_address(addr) in r for r in group for addr in ('1.1.1.1','8.8.8.8','9.9.9.9','2606:4700:4700::1111')):
            raise ValueError('Unexpected resolver address')
        out.extend(str(r) for r in ipaddress.collapse_addresses(group))
    return out

def main():
    opt = argparse.ArgumentParser()
    opt.add_argument('--if-stale', action='store_true')
    args = opt.parse_args()
    if args.if_stale and OUT.exists():
        stamp = dt.date.fromisoformat(OUT.read_text().splitlines()[0].split()[-1])
        if (TODAY-stamp).days < 7:
            return
    sha = json.loads(fetch(f'https://api.github.com/repos/{IP}/branches/ip-lists'))['commit']['sha']
    release = json.loads(fetch(f'https://api.github.com/repos/{DNS}/releases/latest'))
    tag = release['tag_name']
    if not re.fullmatch('[a-f0-9]{40}',sha) or not re.fullmatch('[0-9]{14}',tag):
        raise ValueError('Invalid revision')
    ipurl = f'https://raw.githubusercontent.com/{IP}/{sha}/china46.txt'
    dnsurl = f'https://github.com/{DNS}/releases/download/{tag}/dlc.dat_plain.yml'
    ipdata, dnsdata = fetch(ipurl), fetch(dnsurl)
    def digest(data):
        return 'sha256:' + hashlib.sha256(data).hexdigest()
    expected, = [a['digest'] for a in release['assets'] if a['name']=='dlc.dat_plain.yml']
    if digest(dnsdata) != expected:
        raise ValueError('Release digest mismatch')
    networks, names = prefixes(ipdata), domains(dnsdata)
    lines = [f'# Snapshot {TODAY}',f'# {ipurl} {digest(ipdata)}',f'# {dnsurl} {expected}',*networks,*names]
    with tempfile.NamedTemporaryFile('w',dir=OUT.parent,delete=False) as f:
        f.write('\n'.join(lines)+'\n')
    os.chmod(f.name,0o644)
    os.replace(f.name,OUT)
    print(f'{len(networks)} prefixes, {len(names)} domains')

if __name__ == '__main__':
    main()
