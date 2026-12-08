#!/usr/bin/env python3
"""替换管理脚本内等待健康、首次认领，保留实际文件状态读写。"""
import json
import os
import sys
from pathlib import Path

path = Path(os.environ['KOMGA_TEST_STATE'])
state = json.loads(path.read_text())
args = sys.argv[1:]
state['events'].append(['probe', *args])
failed = False
if args[0] == 'claim':
    failed = state.get('failure') == 'claim'
elif args[0] == 'probe':
    c = state['containers'][args[1]]
    if c['image'] == 'sha256:new':
        Path(c['config'], 'database.sqlite').write_text('migrated database')
    failed = state.get('failure') == 'health' and c['image'] == 'sha256:new'
    failed |= state.get('failure') == 'setup-health' and args[1].endswith('-setup')
    failed |= (state.get('failure') == 'configure-health' and
               any('-rollback-' in name for name in state['containers']))
path.write_text(json.dumps(state))
sys.exit(1 if failed else 0)
