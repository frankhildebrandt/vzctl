#!/usr/bin/env python3
"""Render the production SwiftUI views with read-only local fixture data."""
import argparse
from datetime import datetime, timedelta, timezone
from http.server import BaseHTTPRequestHandler
import json
import os
from pathlib import Path
import socketserver
import subprocess
import tempfile
import threading
from urllib.parse import parse_qs, urlsplit


PACKAGE = Path(__file__).resolve().parents[2] / 'apps/vzctl-macos'
PICKER_HEALTH = json.loads((PACKAGE / 'Tests/SupervisorKitTests/Fixtures/picker-project-health.json').read_text())
PROJECTS = ['edge-dmz', 'build-lab', 'picker-project', 'playground']
STATES = ['reconciling', 'running', 'down', 'down']
VMS = [
    ('router', 'web', 'docker', 'host'),
    ('builder', 'cache'),
    tuple(vm['name'] for vm in PICKER_HEALTH['vms']),
    ('test',),
]
JOB = 'd174a571-1de3-4f20-9b82-ae80cce8fd03'
BASE = '/Projekte/vzctl'
LOG = [
    'ensure_networks       dmz, lan, containers',
    'ensure_vms            router, web, docker, host',
    'ensure_guest_utils    router, web, docker, host',
    'ensure_docker_context vzctl-edge-dmz',
]
GUEST_LOGS = '/v1/vms/edge-dmz%2Fhost/guest-services/'
JOURNAL = [
    ('info', 'Started docker.service - Docker Application Container Engine.'),
    ('info', 'API listen on /run/docker.sock'),
    ('debug', '\x1b[36mLoading containers\x1b[0m: start.'),
    ('info', 'Loading containers: done.'),
    ('warning', 'No swap limit support'),
    ('info', 'Docker daemon version=27.3.1 storage-driver=overlay2'),
    ('error', 'Handler for POST /v1.47/containers/create returned error: No such image: ghcr.io/example/web-proxy:2.4 '
              '(manifest unknown, retry after pull)'),
    ('info', 'Processing signal: reload'),
    ('info', 'Container web-proxy started'),
    ('info', 'Container postgres started'),
]
SERIAL = ['\x1b[!p\x1b]104\x07\x1b[?7h\x1b[6n\r', '[  OK  ] Reached target multi-user.target - Multi-User System.',
          'Ubuntu 24.04.5 LTS host hvc0', '', 'host login: ']


def journal_lines():
    anchor = datetime(2026, 12, 3, 10, 0, tzinfo=timezone.utc)
    return [dict(text=text, index=i, session=1, level=level, source='docker.service',
                 ts=(anchor + timedelta(seconds=3 * i)).isoformat().replace('+00:00', 'Z'))
            for i, (level, text) in enumerate(JOURNAL)]


def machines(index):
    rows = []
    for name in VMS[index]:
        state = 'stopped' if STATES[index] == 'down' else 'running'
        rows.append(dict(id=PROJECTS[index] + '/' + name, name=name, state=state))
    return rows


