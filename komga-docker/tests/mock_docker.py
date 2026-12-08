#!/usr/bin/env python3
"""仅用于离线事务测试的 Docker CLI 替身；不访问 Docker socket。"""
import json
import os
import sys
from pathlib import Path

state_path = Path(os.environ['KOMGA_TEST_STATE'])
state = json.loads(state_path.read_text())
args = sys.argv[1:]
state['events'].append(args)

def save():
    state_path.write_text(json.dumps(state))

def fail(message):
    print(message, file=sys.stderr)
    save()
    sys.exit(1)

def container(name):
    if name not in state['containers']:
        fail('no such container: ' + name)
    return state['containers'][name]

def replacing_container():
    return any('-rollback-' in name for name in state['containers'])

if args[0] == 'info':
    print('{}')
elif args[:2] == ['context', 'show']:
    print('default')
elif args[:2] == ['context', 'inspect']:
    print('unix:///tmp/mock-docker.sock')
elif args[:2] == ['ps', '-q']:
    print('\n'.join(name for name, c in state['containers'].items() if c['running']))
elif args[:2] == ['container', 'inspect']:
    c = container(args[2])
    print(json.dumps([c]))
elif args[:2] == ['image', 'inspect']:
    print(state['images'].get(args[-1], 'sha256:' + args[-1].rsplit(':', 1)[-1]))
elif args[0] == 'inspect':
    if args[1] in ('-f', '--format'):
        c = container(args[-1])
        template = args[2]
        if 'Labels' in template:
            print(c['owner'])
        elif 'State.Running' in template:
            print(str(c['running']).lower())
        elif template == '{{.Image}}':
            print(c['image'])
        else:
            print('mock container ' + args[-1])
    else:
        print(json.dumps([{'Id': name, 'Name': '/' + name, 'NetworkSettings': {'Ports': {'25600/tcp':
            [{'HostPort': str(container(name)['port'])}]}}} for name in args[1:]]))
elif args[0] == 'pull':
    if state.get('failure') == 'pull':
        fail('mock pull failure')
    print('mock pulled ' + args[1])
elif args[0] == 'run':
    if state.get('failure') == 'permissions':
        fail('mock permission failure')
elif args[0] == 'create':
    name = args[args.index('--name') + 1]
    if name in state['containers']:
        fail('name already exists')
    labels = [args[i+1] for i, value in enumerate(args) if value == '--label']
    owner = next(s.split('=', 1)[1] for s in labels if s.startswith('io.komga.installer.path='))
    binding = args[args.index('--publish')+1]
    mounts = [args[i+1] for i, value in enumerate(args) if value == '--mount']
    env = [args[i+1] for i, value in enumerate(args) if value == '--env']
    config = next(s.split('source=', 1)[1].split(',')[0] for s in mounts if 'target=/config' in s)
    state['containers'][name] = {'owner': owner, 'image': args[-1], 'running': False,
                                 'port': int(binding.split(':')[1]), 'bind': binding.split(':')[0],
                                 'config': config, 'mounts': mounts, 'env': env,
                                 'user': args[args.index('--user')+1]}
    if ((state.get('failure') == 'create-new' and args[-1] == 'sha256:new') or
            (state.get('failure') == 'create-configure' and replacing_container())):
        del state['containers'][name]
        fail('mock create failure')
    print(name)
elif args[0] in ('start', 'stop', 'restart'):
    c = container(args[-1])
    if args[0] == 'start' and (
            (state.get('failure') == 'start-new' and c['image'] == 'sha256:new') or
            (state.get('failure') == 'start-configure' and replacing_container())):
        fail('mock start failure')
    c['running'] = args[0] != 'stop'
    print(args[-1])
elif args[0] == 'rename':
    c = container(args[1])
    if args[2] in state['containers']:
        fail('rename target exists')
    state['containers'][args[2]] = c
    del state['containers'][args[1]]
elif args[0] == 'rm':
    container(args[-1])
    del state['containers'][args[-1]]
elif args[0] == 'logs':
    print('mock logs')
else:
    fail('unsupported mock command: ' + repr(args))
save()
