#!/usr/bin/env python3
"""Stand-in fuer den Boldspace-Eingang (POST /api/v1/maintenance/events,
PUT /api/v1/maintenance/stack), damit tests/report-maintenance.sh das echte
Skript gegen echtes HTTP fahren kann, ohne Boldspace zu brauchen.

Jede Anfrage wird als eine JSON-Zeile in die Datei aus REQUEST_LOG geschrieben:
{"method": ..., "path": ..., "auth": ..., "body": {...}}

Verhalten ueber Umgebungsvariablen:
  MODE=ok        201 fuer jedes Ereignis (Standard)
  MODE=known     200 mit einem vorhandenen Ereignis (Idempotenz-Treffer)
  MODE=error     500 — das Skript muss trotzdem mit 0 enden
  MODE=by_url    422 fuer Anfragen mit "repo", 201 fuer die mit
                 "production_url" — prueft den Zweitversuch der Zuordnung
PHP_HEADER=...   Wert fuer X-Powered-By bei GET / (leer = Header weglassen)
"""
import json
import os
from http.server import BaseHTTPRequestHandler, HTTPServer

LOG = os.environ.get("REQUEST_LOG", "requests.jsonl")
MODE = os.environ.get("MODE", "ok")
PHP_HEADER = os.environ.get("PHP_HEADER", "PHP/8.3.14")


class Handler(BaseHTTPRequestHandler):
    def log_message(self, *args):  # kein Rauschen in der Testausgabe
        pass

    def _record(self, method):
        length = int(self.headers.get("Content-Length") or 0)
        raw = self.rfile.read(length).decode("utf-8") if length else ""
        try:
            body = json.loads(raw) if raw else None
        except json.JSONDecodeError:
            body = {"__unparsed__": raw}
        with open(LOG, "a", encoding="utf-8") as fh:
            fh.write(json.dumps({
                "method": method,
                "path": self.path,
                "auth": self.headers.get("Authorization", ""),
                "body": body,
            }) + "\n")
        return body or {}

    def _send(self, code, payload):
        data = json.dumps(payload).encode("utf-8")
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def do_GET(self):
        self.send_response(200)
        self.send_header("Content-Type", "text/html")
        if PHP_HEADER:
            self.send_header("X-Powered-By", PHP_HEADER)
        self.end_headers()
        self.wfile.write(b"<html><body>ok</body></html>")

    def do_PUT(self):
        body = self._record("PUT")
        if MODE == "error":
            return self._send(500, {"error": "server_error"})
        if MODE == "by_url" and "repo" in body:
            return self._send(422, {"error": "Validation failed",
                                    "message": "Kein Projekt zu dieser Angabe gefunden."})
        self._send(200, {"data": {"project_id": 7, "components": len(body.get("stack", []))}})

    def do_POST(self):
        body = self._record("POST")
        if MODE == "error":
            return self._send(500, {"error": "server_error"})
        if MODE == "by_url" and "repo" in body:
            return self._send(422, {"error": "Validation failed",
                                    "message": "Kein Projekt zu dieser Angabe gefunden."})
        event = {
            "id": 42,
            "kind": body.get("kind"),
            "component": body.get("component", ""),
            "title": body.get("title"),
            "source_ref": body.get("source_ref"),
            "published_at": None,
        }
        if MODE == "known":
            return self._send(200, {"data": event})
        self._send(201, {"data": event})


if __name__ == "__main__":
    # Port 0: das Betriebssystem waehlt einen freien Port und nennt ihn auf
    # stdout. Ein geratener Port kollidiert irgendwann mit etwas anderem.
    server = HTTPServer(("127.0.0.1", 0), Handler)
    print(server.server_address[1], flush=True)
    server.serve_forever()
