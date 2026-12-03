#!/usr/bin/env python3
"""Seed a marked M0 lab. The tiny sealed RAW fixtures have no guest OS."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import socket
import socketserver
import threading
import subprocess
import time


PROJECT_VM = 'project-1/solo'
GUEST_STATS = {'cpu': {'percent': 12.5}, 'memory': {'used_mib': 137, 'total_mib': 768},
               'disk': {'read_iops': 3.5, 'write_iops': 4.5}}


def fnv1a(data):
    value = 0xcbf29ce484222325
    for byte in data:
        value = ((value ^ byte) * 0x100000001b3) & 0xffffffffffffffff
    return value


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('lab', type=Path)
    parser.add_argument('action', choices=['dataplane', 'empty', 'populate', 'probe', 'running', 'stopped'])
    args = parser.parse_args()
    lab = args.lab.resolve()
    marker = lab / '.vzctl-native-app-lab'
    if (lab.parent != Path('/private/tmp') or not lab.name.startswith('vzn-') or lab.is_symlink()
            or lab.stat().st_uid != os.getuid() or lab.stat().st_mode & 0o077
            or marker.is_symlink() or Path(marker.read_text().strip()).resolve() != lab):
        parser.error('expected a private lab created by lab.sh')
    state = lab / 'state'

    if args.action == 'dataplane':
        # The real supervisor persists desired network and edge state. Only the
        # macOS vmnet, edge and the one guest helper each have a private UDS.
        class Responder(socketserver.StreamRequestHandler):
            def handle(self):
                request = json.loads(self.rfile.readline(1024 * 1024))
                params = request.get('params', {})
                method = request['method']
                if method == 'net.acquire':
                    result = {**params, 'gateway': params['cidr'].split('/')[0]}
                elif method == 'net.list':
                    result = {'networks': []}
                elif method in ('net.release', 'edge.reconcile'):
                    result = {'ok': True}
                else:
                    self.wfile.write((json.dumps({'jsonrpc': '2.0', 'id': request['id'],
                                                  'error': {'code': -32601, 'message': 'unsupported fixture call'}}) + '\n').encode())
                    return
                self.wfile.write((json.dumps({'jsonrpc': '2.0', 'id': request['id'], 'result': result}) + '\n').encode())

        class Guest(socketserver.StreamRequestHandler):
            def handle(self):
                request = json.loads(self.rfile.readline(1024 * 1024))
                methods = {'agent.health': {'status': 'ok'},
                           'agent.version': {'agent_version': 'workspace-lab', 'capabilities': ['stats']},
                           'agent.report_ip': {'interfaces': []},
                           'agent.services.list': {'services': []},
                           'agent.stats': GUEST_STATS}
                result = methods.get(request['method'])
                reply = {'result': result} if result is not None else {
                    'error': {'code': -32601, 'message': 'unsupported guest fixture call'}}
                self.wfile.write((json.dumps({'jsonrpc': '2.0', 'id': request['id'], **reply}) + '\n').encode())

        helpers = state / 'helpers'
        helpers.mkdir(exist_ok=True)
        helper = helpers / f'{fnv1a(PROJECT_VM.encode()):x}.sock'
        with socketserver.UnixStreamServer(str(helper), Guest) as guest, \
                socketserver.UnixStreamServer(str(state / 'net.sock'), Responder) as net, \
                socketserver.UnixStreamServer(str(state / 'edge.sock'), Responder) as edge:
            threading.Thread(target=guest.serve_forever, daemon=True).start()
            threading.Thread(target=net.serve_forever, daemon=True).start()
            edge.serve_forever()
        return

    def rest(method, path, body=None):
        args = ['/usr/bin/curl', '-qsS', '--fail-with-body', '--max-time', '10', '--noproxy', '*', '--unix-socket', str(state / 'api.sock'), '-X', method]
        if body is not None:
            args += ['-H', 'Content-Type: application/json', '--data', json.dumps(body)]
        result = subprocess.run(args + ['http://localhost/v1/' + path], stdout=subprocess.PIPE, check=False)
        if result.returncode:
            raise RuntimeError(f'{method} {path}: {result.stdout.decode()}')
        return result.stdout

    def report(vm_id, value):
        # Never hand the supervisor a real user process. This PID belongs exclusively
        # to a harmless sleep started by this runner and reaped during lab teardown.
        pid = int((lab / ('solo.pid' if vm_id == 'solo' else 'stand-in.pid')).read_text())
        params = dict(vm_id=vm_id, bundle=str(state / 'vms' / vm_id), pid=pid, state=value)
        with socket.socket(socket.AF_UNIX) as rpc:
            rpc.settimeout(4)
            rpc.connect(str(state / 'vz.sock'))
            rpc.sendall((json.dumps(dict(jsonrpc='2.0', id=1, method='helper.hello', params=params)) + '\n').encode())
            response = json.loads(rpc.makefile('rb').readline())
            if not response.get('result', {}).get('ok'):
                raise RuntimeError(response)

    source = lab / 'project/edge-dmz/hypernetwork.config.yaml'
    if args.action == 'empty':
        rest('DELETE', 'stacks/edge-dmz')
        project = lab / 'project/picker-project'
        project.mkdir()
        (project / source.name).write_bytes(source.read_bytes().replace(b'edge-dmz', b'picker-project'))
        return
    if args.action in ('running', 'stopped'):
        report('solo', args.action)
        return
    if args.action == 'probe':
        # This path is suitable for a machine without an interactive desktop.
        registry = json.loads(rest('GET', 'stacks'))['stacks']
        assert len(registry) == 6 and len(json.loads(rest('GET', 'images'))['images']) == 2
        vms = json.loads(rest('GET', 'vms'))['vms']
        assert len(vms) == 2 and sum(vm['state'] == 'running' for vm in vms) == 1
        assert {vm['id'] for vm in vms} == {PROJECT_VM, 'standby'}
        status = json.loads(rest('GET', 'stacks/project-1/status'))['sections']['stack']['data']
        assert status['project'] == 'project-1'
        declared = {item['id'] for item in status['items']}
        assert {PROJECT_VM, 'project-1/router'} <= declared
        assert 'standby' not in declared
        target = 'vms/project-1%2Fsolo'
        detail = json.loads(rest('GET', target))
        assert detail['vm']['id'] == PROJECT_VM and detail['vm']['state'] == 'running'
        assert detail['vm']['resources'] == {'cpus': 3, 'memory_mib': 768}
        assert detail['agent']['state'] == 'ready' and 'stats' in detail['agent']['capabilities']
        assert [network['ip'] for network in detail['networks']] == ['10.230.3.23']
        assert json.loads(rest('GET', target + '/stats')) == GUEST_STATS
        print('Private VM routes: project-1/solo running, ready, 3 vCPU/768 MiB, 10.230.3.23; '
              '12.5% CPU, 137/768 MiB, 3.5/4.5 IOPS over the private guest socket')
        project = lab / 'project/picker-project'
        yaml = project / source.name
        original = yaml.read_bytes()
        rest('POST', 'stacks', dict(id='probe-picker', name=project.name, path=str(project)))
        rest('DELETE', 'stacks/probe-picker')
        assert json.loads(rest('GET', 'stacks'))['stacks'] == registry and yaml.read_bytes() == original
        protected = state / 'vms/project-1/solo/vm.json'
        foreign = protected.read_bytes()
        vm = state / 'vms/solo'
        base = (lab / 'one.path').read_text()
        fields = {'id': 'solo', 'from': base, 'diskGib': 1, 'cpus': 2, 'memory': '1024'}
        rest('POST', 'vms', fields)
        metadata = json.loads((vm / 'vm.json').read_text())
        assert metadata['base']['path'] == base and metadata['disks']['root']['clone'] == 'linked'
        assert (vm / 'cidata.iso').stat().st_size > 0
        token = (vm / 'agent.token').read_bytes()
        inspect = json.loads(rest('GET', 'vms/solo'))
        assert {n['ip'] for n in inspect['networks']} == {'10.230.1.10', '10.230.2.10'}
        share = str(lab / 'project')
        rest('POST', 'vms/solo/mounts', dict(source=share, target='/mnt/src', tag='src', readOnly=True))
        mounted, = json.loads(rest('GET', 'vms/solo/mounts'))['mounts']
        assert mounted['read_only'] and mounted['source'] == share and mounted['target'] == '/mnt/src'
        rest('DELETE', 'vms/solo/mounts/src')
        assert not json.loads(rest('GET', 'vms/solo/mounts'))['mounts']
        report('solo', 'running')
        assert json.loads(rest('PATCH', 'vms/solo', {'memory': '1536'}))['restart_required']
        report('solo', 'stopped')
        assert json.loads(rest('GET', 'vms/solo'))['vm']['resources']['memory_mib'] == 1536
        replacement = dict(fields, **{'from': (lab / 'two.path').read_text(), 'cpus': 3})
        assert json.loads(rest('POST', 'vms/solo/check-replacement', replacement))['vm_id'] == 'solo'
        rest('DELETE', 'vms/solo')
        rest('POST', 'vms', replacement)
        assert json.loads((vm / 'vm.json').read_text())['base']['path'] == replacement['from']
        assert (vm / 'agent.token').read_bytes() != token
        assert json.loads(rest('GET', 'vms/solo'))['vm']['resources']['cpus'] == 3
        rest('DELETE', 'vms/solo')
        assert not vm.exists() and protected.read_bytes() == foreign
        print('Private REST/CLI: registry + retained YAML, 6/2/1/2 inventory, both addresses, linked clone + ISO, RO mount, 1536 MiB + restart_required, preflight + fresh replacement + delete; sibling unchanged')
        return
    rest('PUT', 'nets/default', dict(name='fixture-default', cidr='10.230.0.0/24'))
    for number in (1, 2):
        name = f'fixture-{number}'
        rest('POST', 'nets', dict(name=name, cidr=f'10.230.{number}.0/24', nat_egress=False))
        rest('POST', f'nets/{name}/attach', dict(vm_id='solo', ip=f'10.230.{number}.10'))
    rest('POST', 'nets', dict(name='fixture-project', project='project-1', cidr='10.230.3.0/24', nat_egress=False))
    rest('POST', 'nets/fixture-project/attach', dict(vm_id=PROJECT_VM, project='project-1', ip='10.230.3.23'))
    for n in range(1, 7):
        name = f'project-{n}'
        folder = lab / 'project' / name
        folder.mkdir()
        config = source.read_bytes().replace(b'edge-dmz', name.encode())
        if n == 1:
            config = config.replace(b'\n    host:\n', b'\n    solo:\n')
        (folder / source.name).write_bytes(config)
        rest('POST', 'stacks', dict(id=name, name=name, path=str(folder)))
        # Registry timestamps have second precision; each row needs a unique recency.
        if n < 6:
            time.sleep(1.05)
    images = state / 'images'
    (images / 'objects').mkdir(parents=True, exist_ok=True)
    (images / 'aliases').mkdir(exist_ok=True)
    for key in ('one', 'two'):
        content = f'native-app-lab-{key}'.encode()
        sha = hashlib.sha256(content).hexdigest()
        raw = images / 'objects' / (sha + '.raw')
        raw.write_bytes(content)
        raw.chmod(0o400)
        fnv = fnv1a(os.fsencode(raw))
        (images / f'{sha}-{fnv:016x}.sealed.json').write_text(json.dumps({
            'apiVersion': 'vzctl.dev/image-seal/v1', 'sealed': True, 'source_path': str(raw), 'format': 'raw'}))
        (images / 'aliases' / (key + '.json')).write_text(json.dumps({
            'apiVersion': 'vzctl.dev/image-alias/v1', 'canonical_alias': key, 'aliases': [key],
            'image': {'path': 'objects/' + raw.name, 'format': 'raw', 'sha256': sha}}))
        (lab / (key + '.path')).write_text(str(raw))
    for vm_id, vm_state in [(PROJECT_VM, 'running'), ('standby', 'stopped')]:
        bundle = state / 'vms' / vm_id
        bundle.mkdir(parents=True)
        metadata = {'vm_id': vm_id, 'managed-by': 'native-app-lab'}
        if vm_id == PROJECT_VM:
            metadata['resources'] = {'cpus': 3, 'memory_mib': 768}
        (bundle / 'vm.json').write_text(json.dumps(metadata))
        report(vm_id, vm_state)


if __name__ == '__main__':
    main()
