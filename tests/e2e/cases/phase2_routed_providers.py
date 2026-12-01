"""Offline multi-provider CLI E2E: two HTTP fixtures, isolated credentials, fail closed."""
from __future__ import annotations

import json
from pathlib import Path
import subprocess
import threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

from harness import REPO_ROOT, TargetConfig, TestCase, make_temp_workspace, sanitized_env


def mixed_provider_run(cfg: TargetConfig) -> None:
    if cfg.is_self_test:
        return
    calls: list[tuple[str, str, str]] = []

    class Fixture(BaseHTTPRequestHandler):
        def log_message(self, *_args: object) -> None:
            pass

        def do_POST(self) -> None:
            raw = self.rfile.read(int(self.headers['content-length']))
            body = json.loads(raw)
            gemini = 'generateContent' in self.path
            credential = self.headers.get('x-goog-api-key') if gemini else self.headers.get('Authorization')
            model = 'gemini-2.5-flash' if gemini else body.get('model', '')
            calls.append((self.path, credential or '', model))
            if (gemini and credential != 'fake-key-a') or (not gemini and credential != 'Bearer fake-key-b'):
                self.send_response(401)
                self.end_headers()
                return
            if gemini:
                response = {'candidates': [{'content': {'parts': [{'text': 'Gemini fixture'}]}, 'finishReason': 'STOP'}],
                            'usageMetadata': {'promptTokenCount': 10, 'candidatesTokenCount': 5, 'totalTokenCount': 15}}
            else:
                response = {'choices': [{'message': {'role': 'assistant', 'content': 'OpenAI fixture'}, 'finish_reason': 'stop'}],
                            'usage': {'prompt_tokens': 10, 'completion_tokens': 5, 'total_tokens': 15}}
            payload = json.dumps(response).encode()
            self.send_response(200)
            self.send_header('Content-Type', 'application/json')
            self.send_header('Content-Length', str(len(payload)))
            self.end_headers()
            self.wfile.write(payload)

    server = ThreadingHTTPServer(('127.0.0.1', 0), Fixture)
    thread = threading.Thread(target=server.serve_forever, daemon=True)
    thread.start()
    try:
        with make_temp_workspace() as ws:
            root = Path(ws)
            roles = root / 'roles'
            roles.mkdir()
            for rid in ('architect', 'developer', 'reviewer'):
                role = json.loads((REPO_ROOT / 'roles' / f'{rid}.json').read_text(encoding='utf-8'))
                role['model'] = 'gemini-2.5-flash' if rid == 'architect' else 'gpt-4o-mini'
                (roles / f'{rid}.json').write_text(json.dumps(role), encoding='utf-8')
            routes = []
            for rid in ('architect', 'developer', 'reviewer'):
                gemini = rid == 'architect'
                routes.append({'roleId': rid, 'model': 'gemini-2.5-flash' if gemini else 'gpt-4o-mini',
                               'provider': 'gemini' if gemini else 'openai_compat',
                               'baseUrl': f'http://127.0.0.1:{server.server_port}/' + ('gemini' if gemini else 'v1'),
                               'keyEnv': 'NIMGRAPH_PROVIDER_E2E_A' if gemini else 'NIMGRAPH_PROVIDER_E2E_B'})
            bindings = root / 'bindings.json'
            bindings.write_text(json.dumps({'schemaVersion': '1.0', 'routes': routes}), encoding='utf-8')
            env = sanitized_env({'NIMGRAPH_PROVIDER_E2E_A': 'fake-key-a', 'NIMGRAPH_PROVIDER_E2E_B': 'fake-key-b',
                                 'NO_PROXY': '127.0.0.1,localhost'})
            args = [*cfg.primary_cmd, 'run', str(REPO_ROOT / 'examples/spec/03_fan_out_fan_in.json'),
                    '--roles', str(roles), '--mode', 'routed', '--llm-bindings', str(bindings),
                    '--max-budget-eur', '0.5', '--profile', 'offline', '--workspace', str(root),
                    '--allow-write=false', '--allow-shell=false', '--layout', 'stream', '--no-color']
            run = subprocess.run(args, cwd=root, env=env, capture_output=True, text=True, timeout=30)
            assert run.returncode == 0, (run.returncode, run.stdout, run.stderr)
            assert any('generateContent' in c[0] and c[1] == 'fake-key-a' for c in calls), calls
            assert any('chat/completions' in c[0] and c[1] == 'Bearer fake-key-b' for c in calls), calls
            assert 'fake-key-a' not in run.stdout + run.stderr and 'fake-key-b' not in run.stdout + run.stderr
            calls.clear()
            routes[0]['roleId'] = 'unbound'
            bindings.write_text(json.dumps({'schemaVersion': '1.0', 'routes': routes}), encoding='utf-8')
            refused = subprocess.run(args, cwd=root, env=env, capture_output=True, text=True, timeout=30)
            assert refused.returncode == 1 and not calls, (refused.returncode, refused.stderr, calls)
    finally:
        server.shutdown()
        server.server_close()
        thread.join(timeout=3)


def get_cases() -> list[TestCase]:
    return [TestCase('T2-P2-ROUTED-01', 2, 'Routed providers',
                     'Two models, isolated keys and no unbound fallback', mixed_provider_run)]
