#!/usr/bin/env python3
"""Seed a marked M0 lab. The tiny sealed RAW fixtures have no guest OS."""
import argparse
import fcntl
from concurrent.futures import ThreadPoolExecutor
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
    parser.add_argument('action', choices=['dataplane', 'empty', 'populate', 'probe', 'verify-solo'])
    parser.add_argument('phase', nargs='?', choices=['created', 'running', 'resized', 'stopped', 'deleted'])
    args = parser.parse_args()
    lab = args.lab.resolve()
    marker = lab / '.vzctl-native-app-lab'
    if (lab.parent != Path('/private/tmp') or not lab.name.startswith('vzn-') or lab.is_symlink()
            or lab.stat().st_uid != os.getuid() or lab.stat().st_mode & 0o077
            or marker.is_symlink() or Path(marker.read_text().strip()).resolve() != lab):
        parser.error('expected a private lab created by lab.sh')
    state = lab / 'state'
    if (args.action == 'verify-solo') != (args.phase is not None):
        parser.error('verify-solo needs an expected lifecycle phase')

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
                    gate = lab / 'edge-barrier.sock'
                    if method == 'edge.reconcile' and gate.exists():
                        with socket.socket(socket.AF_UNIX) as barrier:
                            barrier.settimeout(8)
                            barrier.connect(str(gate))
                            assert barrier.recv(1) == b'1'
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

    def rest(method, path, body=None, expected_status=None):
        args = ['/usr/bin/curl', '-qsS', '--fail-with-body', '--max-time', '10', '--noproxy', '*', '--unix-socket', str(state / 'api.sock'), '-X', method]
        if body is not None:
            args += ['-H', 'Content-Type: application/json', '--data', json.dumps(body)]
        result = subprocess.run(args + ['-w', '\n%{http_code}', 'http://localhost/v1/' + path], capture_output=True)
        data, status = result.stdout.rsplit(b'\n', 1)
        if expected_status is not None:
            assert int(status) == expected_status, (method, path, status, data)
        elif result.returncode:
            raise RuntimeError(f'{method} {path}: {data.decode()}')
        return data

    def rpc(method, params):
        with socket.socket(socket.AF_UNIX) as stream:
            stream.settimeout(4)
            stream.connect(str(state / 'vz.sock'))
            stream.sendall((json.dumps(dict(jsonrpc='2.0', id=1, method=method, params=params)) + '\n').encode())
            return json.loads(stream.makefile('rb').readline())

    def at_barrier(name, operation, while_locked):
        # The real handler is waiting for its private helper or edge fixture.
        # The competing request must finish before the first one can continue.
        gate = lab / (name + '-barrier.sock')
        with ThreadPoolExecutor(max_workers=1) as pool, socket.socket(socket.AF_UNIX) as listener:
            listener.settimeout(8)
            listener.bind(str(gate))
            listener.listen(1)
            pending = pool.submit(operation)
            try:
                barrier, _ = listener.accept()
                with barrier:
                    try:
                        while_locked()
                    finally:
                        barrier.sendall(b'1')
            finally:
                gate.unlink()
            return pending.result(timeout=10)

    def report(vm_id, value):
        # Never hand the supervisor a real user process. This PID belongs exclusively
        # to a harmless sleep started by this runner and reaped during lab teardown.
        assert vm_id in (PROJECT_VM, 'standby')
        pid = int((lab / 'stand-in.pid').read_text())
        params = dict(vm_id=vm_id, bundle=str(state / 'vms' / vm_id), pid=pid, state=value)
        response = rpc('helper.hello', params)
        if not response.get('result', {}).get('ok'):
            raise RuntimeError(response)

    def inventory():
        return json.loads(rest('GET', 'vms'))['vms']

    def protected_files():
        return {key: hashlib.sha256((state / 'vms' / key / 'vm.json').read_bytes()).hexdigest()
                for key in (PROJECT_VM, 'standby')}

    baseline = lab / 'protected-vms.json'

    def verify_events(phase):
        deadline = time.monotonic() + 5
        while True:
            frames = (lab / 'vm-state.sse').read_bytes().split(b'\n\n')[:-1]
            events = [json.loads(f[6:])['data'] for f in frames if f.startswith(b'data: ')]
            foreign = [(e['vm_id'], e['state']) for e in events if e['vm_id'] != 'solo']
            assert foreign == [(PROJECT_VM, 'running'), ('standby', 'stopped')], ('unexpected foreign events', foreign)
            solo = [e for e in events if e['vm_id'] == 'solo']
            if phase == 'created':
                assert not solo, ('unexpected lifecycle before Start', solo)
                return
            pid = int((lab / 'solo.started').read_text())
            assert all(e['pid'] == pid and Path(e['bundle']).resolve() == state / 'vms/solo' for e in solo), solo
            states = [e['state'] for e in solo]
            assert all(s in ('starting', 'running', 'stopped') for s in states), states
            if phase in ('running', 'resized'):
                assert 'stopped' not in states, ('premature stop', states)
                if 'running' in states:
                    return
            elif 'running' in states and states[-1] == 'stopped' and states.count('stopped') == 1:
                return
            if time.monotonic() >= deadline:
                raise RuntimeError(f'missing vm.state for solo after {phase}: {states}')
            time.sleep(0.05)

    def verify_solo(phase):
        protected = json.loads(baseline.read_text())
        expected = {'created': 'stopped', 'resized': 'running'}.get(phase, phase)
        deadline = time.monotonic() + 8
        while True:
            rows = inventory()
            assert [v for v in rows if v['id'] != 'solo'] == protected['rows'], ('other VM changed', rows)
            assert protected_files() == protected['files'], 'foreign manifest changed'
            os.kill(int((lab / 'stand-in.pid').read_text()), 0)
            solo = [v for v in rows if v['id'] == 'solo']
            if expected == 'deleted':
                assert not solo and not (state / 'vms/solo').exists(), 'solo still present'
                verify_events(phase)
                return
            if len(solo) == 1 and solo[0]['state'] == expected:
                break
            if time.monotonic() >= deadline:
                raise RuntimeError(f'expected solo {expected}, got {solo}')
            time.sleep(0.1)
        vm = json.loads(rest('GET', 'vms/solo'))['vm']
        assert vm['id'] == 'solo' and vm['state'] == expected and vm['pid'] == solo[0]['pid'], vm
        assert Path(vm['bundle']).resolve() == state / 'vms/solo'
        started = lab / 'solo.started'
        terminated = lab / 'solo.sigterm'
        if phase == 'created':
            assert vm['pid'] is None and not started.exists() and not terminated.exists()
        elif expected == 'running':
            pid = int(started.read_text())
            assert vm['pid'] == pid and not terminated.exists(), 'wrong helper or premature stop'
            os.kill(pid, 0)
        else:
            assert vm['pid'] is None and terminated.read_bytes() == started.read_bytes(), 'missing SIGTERM for solo'
        if phase == 'resized':
            manifest = json.loads((state / 'vms/solo/vm.json').read_text())
            for source, resources in [('REST', vm['resources']), ('manifest', manifest['resources'])]:
                assert resources['cpus'] == 2 and resources['memory_mib'] == 1536, (source, resources)
                assert resources['graphics'] is False, (source, resources)
        verify_events(phase)

    source = lab / 'project/edge-dmz/hypernetwork.config.yaml'
    if args.action == 'empty':
        rest('DELETE', 'stacks/edge-dmz')
        project = lab / 'project/picker-project'
        project.mkdir()
        (project / source.name).write_bytes(source.read_bytes().replace(b'edge-dmz', b'picker-project'))
        return
    if args.action == 'verify-solo':
        verify_solo(args.phase)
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
        verify_solo('created')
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
        def guarded(instance_id, status):
            return json.loads(rest('POST', 'vms/solo/delete-for-replacement',
                                   {'instance_id': instance_id}, expected_status=status))

        original = inspect['identity']['instance_id']
        def compete_with_start():
            assert 'mutation in progress' in guarded(original, 409)['error']['message']
            assert not (lab / 'solo.started').exists() and (vm / 'agent.token').read_bytes() == token

        at_barrier('start', lambda: rest('POST', 'vms/solo/start'), compete_with_start)
        verify_solo('running')
        def stop_condition():
            detail = json.loads(rest('GET', 'vms/solo'))
            assert detail['vm']['state'] == 'running'
            return {'instance_id': detail['identity']['instance_id'], 'pid': detail['vm']['pid'],
                    'helper_start_us': detail['vm']['helper_start_us']}

        first_run = stop_condition()
        assert guarded(original, 409)['error']['code'] == 'conflict'
        verify_solo('running')

        edit = {'cpus': 2, 'memory': '1536', 'graphics': False}
        assert json.loads(rest('PATCH', 'vms/solo', edit))['restart_required']
        verify_solo('resized')
        package = Path(__file__).resolve().parents[2] / 'apps/vzctl-macos'
        subprocess.run(['swift', 'test', '--package-path', str(package), '-Xswiftc', '-warnings-as-errors',
                        '--filter', 'replaceRunningStandaloneInLab'], check=True,
                       env={**os.environ, 'VZCTL_NATIVE_REPLACEMENT_LAB': str(lab)})
        verify_solo('stopped')
        print('Native Replace: the running helper received SIGTERM while its original bundle was intact')
        assert json.loads((vm / 'vm.json').read_text())['base']['path'] == (lab / 'two.path').read_text()
        assert (vm / 'agent.token').read_bytes() != token
        assert json.loads(rest('GET', 'vms/solo'))['vm']['resources']['cpus'] == 3
        current = json.loads((vm / 'vm.json').read_text())['identity']['instance_id']
        assert guarded(original, 409)['error']['code'] == 'conflict'

        def compete_with_delete():
            start = rpc('vm.start', {'vm_id': 'solo', 'bundle': str(vm)})
            assert 'mutation in progress' in start['error']['message'], start
            create = json.loads(rest('POST', 'vms', fields))
            assert create['status'] == 'fail' and 'cannot lock VM bundle' in str(create), create
            assert json.loads((vm / 'vm.json').read_text())['identity']['instance_id'] == current

        receipt = at_barrier('edge', lambda: guarded(current, 200), compete_with_delete)
        assert receipt['vm'] == {'id': 'solo', 'deleted': True} and receipt['identity']['instance_id'] == current
        assert not vm.exists()

        def compete_with_create():
            assert 'mutation in progress' in guarded(current, 409)['error']['message']

        created = json.loads(at_barrier('edge', lambda: rest('POST', 'vms', fields), compete_with_create))
        assert created['status'] == 'ok', created
        recreated = (vm / 'vm.json').read_bytes()
        assert json.loads(recreated)['identity']['instance_id'] != current
        assert guarded(current, 409)['error']['code'] == 'conflict'
        assert (vm / 'vm.json').read_bytes() == recreated and protected.read_bytes() == foreign
        print('Guarded delete: running and stale instances retained; direct start RPC and CLI create '
              'conflicted while deleting; concurrent create won with a fresh identity')
        rest('DELETE', 'vms/solo')
        assert not vm.exists() and protected.read_bytes() == foreign
        verify_solo('deleted')

        # Use the same name after recreation, then restart just its helper.
        def start_again():
            # Each helper writes these markers exactly once in its lifetime.
            (lab / 'solo.started').unlink()
            (lab / 'solo.sigterm').unlink()
            rest('POST', 'vms/solo/start')
            deadline = time.monotonic() + 5
            while not any(row['id'] == 'solo' and row['state'] == 'running' for row in inventory()):
                assert time.monotonic() < deadline, 'missing helper.hello after start'
                time.sleep(0.05)
            return stop_condition()

        def reject_stop(condition, status=409):
            manifest = (vm / 'vm.json').read_bytes()
            rest('POST', 'vms/solo/stop-for-replacement', condition, expected_status=status)
            assert (vm / 'vm.json').read_bytes() == manifest and protected.read_bytes() == foreign
            assert not (lab / 'solo.sigterm').exists()

        rest('POST', 'vms', fields)
        next_run = start_again()
        assert first_run['instance_id'] != next_run['instance_id']
        reject_stop(first_run)
        reject_stop({**next_run, 'instance_id': first_run['instance_id']})
        assert stop_condition() == next_run
        rest('POST', 'vms/solo/stop')
        restarted = start_again()
        assert restarted['instance_id'] == next_run['instance_id'] and restarted['helper_start_us'] != next_run['helper_start_us']
        reject_stop(next_run)
        reject_stop({**restarted, 'helper_start_us': next_run['helper_start_us']})
        reject_stop({'instance_id': restarted['instance_id'], 'pid': restarted['pid']}, 400)
        with (state / 'vm-locks/solo.lock').open() as held:
            fcntl.flock(held, fcntl.LOCK_EX)
            reject_stop(restarted)
        assert stop_condition() == restarted
        rest('POST', 'vms/solo/stop')
        assert (lab / 'solo.sigterm').read_bytes() == (lab / 'solo.started').read_bytes()
        rest('DELETE', 'vms/solo')
        print('Guarded stop: recreated instance, restarted helper, reused PID condition and busy bundle retained the running helper')

        # Inventory also supports a missing vm_id via the exact on-disk project/VM path.
        legacy = state / 'vms/legacy/solo'
        legacy.mkdir(parents=True)
        old_disk = legacy / 'dataDisk.raw'
        old_disk.write_bytes(b'legacy data')
        route = 'vms/legacy%2Fsolo/delete-for-replacement'
        manifest = legacy / 'vm.json'
        record = {'managed-by': 'vzctl', 'identity': {'instance_id': 'legacy-clone'}}
        for invalid in [dict(record, vm_id='solo'), {**record, 'managed-by': 'other'}, {'managed-by': 'vzctl'}]:
            manifest.write_text(json.dumps(invalid))
            rest('POST', route, {'instance_id': 'legacy-clone'}, expected_status=409)
            assert old_disk.read_bytes() == b'legacy data'
        manifest.write_text(json.dumps(record))
        rest('POST', route, {}, expected_status=400)
        # A legacy layout can contain both a flat VM and a project directory of the same name.
        (legacy.parent / 'vm.json').write_text(json.dumps(dict(record, vm_id='legacy')))
        rest('POST', 'vms/legacy/delete-for-replacement', {'instance_id': 'legacy-clone'}, expected_status=409)
        assert old_disk.read_bytes() == b'legacy data'
        lock = state / 'helpers' / f'legacy_solo-{fnv1a(b"legacy/solo"):x}.lock'
        with lock.open('w') as orphan:
            fcntl.flock(orphan, fcntl.LOCK_EX)
            rest('POST', route, {'instance_id': 'legacy-clone'}, expected_status=409)
            assert old_disk.read_bytes() == b'legacy data'
        result = json.loads(rest('POST', route, {'instance_id': 'legacy-clone'}, expected_status=200))
        assert result['vm']['id'] == 'legacy/solo' and not legacy.exists() and protected.read_bytes() == foreign
        print('Legacy: project/path fallback with instance ID accepted; short ID, missing instance, '
              'foreign ownership and unregistered helper lock retained the legacy disk')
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
    rows = inventory()
    assert {v['id']: v['state'] for v in rows} == {PROJECT_VM: 'running', 'standby': 'stopped'}
    baseline.write_text(json.dumps({'rows': rows, 'files': protected_files()}))


if __name__ == '__main__':
    main()
