#!/usr/bin/env python3
"""离线功能测试：不拉取镜像，不访问 Docker 服务，不安装主机软件。

运行：python3 -m unittest discover -s tests -v
"""
import base64
import fcntl
import http.server
import json
import os
from pathlib import Path
import shutil
import socket
import subprocess
import tarfile
import tempfile
import threading
import unittest

HERE = Path(__file__).resolve().parent
SCRIPT = HERE.parent / 'komga.sh'


class ScriptTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory(prefix='komga-offline-')
        self.root = Path(self.tmp.name)
        self.install = self.root / 'installation with spaces'
        self.bin = self.root / 'bin'
        self.bin.mkdir()
        shutil.copy(HERE / 'mock_docker.py', self.bin / 'docker')
        (self.bin / 'docker').chmod(0o700)
        self.state_path = self.root / 'docker.json'
        self.state_path.write_text(json.dumps({'containers': {}, 'events': [], 'images': {
            'gotson/komga:1.0.0': 'sha256:old', 'gotson/komga:2.0.0': 'sha256:new'}}))
        self.env = dict(os.environ, PATH=str(self.bin) + os.pathsep + os.environ['PATH'],
                        KOMGA_TEST_SCRIPT=str(SCRIPT), KOMGA_TEST_STATE=str(self.state_path),
                        KOMGA_TEST_PROBE=str(HERE / 'mock_probe.py'))
        self.env.pop('DOCKER_HOST', None)

    def tearDown(self):
        self.tmp.cleanup()

    def state(self):
        return json.loads(self.state_path.read_text())

    def change_state(self, **changes):
        state = self.state()
        state.update(changes)
        self.state_path.write_text(json.dumps(state))

    def command(self, *args, success=True):
        result = subprocess.run(['bash', str(HERE / 'runner.sh'), *args, '--dir', str(self.install)],
                                env=self.env, capture_output=True, text=True, timeout=60)
        if success:
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        else:
            self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
        return result

    def helper(self, *args, success=True, extra_env=None):
        result = subprocess.run(['bash', '-c', 'source "$1"; shift; helper "$@"',
                                 '_', str(SCRIPT), *map(str, args)],
                                env=dict(self.env, **(extra_env or {})), capture_output=True,
                                text=True, timeout=30)
        if success:
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        else:
            self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
        return result

    def install_service(self):
        return self.command('install', '--yes', '--version', '1.0.0')

    def config(self):
        return json.loads((self.install / 'install.json').read_text())

    def main_container(self):
        return self.state()['containers'][self.config()['container']]

    def prep_update(self):
        self.install_service()
        (self.install / 'config' / 'database.sqlite').write_text('original database')

    def assert_old_restored(self, running=True):
        self.assertEqual(self.main_container()['image'], 'sha256:old')
        self.assertEqual(self.main_container()['running'], running)
        self.assertEqual(self.config()['version'], '1.0.0')
        self.assertEqual((self.install / 'config' / 'database.sqlite').read_text(), 'original database')
        self.assertEqual(len(self.state()['containers']), 1)

    def test_install_private_claim_then_publish_and_secret_permissions(self):
        self.install_service()
        config = self.config()
        self.assertTrue(config['initialized'])
        self.assertTrue(self.main_container()['running'])
        state = self.state()
        creates = [e for e in state['events'] if e[0] == 'create']
        self.assertEqual(len(creates), 2)
        self.assertTrue(creates[0][creates[0].index('--publish')+1].startswith('127.0.0.1:'))
        self.assertTrue(creates[1][creates[1].index('--publish')+1].startswith('0.0.0.0:'))
        claim_index = next(i for i,e in enumerate(state['events']) if e[:2] == ['probe', 'claim'])
        self.assertLess(claim_index, state['events'].index(creates[1]))
        credentials = json.loads((self.install / 'credentials.json').read_text())
        self.assertGreaterEqual(len(credentials['password']), 24)
        self.assertIn('@komga.local', credentials['email'])
        self.assertNotIn(credentials['password'], json.dumps(state['events']))
        for name in ('install.json', 'credentials.json'):
            self.assertEqual((self.install / name).stat().st_mode & 0o777, 0o600)
        self.assertEqual(self.install.stat().st_mode & 0o777, 0o700)

    def test_failed_claim_never_publishes_and_start_can_retry(self):
        self.change_state(failure='claim')
        self.command('install', '--yes', '--version', '1.0.0', success=False)
        self.assertFalse(self.config()['initialized'])
        name = self.config()['container']
        self.assertNotIn(name, self.state()['containers'])
        self.assertFalse(self.state()['containers'][name + '-setup']['running'])
        creates = [e for e in self.state()['events'] if e[0] == 'create']
        self.assertEqual(len(creates), 1)
        self.assertIn('127.0.0.1:', creates[0][creates[0].index('--publish')+1])
        creds = (self.install / 'credentials.json').read_text()
        self.change_state(failure=None)
        self.command('start')
        self.assertTrue(self.config()['initialized'])
        self.assertTrue(self.main_container()['running'])
        self.assertEqual((self.install / 'credentials.json').read_text(), creds)

    def test_failed_setup_health_never_publishes(self):
        self.change_state(failure='setup-health')
        self.command('install', '--yes', '--version', '1.0.0', success=False)
        self.assertFalse(self.config()['initialized'])
        self.assertTrue(all(c['bind'] == '127.0.0.1' and not c['running']
                            for c in self.state()['containers'].values()))

    def test_permission_failure_has_no_state_or_public_container_and_can_retry(self):
        self.change_state(failure='permissions')
        self.command('install', '--yes', '--version', '1.0.0', success=False)
        self.assertFalse((self.install / 'install.json').exists())
        self.assertFalse((self.install / 'credentials.json').exists())
        self.assertFalse(self.state()['containers'])
        self.change_state(failure=None)
        self.install_service()
        self.assertTrue(self.config()['initialized'])

    def test_existing_unmanaged_config_is_preserved(self):
        config_dir = self.install / 'config'
        config_dir.mkdir(parents=True)
        database = config_dir / 'database.sqlite'
        database.write_text('precious preexisting database')
        self.command('install', '--yes', '--version', '1.0.0', success=False)
        self.assertEqual(database.read_text(), 'precious preexisting database')
        self.assertFalse(self.state()['containers'])

    def test_missing_container_recreated_from_pinned_image(self):
        self.prep_update()
        self.change_state(containers={})
        self.command('start')
        self.assert_old_restored()

    def test_host_listening_port_rejected(self):
        with socket.socket() as listener:
            listener.bind(('127.0.0.1', 0))
            listener.listen()
            result = self.helper('port', listener.getsockname()[1], success=False)
        self.assertIn('端口', result.stderr)

    def test_docker_published_port_rejected_even_without_listener(self):
        self.change_state(containers={'external': {'running': True, 'port': 25873}})
        self.helper('port', 25873, success=False)

    def test_random_port_free_and_input_validation(self):
        port = int(self.helper('port', 'random').stdout)
        self.assertGreaterEqual(port, 20000)
        self.assertLessEqual(port, 60000)
        with socket.socket() as listener:
            listener.bind(('0.0.0.0', port))
        for value in ('abc', '0', '1023', '65536', '22;touch /tmp/unwanted'):
            self.helper('port', value, success=False)

    def test_successful_update_keeps_cold_backup_and_replaces_image(self):
        self.prep_update()
        self.command('update', '--version', '2.0.0')
        self.assertEqual(self.config()['version'], '2.0.0')
        self.assertEqual(self.main_container()['image'], 'sha256:new')
        self.assertTrue(self.main_container()['running'])
        self.assertEqual(len(self.state()['containers']), 1)
        self.assertEqual((self.install / 'config' / 'database.sqlite').read_text(), 'migrated database')
        archives = list((self.install / 'backups').glob('*.tar.gz'))
        self.assertEqual(len(archives), 1)
        with tarfile.open(archives[0]) as archive:
            self.assertEqual(archive.extractfile('config/database.sqlite').read(), b'original database')
            self.assertEqual(json.load(archive.extractfile('install.json'))['version'], '1.0.0')
        events = self.state()['events']
        pull_idx = next(i for i,e in enumerate(events) if e == ['pull', 'gotson/komga:2.0.0'])
        stop_idx = next(i for i,e in enumerate(events[pull_idx+1:], pull_idx+1) if e[0] == 'stop')
        self.assertLess(pull_idx, stop_idx)

    def test_health_failure_restores_database_image_and_running_state(self):
        self.prep_update()
        self.change_state(failure='health')
        self.command('update', '--version', '2.0.0', success=False)
        self.assert_old_restored()
        failed = list((self.install / 'backups').glob('failed-config-*'))
        self.assertEqual(len(failed), 1)
        self.assertEqual((failed[0] / 'database.sqlite').read_text(), 'migrated database')

    def test_create_and_start_failures_restore_old_image(self):
        self.prep_update()
        for failure in ('create-new', 'start-new'):
            with self.subTest(failure=failure):
                self.change_state(failure=failure)
                self.command('update', '--version', '2.0.0', success=False)
                self.assert_old_restored()

    def test_backup_failure_restarts_previous_running_container(self):
        self.prep_update()
        (self.install / 'credentials.json').unlink()
        self.command('backup', success=False)
        self.assert_old_restored()

    def test_update_backup_failure_does_not_replace_container(self):
        self.prep_update()
        (self.install / 'credentials.json').unlink()
        self.command('update', '--version', '2.0.0', success=False)
        self.assert_old_restored()

    def test_pull_failure_has_no_downtime(self):
        self.prep_update()
        before = len(self.state()['events'])
        self.change_state(failure='pull')
        self.command('update', '--version', '2.0.0', success=False)
        self.assert_old_restored()
        self.assertFalse(any(e[0] == 'stop' for e in self.state()['events'][before:]))

    def test_stopped_service_stays_stopped_on_update_success(self):
        self.prep_update()
        self.command('stop')
        self.command('update', '--version', '2.0.0')
        self.assertEqual(self.main_container()['image'], 'sha256:new')
        self.assertFalse(self.main_container()['running'])

    def test_stopped_service_stays_stopped_on_update_failure(self):
        self.prep_update()
        self.command('stop')
        self.change_state(failure='health')
        self.command('update', '--version', '2.0.0', success=False)
        self.assert_old_restored(running=False)

    def test_same_image_update_has_no_downtime(self):
        self.prep_update()
        before = len(self.state()['events'])
        self.command('update', '--version', '1.0.0')
        self.assert_old_restored()
        self.assertFalse(any(e[0] == 'stop' for e in self.state()['events'][before:]))

    def test_directory_lock_prevents_concurrent_management(self):
        self.install_service()
        with (self.install / '.komga.lock').open('a') as lock:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
            result = self.command('update', '--version', '2.0.0', success=False)
        self.assertIn('其他管理操作', result.stderr)

    def test_unowned_container_is_not_stopped(self):
        self.prep_update()
        state = self.state()
        state['containers'][self.config()['container']]['owner'] = '/another/installation'
        self.change_state(containers=state['containers'])
        before = len(self.state()['events'])
        self.command('update', '--version', '2.0.0', success=False)
        self.assertFalse(any(e[0] in ('stop', 'rename', 'rm') for e in self.state()['events'][before:]))

    def test_invalid_account_and_version_inputs(self):
        for email in ('admin', 'hello@example.com\r\nX-Test: value', '中文@example.com',
                      'admin@exam:ple.com', 'admin@exam\x01ple.com', 'admin@example.com\x7f'):
            self.helper('email', email, success=False)
        self.helper('email', 'admin+alias@example.com')
        for version in ('latest', 'v1.0.0-beta', '1.0', '1.0.0;anything'):
            self.helper('version', version, success=False)
        self.assertEqual(self.helper('version', 'v1.2.3').stdout.strip(), '1.2.3')

    def test_unsafe_mount_paths_rejected(self):
        for path in ('/', '/tmp/comma,path', '/tmp/colon:path', '/tmp/line\nbreak', '/tmp/double"quote'):
            self.helper('path', path, success=False)
        self.assertEqual(self.helper('path', self.root / 'safe path with spaces').stdout.strip(),
                         str(self.root / 'safe path with spaces'))

    def test_real_claim_headers_basic_auth_and_health(self):
        requests = []
        credentials = {'email': 'test@example.org', 'password': 'very:$long!pass phrase'}
        claimed = [False]
        class Handler(http.server.BaseHTTPRequestHandler):
            def log_message(self, *args):
                pass
            def do_POST(self):
                requests.append((self.command, self.path, dict(self.headers)))
                if self.path != '/api/v1/claim':
                    self.send_error(404)
                    return
                claimed[0] = True
                self.send_response(204)
                self.end_headers()
            def do_GET(self):
                requests.append((self.command, self.path, dict(self.headers)))
                if self.path == '/api/v1/claim':
                    data = {'isClaimed': claimed[0]}
                elif self.path == '/api/v2/users/me':
                    data = {'email': credentials['email']}
                elif self.path == '/actuator/health':
                    data = {'status': 'UP'}
                else:
                    self.send_error(404)
                    return
                body = json.dumps(data).encode()
                self.send_response(200)
                self.send_header('Content-Length', str(len(body)))
                self.end_headers()
                self.wfile.write(body)
        with http.server.ThreadingHTTPServer(('127.0.0.1', 0), Handler) as server:
            thread = threading.Thread(target=server.serve_forever, daemon=True)
            thread.start()
            try:
                creds = self.root / 'credentials.json'
                creds.write_text(json.dumps(credentials))
                port = server.server_address[1]
                self.helper('claim', creds, port, extra_env={'HTTP_PROXY': 'http://127.0.0.1:1'})
                self.helper('ready', port)
                self.helper('claim', creds, port)
            finally:
                server.shutdown()
                thread.join(timeout=3)
        posts = [r for r in requests if r[0] == 'POST']
        self.assertEqual(len(posts), 1, '重试不得重新认领已有管理员')
        self.assertEqual(posts[0][2]['X-Komga-Email'], credentials['email'])
        self.assertEqual(posts[0][2]['X-Komga-Password'], credentials['password'])
        auth = next(r[2]['Authorization'] for r in requests if r[1] == '/api/v2/users/me')
        self.assertEqual(base64.b64decode(auth.removeprefix('Basic ')).decode(),
                         credentials['email'] + ':' + credentials['password'])


if __name__ == '__main__':
    unittest.main()
