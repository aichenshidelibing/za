#!/usr/bin/env python3
"""Offline checks; never install packages or modify the host's service files."""
import base64
import json
import os
from pathlib import Path
import shlex
import shutil
import subprocess
import tempfile
import unittest
from urllib.parse import unquote, urlsplit

SCRIPT = Path(__file__).resolve().parents[1] / "install.sh"
SHELLS = [["/bin/sh"]]
if shutil.which("busybox"):
    SHELLS.append([shutil.which("busybox"), "ash"])


class InstallerTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix="ss-bootstrap-test-")
        self.root = Path(self.temp.name)
        self.lib = self.root / "functions.sh"
        source, tail = SCRIPT.read_text().rsplit('\nmain "$@"', 1)
        assert not tail.strip()
        self.lib.write_text(source)
        self.mock("ss", "exit 0")

    def tearDown(self):
        self.temp.cleanup()

    def run_shell(self, code, *, shell=None, env=None, input_text=None, ok=True):
        # Source functions only. All writable paths used below point into this tempdir.
        prelude = f'''
. {shlex.quote(str(self.lib))}
BASE={shlex.quote(str(self.root))}
CONFIG=$BASE/config.json
STATE=$BASE/state.json
SERVICE=$BASE/init
ROTATE=$BASE/logrotate
LOGDIR=$BASE/log
STAGE=$BASE/stage
LOCK=$BASE/lock
REPOSITORIES=$BASE/repositories
mkdir -p "$STAGE" "$BASE/mock-bin"
export BASE
export PATH="$BASE/mock-bin:$PATH"
'''
        process_env = dict(os.environ)
        process_env.pop("SS_PASSWORD", None)
        if env:
            process_env.update(env)
        result = subprocess.run(
            (shell or SHELLS[0]) + ["-c", prelude + code],
            env=process_env, input=input_text, capture_output=True, text=True,
        )
        if ok:
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        else:
            self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
        return result

    def test_ask_choice_rejects_out_of_range(self):
        for shell in SHELLS:
            result = self.run_shell(
                'ask_choice "Confirm" 1 "1) Yes" "2) No"\nprintf "Choice=%s\\n" "$REPLY"\n',
                shell=shell, input_text="5\n999999999999999999999\ntext\n2\n",
            )
            self.assertIn("Choice=2", result.stdout)
            self.assertEqual(result.stdout.count("选项无效"), 3)
            self.assertEqual(result.stderr, "")

    def interactive_install_code(self):
        # Exercise the real entry point, prompts, validation, random/key generation,
        # and config output. Replace only host checks and the deployment side effects.
        return r"""
require_alpine() { printf '%s\n' "$ACTION" >> "$BASE/system-checks"; }
install_ss() {
    resolve_settings
    write_configs
    cp "$STAGE/config.json" "$BASE/result.json"
    cp "$STAGE/client.json" "$BASE/result-client.json"
}
main
"""

    def test_interactive_install_defaults_choose_random_port(self):
        for shell in SHELLS:
            result = self.run_shell(
                self.interactive_install_code(), shell=shell,
                input_text="\nserver.example.com\n\n\n\n\n1\n",
            )
            config = json.loads((self.root / "result.json").read_text())
            client = json.loads((self.root / "result-client.json").read_text())
            self.assertTrue(20000 <= config["server_port"] <= 65535)
            self.assertEqual(client["server_port"], config["server_port"])
            self.assertEqual(client["server"], "server.example.com")
            self.assertEqual(config["method"], "2022-blake3-aes-128-gcm")
            self.assertEqual(len(base64.b64decode(config["password"])), 16)
            self.assertIn("随机选择", result.stdout)
            self.assertFalse((self.root / "lock").exists())
            self.assertEqual((self.root / "system-checks").read_text().splitlines()[-2:], ["menu", "install"])

    def test_interactive_install_accepts_nat_and_algorithm_choice(self):
        for shell in SHELLS:
            self.run_shell(
                self.interactive_install_code(), shell=shell,
                input_text="1\n2001:db8::1\n23456\n34567\n::\n9\n5\n1\n",
            )
            config = json.loads((self.root / "result.json").read_text())
            client = json.loads((self.root / "result-client.json").read_text())
            self.assertEqual((config["server"], config["server_port"]), ("::", 23456))
            self.assertEqual((client["server"], client["server_port"]), ("2001:db8::1", 34567))
            self.assertEqual(config["method"], "chacha20-ietf-poly1305")

    def test_interactive_reconfigure_preserves_displayed_defaults(self):
        expected = self.existing()
        expected["method"] = "2022-blake3-aes-256-gcm"
        expected["password"] = base64.b64encode(bytes(32)).decode()
        (self.root / "config.json").write_text(json.dumps(expected))
        for shell in SHELLS:
            self.run_shell(
                self.interactive_install_code(), shell=shell,
                input_text="1\n1\n\n\n\n\n\n1\n",
            )
            self.assertEqual(json.loads((self.root / "result.json").read_text()),
                             dict(expected, mode="tcp_and_udp", timeout=300, no_delay=True))
            client = json.loads((self.root / "result-client.json").read_text())
            self.assertEqual(client["server_port"], 23456)
            self.assertEqual(client["server"], "old.example.com")

    def test_interactive_install_can_be_cancelled(self):
        code = r"""
require_alpine() { :; }
acquire_lock() { die "unexpected lock"; }
install_ss() { die "unexpected install"; }
main
"""
        for shell in SHELLS:
            result = self.run_shell(
                code, shell=shell,
                input_text="1\nserver.example.com\n\n\n\n\n5\n2\n",
            )
            self.assertIn("选项无效", result.stdout)
            self.assertIn("已取消", result.stdout)
            self.assertEqual(result.stderr, "")
        self.existing()
        for shell in SHELLS:
            result = self.run_shell(code, shell=shell, input_text="1\n\n")
            self.assertIn("已取消", result.stdout)
            self.assertFalse((self.root / "lock").exists())

    def test_interactive_menu_can_exit_without_deployment(self):
        for shell in SHELLS:
            result = self.run_shell(
                'require_alpine() { [ "$ACTION" = menu ]; }\nmain\n',
                shell=shell, input_text="5\n",
            )
            self.assertIn("已退出", result.stdout)
            self.assertFalse((self.root / "lock").exists())

    def mock(self, name, body):
        path = self.root / "mock-bin" / name
        path.parent.mkdir(exist_ok=True)
        path.write_text("#!/bin/sh\n" + body + "\n")
        path.chmod(0o755)

    def test_syntax_and_help(self):
        for shell in SHELLS:
            with self.subTest(shell=shell):
                subprocess.run(shell + ["-n", str(SCRIPT)], check=True)
                result = subprocess.run(shell + [str(SCRIPT), "--help"], capture_output=True, text=True)
                self.assertEqual(result.returncode, 0)
                self.assertIn("SS-2022", result.stdout)

    def test_argument_rejections(self):
        invalid = [
            "install --port", "install --server --force", "unknown",
            "install --port 80 --server example.com",
            "install --port 65536 --server example.com",
            "install --port 08388 --server example.com",
            "install --public-port 0 --server example.com",
            "install --method rc4-md5 --server example.com",
            "install --server https://example.com",
            "install --listen '0.0.0.0;touch /tmp/wrong' --server example.com",
            "install", "install --domain example.com",
"show --force", "status --invalid",
        ]
        for shell in SHELLS:
            for args in invalid:
                with self.subTest(shell=shell, args=args):
                    self.run_shell(f"parse_args {args}\npreflight_options\n", shell=shell, ok=False)

    def test_good_options(self):
        for shell in SHELLS:
            self.run_shell(
                "parse_args install --server 2001:db8::1 --port 23456 --public-port 34567 --listen ::\n"
                "preflight_options\n[ \"$PUBLIC_PORT\" = 34567 ]\n",
                shell=shell,
            )


    def test_2022_keys_json_and_uri(self):
        for shell in SHELLS:
            for method, size in [("2022-blake3-aes-128-gcm", 16), ("2022-blake3-aes-256-gcm", 32)]:
                # Includes +, /, = so we check percent encoding too.
                key = base64.b64encode(bytes([251, 255]) * (size // 2)).decode()
                with self.subTest(shell=shell, method=method):
                    self.run_shell(
                        f"parse_args install --server 2001:db8::1 --method {method}\n"
                        "PORT_SPECIFIED=0\nresolve_settings\nwrite_configs\n",
                        shell=shell, env={"SS_PASSWORD": key},
                    )
                    config = json.loads((self.root / "stage/config.json").read_text())
                    self.assertEqual(config["password"], key)
                    self.assertEqual(config["method"], method)
                    self.assertEqual(config["mode"], "tcp_and_udp")
                    uri = (self.root / "stage/connection.txt").read_text().splitlines()[-1]
                    parsed = urlsplit(uri)
                    self.assertEqual(parsed.hostname, "2001:db8::1")
                    self.assertGreaterEqual(parsed.port, 20000)
                    self.assertLessEqual(parsed.port, 65535)
                    self.assertEqual(parsed.port, config["server_port"])
                    self.assertEqual(unquote(parsed.password), key)
                    self.assertEqual(parsed.username, method)
                    self.assertIn("%2F", uri)
                    self.assertIn("%2B", uri)
                    subprocess.run(shell + ["-n", str(self.root / "stage/service")], check=True)

    def test_reject_invalid_2022_keys(self):
        for shell in SHELLS:
            for password in ["", "plain-password", "YWJjZA==", "A" * 22 + "==", "A" * 23 + "=", "AA==\n"]:
                # 23 A + '=' decodes to 17 bytes; 22 A + '==' is valid 16-byte zero key.
                if password == "A" * 22 + "==":
                    continue
                with self.subTest(shell=shell, password=password):
                    self.run_shell(
                        "parse_args install --server example.com\nPORT_SPECIFIED=0\nresolve_settings\n",
                        shell=shell, env={"SS_PASSWORD": password}, ok=False,
                    )
            noncanonical = "A" * 21 + "B=="
            self.run_shell(
                "parse_args install --server example.com\nPORT_SPECIFIED=0\nresolve_settings\n",
                shell=shell, env={"SS_PASSWORD": noncanonical}, ok=False,
            )

    def test_generates_right_key_length(self):
        for shell in SHELLS:
            for method, size in [("2022-blake3-aes-128-gcm", 16), ("2022-blake3-aes-256-gcm", 32)]:
                with self.subTest(shell=shell, method=method):
                    self.run_shell(
                        f"parse_args install --server example.com --method {method}\n"
                        "PORT_SPECIFIED=0\nresolve_settings\nwrite_configs\n", shell=shell,
                    )
                    config = json.loads((self.root / "stage/config.json").read_text())
                    self.assertEqual(len(base64.b64decode(config["password"], validate=True)), size)

    def test_random_port_skips_occupied_tcp_or_udp(self):
        for shell in SHELLS:
            with self.subTest(shell=shell):
                (self.root / "random-count").unlink(missing_ok=True)
                (self.root / "socket-queries").unlink(missing_ok=True)
                self.mock("openssl", '''
if [ -f "$BASE/random-count" ]; then
    printf '0000\\n'
else
    touch "$BASE/random-count"
    printf 'ffff\\n'
fi
''')
                # ffff -> 39999 is occupied; 0000 -> 20000 is free.
                self.mock("ss", '''
printf '%s\\n' "$*" >> "$BASE/socket-queries"
case "$*" in *:39999) printf 'occupied socket\\n' ;; esac
''')
                self.run_shell('select_random_port\n[ "$PORT" -eq 20000 ]\n', shell=shell)
                queries = (self.root / "socket-queries").read_text().splitlines()
                self.assertEqual(queries, ["-H -antu sport = :39999", "-H -antu sport = :20000"])

    def test_random_port_stops_on_socket_query_error(self):
        self.mock("ss", "exit 1")
        for shell in SHELLS:
            result = self.run_shell("select_random_port\n", shell=shell, ok=False)
            self.assertIn("无法检查端口占用", result.stderr)

    def test_random_port_retries_are_bounded(self):
        self.mock("openssl", "printf '0000\\n'")
        self.mock("ss", "printf 'occupied socket\\n'")
        for shell in SHELLS:
            result = self.run_shell("select_random_port\n", shell=shell, ok=False)
            self.assertIn("尝试 128 次", result.stderr)

    def test_explicit_port_bypasses_random_selection(self):
        self.mock("ss", "exit 1")
        for shell in SHELLS:
            self.run_shell(
                "parse_args install --server example.com --port 23456\n"
                "PORT_SPECIFIED=1\nresolve_settings\nwrite_configs\n", shell=shell,
            )
            config = json.loads((self.root / "stage/config.json").read_text())
            client = json.loads((self.root / "stage/client.json").read_text())
            self.assertEqual(config["server_port"], 23456)
            self.assertEqual(client["server_port"], 23456)

    def test_plain_ss_password_roundtrip(self):
        password = '中文:"backslash\\ @/#$\nnewline'
        for shell in SHELLS:
            self.run_shell(
                "parse_args install --server example.com --method chacha20-ietf-poly1305\n"
                "PORT_SPECIFIED=0\nresolve_settings\nwrite_configs\n", shell=shell,
                env={"SS_PASSWORD": password},
            )
            client = json.loads((self.root / "stage/client.json").read_text())
            self.assertEqual(client["password"], password)
            uri = (self.root / "stage/connection.txt").read_text().splitlines()[-1]
            encoded = urlsplit(uri).username
            userinfo = base64.urlsafe_b64decode(encoded + "=" * (-len(encoded) % 4)).decode()
            self.assertEqual(userinfo, "chacha20-ietf-poly1305:" + password)

    def existing(self):
        config = dict(server="::", server_port=12345, password=base64.b64encode(bytes(16)).decode(), method="2022-blake3-aes-128-gcm")
        (self.root / "config.json").write_text(json.dumps(config))
        (self.root / "state.json").write_text(json.dumps(dict(public_server="old.example.com", public_port=23456)))
        return config

    def test_repeat_requires_force(self):
        self.existing()
        for shell in SHELLS:
            self.run_shell("parse_args install --server example.com\npreflight_options\n", shell=shell, ok=False)
            self.run_shell("parse_args install --force\npreflight_options\n", shell=shell)

    def test_preserves_credentials_and_nat_settings(self):
        expected = self.existing()
        for shell in SHELLS:
            self.run_shell(
                "parse_args install --force\nPORT_SPECIFIED=0\nresolve_settings\nwrite_configs\n", shell=shell,
            )
            config = json.loads((self.root / "stage/config.json").read_text())
            for field in expected:
                self.assertEqual(config[field], expected[field])
            client = json.loads((self.root / "stage/client.json").read_text())
            self.assertEqual(client["server_port"], 23456)
            self.assertEqual(client["server"], "old.example.com")

    def test_new_port_follows_local_unless_explicit_public(self):
        self.existing()
        for shell in SHELLS:
            self.run_shell(
                "parse_args install --force --port 34567\nPORT_SPECIFIED=1\nresolve_settings\nwrite_configs\n", shell=shell,
            )
            client = json.loads((self.root / "stage/client.json").read_text())
            self.assertEqual(client["server_port"], 34567)
            self.run_shell(
                "parse_args install --force --port 34567 --public-port 45678\n"
                "PORT_SPECIFIED=1\nresolve_settings\nwrite_configs\n", shell=shell,
            )
            client = json.loads((self.root / "stage/client.json").read_text())
            self.assertEqual(client["server_port"], 45678)

    def test_changing_method_generates_new_key(self):
        old = self.existing()
        for shell in SHELLS:
            self.run_shell(
                "parse_args install --force --method 2022-blake3-aes-256-gcm\n"
                "PORT_SPECIFIED=0\nresolve_settings\nwrite_configs\n", shell=shell,
            )
            config = json.loads((self.root / "stage/config.json").read_text())
            self.assertNotEqual(config["password"], old["password"])
            self.assertEqual(len(base64.b64decode(config["password"])), 32)

    def test_cleanup_rolls_back_existing_files_and_restarts(self):
        for shell in SHELLS:
            with self.subTest(shell=shell):
                originals = {name: f"original {name}\n" for name in ["config.json", "state.json", "init", "logrotate", "connection.txt", "client.json"]}
                for name, contents in originals.items():
                    (self.root / name).write_text(contents)
                self.mock("rc-service", 'printf "%s\\n" "$*" >> "$BASE/service-events"')
                self.mock("rc-update", 'printf "%s\\n" "$*" >> "$BASE/service-events"')
                result = self.run_shell('''
BACKUP=$BASE/backup
mkdir -p "$BACKUP"
snapshot_one "$CONFIG" config.json
snapshot_one "$STATE" state.json
snapshot_one "$SERVICE" service
snapshot_one "$ROTATE" logrotate
snapshot_one "$BASE/connection.txt" connection.txt
snapshot_one "$BASE/client.json" client.json
printf 'bad' > "$CONFIG"
printf 'bad' > "$SERVICE"
printf 'bad' > "$BASE/connection.txt"
WAS_RUNNING=1
WAS_ENABLED=1
ROLLBACK=1
trap cleanup EXIT
exit 17
''', shell=shell, ok=False)
                self.assertEqual(result.returncode, 17)
                for name, contents in originals.items():
                    self.assertEqual((self.root / name).read_text(), contents)
                events = (self.root / "service-events").read_text()
                self.assertIn("ss-bootstrap stop", events)
                self.assertIn("ss-bootstrap start", events)
                self.assertFalse((self.root / "stage").exists())

    def test_failed_first_install_removes_partial_configuration(self):
        for shell in SHELLS:
            self.mock("rc-service", ':')
            self.mock("rc-update", 'printf "%s\\n" "$*" > "$BASE/rc-update-events"')
            result = self.run_shell('''
BACKUP=$BASE/empty-backup
mkdir -p "$BACKUP"
printf bad > "$CONFIG"
printf bad > "$SERVICE"
ROLLBACK=1
WAS_RUNNING=0
WAS_ENABLED=0
trap cleanup EXIT
exit 9
''', shell=shell, ok=False)
            self.assertEqual(result.returncode, 9)
            self.assertFalse((self.root / "config.json").exists())
            self.assertFalse((self.root / "init").exists())
            self.assertIn("del ss-bootstrap default", (self.root / "rc-update-events").read_text())

    def test_snapshot_rejects_symlink(self):
        (self.root / "config.json").symlink_to(self.root / "stage")
        self.run_shell('BACKUP=$BASE\nsnapshot_one "$CONFIG" config.json\n', ok=False)

    def test_lock_does_not_remove_another_owners_lock(self):
        for shell in SHELLS:
            (self.root / "lock").mkdir(exist_ok=True)
            (self.root / "lock/pid").write_text("123456")
            self.run_shell("trap cleanup EXIT\nacquire_lock\n", shell=shell, ok=False)
            self.assertEqual((self.root / "lock/pid").read_text(), "123456")
            shutil.rmtree(self.root / "lock")
            self.run_shell("trap cleanup EXIT\nacquire_lock\n", shell=shell)
            self.assertFalse((self.root / "lock").exists())

    def test_health_requires_ssserver_tcp_and_udp(self):
        for shell in SHELLS:
            for tcp, udp, service in [(0, 0, 0), (1, 0, 0), (0, 1, 0), (1, 1, 1), (1, 1, 0)]:
                with self.subTest(shell=shell, tcp=tcp, udp=udp, service=service):
                    self.mock("rc-service", f"exit {service}")
                    self.run_shell(f'''
PORT=8388
ss() {{
    case "$*" in
        *-lntp*) [ {tcp} -eq 0 ] || printf 'LISTEN users:(("ssserver",pid=1,fd=1))\\n' ;;
        *-lnup*) [ {udp} -eq 0 ] || printf 'UNCONN users:(("ssserver",pid=1,fd=2))\\n' ;;
    esac
}}
service_healthy
''', shell=shell, ok=(tcp == 1 and udp == 1 and service == 0))

    def test_repository_versions_and_community(self):
        for shell in SHELLS:
            for series in ["3.21", "3.22", "3.23"]:
                for enabled in [False, True]:
                    with self.subTest(shell=shell, series=series, enabled=enabled):
                        repos = f"# comment\nhttps://mirror.example/alpine/v{series}/main"
                        if enabled:
                            repos += f"\nhttps://mirror.example/alpine/v{series}/community\n"
                        (self.root / "repositories").write_text(repos)
                        self.mock("apk", 'printf "%s\\n" "$*" >> "$BASE/apk-events"')
                        self.run_shell(f'''
SERIES={series}
trap cleanup EXIT
acquire_lock
prepare_repositories
prepare_repositories
''', shell=shell)
                        final = (self.root / "repositories").read_text()
                        self.assertEqual(final.count(f"/v{series}/community"), 1)
                        self.assertFalse((self.root / "lock").exists())

    def test_repository_rejects_mixed_or_missing_sources(self):
        for repos in [
            "https://mirror.example/alpine/edge/main\n",
            "https://mirror.example/alpine/v3.22/main\n",
            "https://mirror.example/alpine/v3.21/main\nhttps://mirror.example/alpine/v3.22/community\n",
            "# https://mirror.example/alpine/v3.21/main\n",
        ]:
            (self.root / "repositories").write_text(repos)
            self.mock("apk", 'printf invoked > "$BASE/apk-invoked"')
            (self.root / "apk-invoked").unlink(missing_ok=True)
            self.run_shell("SERIES=3.21\nprepare_repositories\n", ok=False)
            self.assertEqual((self.root / "repositories").read_text(), repos)
            self.assertFalse((self.root / "apk-invoked").exists())



if __name__ == "__main__":
    unittest.main(verbosity=2)