def payload(path, query=''):
    if path == '/v1/stacks':
        anchor = datetime(2026, 12, 3, 10, 0, tzinfo=timezone.utc)
        return {'stacks': [dict(id=name, name=name, path=f'{BASE}/{name}',
                                openedAt=(anchor - timedelta(days=i)).isoformat().replace('+00:00', 'Z'))
                           for i, name in enumerate(PROJECTS)]}
    if path == '/v1/vms':
        return {'vms': [vm for idx in range(len(PROJECTS)) for vm in machines(idx)]}
    if path == '/v1/storage':
        here, ssd = dict(location='internal', state='available'), dict(location='SSD', volume='VM-Platte', state='available')
        return {'summary': {
            'default': ssd, 'library': ssd,
            'volumes': [dict(uuid='SSD', name='VM-Platte', state='available', usable=True, free_bytes=812_000_000_000),
                        dict(uuid=None, name='Austausch', state='available', usable=False, filesystem='exfat')],
            'stacks': [dict(name=name, choice='internal' if i == 1 else 'default',
                            vms=[dict(id=vm['id'], storage=here if i == 1 else ssd) for vm in machines(i)])
                       for i, name in enumerate(PROJECTS)]}}
    if path == '/v1/jobs':
        return {'jobs': []}
    if path == '/v1/vms/edge-dmz%2Fhost':
        return dict(vm=dict(id='edge-dmz/host', state='running', resources=dict(cpus=3, memory_mib=768), roles=['docker']),
                    agent=dict(state='ready', capabilities=['exec', 'exec_tty', 'stats', 'systemd']),
                    networks=[dict(ip='10.80.2.10')], logs={'journald': ['docker.service', 'systemd-networkd-wait-online.service']})
    if path == '/v1/vms/edge-dmz%2Fhost/stats':
        return dict(cpu=dict(percent=12.5), memory=dict(used_mib=137, total_mib=768), disk=dict(read_iops=3.5, write_iops=4.5))
    if path == '/v1/stacks/edge-dmz/vm-config':
        return {'project': 'edge-dmz', 'images': ['ubuntu'], 'networks': ['dmz', 'lan', 'containers'], 'volumes': {},
                'vms': {'host': {'revision': '1', 'from': 'ubuntu', 'disk': '10G', 'cpus': 3, 'memory': '768M', 'mounts': []}}}
    if path == '/v1/vms/edge-dmz%2Fhost/systemd':
        return {'available': True}
    if path == '/v1/vms/edge-dmz%2Fhost/systemd/units' and parse_qs(query).get('type') == ['service']:
        return {'units': [
            dict(name='ssh.service', active='active', sub='running', description='OpenBSD Secure Shell server'),
            dict(name='systemd-journald.service', active='active', sub='running', description='Journal Service'),
            dict(name='cloud-final.service', active='active', sub='exited', description='Cloud-init final stage'),
            dict(name='cron.service', active='inactive', sub='dead', description='Regular background program processing daemon'),
        ]}
    if path == '/v1/vms/edge-dmz%2Fhost/logs/serial':
        return {'lines': SERIAL}
    if path == '/v1/images':
        return {'images': [dict(alias=name) for name in ('ubuntu', 'debian', 'alpine')], 'catalog': []}
    if path == '/v1/nets/default':
        return {'id': 'shared', 'name': 'shared', 'cidr': '10.80.0.0/24', 'backend': 'vmnet'}
    if path == '/v1/nets':
        return {'networks': [dict(name='shared', id='shared', cidr='10.80.0.0/24', backend='vmnet')] + [dict(name=name, id=f'edge-dmz/{name}', project='edge-dmz',
                                  cidr=f'10.80.{n}.0/24', mode='shared', backend='docker' if name == 'containers' else 'vmnet')
                             for n, name in enumerate(('dmz', 'lan', 'containers'), 1)], 'attachments': []}
    if path == '/v1/jobs/' + JOB:
        return dict(jobId=JOB, kind='stack.apply', status='running', log=LOG,
                    progress=dict(percent=68, label='Docker-Kontext wird eingerichtet'))
    for i, name in enumerate(PROJECTS):
        if path != f'/v1/stacks/{name}/status':
            continue
        sections = dict(stack={'ok': True, 'data': dict(project=name, stack_id=name + ':local',
                                                         phase=STATES[i], items=machines(i))},
                        health={'ok': True, 'data': {'summary': dict(health='ok',
                                                                    checks='skipped' if STATES[i] == 'down' else 'evaluated')}},
                        apply={'ok': True, 'data': {'journal': None, 'lease': None}})
        result = {'sections': sections}
        if name == 'picker-project':
            sections['health'] = {'ok': False, 'data': PICKER_HEALTH}
        if i == 0:
            result['activeJob'] = dict(jobId=JOB, projectId=name, projectPath=f'{BASE}/{name}',
                                       operation='apply', status='running')
            sections['ingress'] = {'ok': True, 'data': {'enabled': True, 'routes': [
                dict(host='web.svc.edge-dmz.vz.test', to='web:80', requires=['oidc'],
                     alias=dict(host='web.localhost', url='https://web.localhost')),
                dict(host='auth.svc.edge-dmz.vz.test', to='oidc:5556')]}}
        return result
    return None


class Handler(BaseHTTPRequestHandler):
    def do_GET(self):
        url = urlsplit(self.path)
        path = url.path
        if path == '/v1/events' or (path.startswith(GUEST_LOGS) and path.endswith('/api/logs/sse')):
            self.send_response(200)
            self.send_header('Content-Type', 'text/event-stream')
            self.end_headers()
            self.wfile.write(b': ready\n\n')
            if path.startswith(GUEST_LOGS):
                for line in journal_lines():
                    self.wfile.write(b'event: line\ndata: ' + json.dumps(line).encode() + b'\n\n')
            self.server.stopped.wait()
            return
        data = payload(path, url.query)
        body = json.dumps(data).encode()
        self.send_response(200 if data is not None else 404)
        self.send_header('Content-Type', 'application/json')
        self.send_header('Content-Length', str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, fmt, *args):
        pass


class Server(socketserver.ThreadingMixIn, socketserver.UnixStreamServer):
    daemon_threads = True


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('output', type=Path, help='Directory for the PNG files')
    args = parser.parse_args()
    args.output.mkdir(mode=0o700, parents=True, exist_ok=True)
    expected = [f'{page}-{theme}{suffix}.png' for page in ('dashboard', 'operations')
                for theme in ('light', 'dark') for suffix in ('', '-narrow')]
    expected += ['dashboard-light-1100.png', 'operations-dark-1100.png', 'dashboard-light-en.png',
                 'services-light-de.png', 'services-dark-en.png']
    expected += [f'{page}-{theme}.png' for page in ('vms', 'vm-live', 'vm-live-wide', 'vm-serial', 'vm-overview', 'operations-stopped', 'quick-open',
                                                    'shortcuts', 'networks', 'storage') for theme in ('light', 'dark')]
    with tempfile.TemporaryDirectory(prefix='vz-preview-', dir='/private/tmp') as state:
        with Server(str(Path(state) / 'api.sock'), Handler) as server:
            server.stopped = threading.Event()
            thread = threading.Thread(target=server.serve_forever)
            thread.start()
            try:
                env = dict(os.environ, VZCTL_DESIGN_PREVIEW_OUTPUT=str(args.output.resolve()), VZCTL_DESIGN_PREVIEW_STATE=state)
                subprocess.run(['swift', 'test', '--package-path', str(PACKAGE), '--filter', 'exportWorkspaceDesignPreviews',
                                '-Xswiftc', '-warnings-as-errors'], env=env, check=True)
                if missing := [name for name in expected if not (args.output / name).is_file()]:
                    raise RuntimeError(f'Missing design previews: {missing}')
                print(f'{len(expected)} previews rendered in {args.output.resolve()}')
            finally:
                server.stopped.set()
                server.shutdown()
                thread.join()


if __name__ == '__main__':
    main()
