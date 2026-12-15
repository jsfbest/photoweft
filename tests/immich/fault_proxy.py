#!/usr/bin/env python3
"""Loopback-only disposable-fixture proxy; fault control is an owned temporary file.
No credentials or response bodies are logged. A failed DELETE is never retried here.
"""
import http.server, socketserver, sys, urllib.request, urllib.error, urllib.parse, json, threading, time
PORT = int(sys.argv[1]); UP = sys.argv[2].rstrip('/'); LOG = sys.argv[3]; CONTROL = sys.argv[4]
u = urllib.parse.urlsplit(UP)
assert u.scheme == 'http' and u.hostname == '127.0.0.1' and 32400 <= u.port <= 32499
assert 32400 <= PORT <= 32499
lock = threading.Lock()
class H(http.server.BaseHTTPRequestHandler):
    protocol_version = 'HTTP/1.1'
    def log_message(self, *a): pass
    def _do(self):
        body = self.rfile.read(int(self.headers.get('Content-Length') or 0))
        with lock:
            with open(CONTROL) as f: control = json.load(f)
            mode = control.get('mode', 'normal')
            write = self.command == 'DELETE' and self.path == '/api/assets'
            restore = self.command == 'POST' and self.path == '/api/trash/restore/assets'
            if write or restore:
                dto = json.loads(body)
                assert dto.get('force', False) is False
                assert len(dto['ids']) == 1
                assert set(dto['ids']) <= set(control['allowedIDs'])
            row = {'method':self.command, 'path':self.path, 'mode':mode}
            if write or restore: row['ids'] = dto['ids']; row['force'] = dto.get('force')
            with open(LOG, 'a') as f: f.write(json.dumps(row) + '\n')
        if (write or restore) and mode == 'fail-before':
            self.reply(503, b'{}'); return
        request = urllib.request.Request(UP + self.path, data=body or None, method=self.command)
        for k,v in self.headers.items():
            if k.lower() not in ('host','content-length','connection','accept-encoding'):
                request.add_header(k,v)
        try:
            with urllib.request.urlopen(request,timeout=60) as r: data,code,ct = r.read(),r.status,r.headers.get('Content-Type')
        except urllib.error.HTTPError as e: data,code,ct = e.read(),e.code,'application/json'
        except Exception: data,code,ct = b'{}',502,'application/json'
        if (write or restore) and mode in ('response-lost','timeout-after') and 200 <= code < 300:
            if mode == 'timeout-after': time.sleep(65)  # exceed the shipping client's 60s resource deadline
            data,code = b'{}',503
        self.reply(code,data,ct)
    def reply(self,code,data,ct='application/json'):
        self.send_response(code);self.send_header('Content-Type',ct or 'application/json')
        self.send_header('Content-Length',str(len(data)));self.end_headers()
        try: self.wfile.write(data)
        except (BrokenPipeError, ConnectionResetError): pass
    do_GET = do_POST = do_PUT = do_DELETE = _do
class S(socketserver.ThreadingTCPServer):
    allow_reuse_address = True; daemon_threads = True
S(('127.0.0.1', PORT), H).serve_forever()
