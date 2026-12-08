#!/usr/bin/env python3
"""Build two standalone entry scripts from the shared, readable source."""
import argparse
from pathlib import Path


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--check', action='store_true', help='fail if published scripts are stale')
    args = parser.parse_args()
    root = Path(__file__).resolve().parent
    source = (root / 'lib' / 'komga-core.sh').read_text(encoding='utf-8')
    marker = 'KOMGA_SCRIPT_ROLE=core\n'
    if source.count(marker) != 1:
        parser.error('shared source must contain exactly one role marker')
    stale = []
    for role in ('install', 'update'):
        path = root / (role + '.sh')
        generated = source.replace(marker, 'KOMGA_SCRIPT_ROLE=' + role + '\n', 1)
        if args.check:
            if not path.is_file() or path.read_text(encoding='utf-8') != generated:
                stale.append(path.name)
        else:
            path.write_text(generated, encoding='utf-8')
            path.chmod(0o755)
    if stale:
        parser.error('run python3 build.py to regenerate: ' + ', '.join(stale))


if __name__ == '__main__':
    main()
