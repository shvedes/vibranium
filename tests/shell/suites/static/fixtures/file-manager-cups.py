#!/usr/bin/env python3
"""Regression fixture for the File Manager's in-process CUPS transport.

The mock endpoint speaks enough IPP for the backend's Get-Printers,
Get-Printer-Attributes, Create-Job, Send-Document, Get-Jobs, Cancel-Job and
Get-Default calls. It never touches a real scheduler and never queues a
physical job.

Covered:
  * responsive status, capabilities, submission, job listing and cancellation
  * consecutive status/capability requests reuse the discovery and capability
    caches instead of re-querying the scheduler
  * an unavailable server is a snapshot with available=false
  * a connection that closes or answers partially reaches a terminal reply and
    the next request reconnects
  * a CUPS operation that accepts a connection and never answers does not
    block browsing or backend shutdown
  * cancellation during discovery and during document submission
  * repeated backend sessions (Print as... open/close) and resource cleanup
  * diagnostics rows, descriptor/thread/memory stability and latency output
"""

import base64
import json
import os
import select
import shutil
import signal
import socket
import subprocess
import sys
import tempfile
import threading
import time

# IPP tags and operations used by the mock.
TAG_OPERATION = 0x01
TAG_JOB = 0x02
TAG_END = 0x03
TAG_PRINTER = 0x04
TAG_INTEGER = 0x21
TAG_BOOLEAN = 0x22
TAG_ENUM = 0x23
TAG_TEXT = 0x41
TAG_NAME = 0x42
TAG_KEYWORD = 0x44
TAG_URI = 0x45
TAG_CHARSET = 0x47
TAG_LANGUAGE = 0x48
TAG_MIMETYPE = 0x49

OP_GET_PRINTERS = 0x4002
OP_GET_DEFAULT = 0x4001
OP_GET_PRINTER_ATTRIBUTES = 0x000B
OP_CREATE_JOB = 0x0005
OP_SEND_DOCUMENT = 0x0006
OP_CANCEL_JOB = 0x0008
OP_GET_JOBS = 0x000A


def ipp_attr(tag, name, value):
    if isinstance(value, str):
        value = value.encode()
    return (bytes([tag]) + len(name).to_bytes(2, "big") + name.encode()
            + len(value).to_bytes(2, "big") + value)


def ipp_group(tag):
    return bytes([tag])


def ipp_response(request_id, groups=b"", status=0):
    return (bytes([2, 0]) + status.to_bytes(2, "big")
            + request_id.to_bytes(4, "big") + groups + b"\x03")


def ii(value):
    return int(value).to_bytes(4, "big")


class MockCups(threading.Thread):
    """Minimal IPP scheduler with fault injection for one operation."""

    def __init__(self):
        super().__init__(daemon=True)
        self.sock = socket.socket()
        self.sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        self.sock.bind(("127.0.0.1", 0))
        self.sock.listen(32)
        self.port = self.sock.getsockname()[1]
        self.counts = {op: 0 for op in (
            OP_GET_PRINTERS, OP_GET_DEFAULT, OP_GET_PRINTER_ATTRIBUTES,
            OP_CREATE_JOB, OP_SEND_DOCUMENT, OP_GET_JOBS, OP_CANCEL_JOB)}
        self.faults = {}
        self.send_document_seen = threading.Event()
        self.omit_formats = False
        self.held = []
        self.lock = threading.Lock()

    def inject(self, op, fault):
        """fault: close, partial, silent or stall (Send-Document only)."""
        self.faults[op] = fault

    def inject_many(self, faults):
        self.faults.update(faults)

    def start(self):
        super().start()
        return self

    def stop(self):
        try:
            self.sock.close()
        except OSError:
            pass
        with self.lock:
            for connection in self.held:
                try:
                    connection.close()
                except OSError:
                    pass
            self.held.clear()

    def run(self):
        while True:
            try:
                connection, _ = self.sock.accept()
            except OSError:
                return
            threading.Thread(target=self.handle, args=(connection,), daemon=True).start()

    def _read_http(self, connection, buffer):
        while b"\r\n\r\n" not in buffer:
            chunk = connection.recv(65536)
            if not chunk:
                return None, None, buffer
            buffer += chunk
        head, buffer = buffer.split(b"\r\n\r\n", 1)
        lines = head.decode("latin1").split("\r\n")
        headers = {}
        for line in lines[1:]:
            if ":" in line:
                key, value = line.split(":", 1)
                headers[key.strip().lower()] = value.strip()
        if headers.get("expect", "").lower() == "100-continue":
            connection.sendall(b"HTTP/1.1 100 Continue\r\n\r\n")
        if headers.get("transfer-encoding", "").lower() == "chunked":
            body = b""
            while True:
                while b"\r\n" not in buffer:
                    chunk = connection.recv(65536)
                    if not chunk:
                        return None, None, buffer
                    buffer += chunk
                line, buffer = buffer.split(b"\r\n", 1)
                size = int(line.split(b";")[0], 16)
                while len(buffer) < size + 2:
                    chunk = connection.recv(65536)
                    if not chunk:
                        return None, None, buffer
                    buffer += chunk
                body += buffer[:size]
                buffer = buffer[size + 2:]
                if size == 0:
                    break
        else:
            length = int(headers.get("content-length", "0"))
            while len(buffer) < length:
                chunk = connection.recv(65536)
                if not chunk:
                    return None, None, buffer
                buffer += chunk
            body, buffer = buffer[:length], buffer[length:]
        return headers, body, buffer

    def _groups(self, op):
        port = self.port
        if op == OP_GET_PRINTERS:
            groups = ipp_group(TAG_OPERATION)
            groups += ipp_attr(TAG_CHARSET, "attributes-charset", "utf-8")
            groups += ipp_attr(TAG_LANGUAGE, "attributes-natural-language", "en")
            groups += ipp_group(TAG_PRINTER)
            groups += ipp_attr(TAG_NAME, "printer-name", "P1")
            groups += ipp_attr(TAG_TEXT, "printer-info", "Mock One")
            groups += ipp_attr(TAG_TEXT, "printer-location", "Lab")
            groups += ipp_attr(TAG_TEXT, "printer-make-and-model", "Mock Printer")
            groups += ipp_attr(TAG_ENUM, "printer-state", ii(3))
            groups += ipp_attr(TAG_KEYWORD, "printer-state-reasons", "none")
            groups += ipp_attr(TAG_BOOLEAN, "printer-is-accepting-jobs", b"\x01")
            groups += ipp_attr(TAG_URI, "printer-uri-supported",
                               f"ipp://127.0.0.1:{port}/printers/P1")
            if not self.omit_formats:
                groups += ipp_attr(TAG_MIMETYPE, "document-format-supported", "application/pdf")
                groups += ipp_attr(TAG_MIMETYPE, "document-format-supported", "text/plain")
            return groups
        if op == OP_GET_DEFAULT:
            groups = ipp_group(TAG_OPERATION)
            groups += ipp_attr(TAG_CHARSET, "attributes-charset", "utf-8")
            groups += ipp_attr(TAG_LANGUAGE, "attributes-natural-language", "en")
            groups += ipp_group(TAG_PRINTER)
            groups += ipp_attr(TAG_NAME, "printer-name", "P1")
            return groups
        if op == OP_GET_PRINTER_ATTRIBUTES:
            groups = ipp_group(TAG_OPERATION)
            groups += ipp_attr(TAG_CHARSET, "attributes-charset", "utf-8")
            groups += ipp_attr(TAG_LANGUAGE, "attributes-natural-language", "en")
            groups += ipp_group(TAG_PRINTER)
            groups += ipp_attr(TAG_NAME, "printer-name", "P1")
            groups += ipp_attr(TAG_TEXT, "printer-info", "Mock One")
            groups += ipp_attr(TAG_TEXT, "printer-location", "Lab")
            groups += ipp_attr(TAG_TEXT, "printer-make-and-model", "Mock Printer")
            groups += ipp_attr(TAG_ENUM, "printer-state", ii(3))
            groups += ipp_attr(TAG_KEYWORD, "printer-state-reasons", "none")
            groups += ipp_attr(TAG_BOOLEAN, "printer-is-accepting-jobs", b"\x01")
            groups += ipp_attr(TAG_URI, "printer-uri-supported",
                               f"ipp://127.0.0.1:{port}/printers/P1")
            groups += ipp_attr(TAG_INTEGER, "printer-type", ii(0))
            groups += ipp_attr(TAG_MIMETYPE, "document-format-supported", "application/pdf")
            groups += ipp_attr(TAG_MIMETYPE, "document-format-supported", "text/plain")
            groups += ipp_attr(TAG_INTEGER, "copies-supported", ii(1))
            groups += ipp_attr(TAG_INTEGER, "copies-supported", ii(9))
            groups += ipp_attr(TAG_INTEGER, "copies-default", ii(1))
            groups += ipp_attr(TAG_KEYWORD, "media-supported", "iso_a4_210x297mm")
            groups += ipp_attr(TAG_KEYWORD, "media-default", "iso_a4_210x297mm")
            groups += ipp_attr(TAG_KEYWORD, "sides-supported", "one-sided")
            groups += ipp_attr(TAG_KEYWORD, "sides-default", "one-sided")
            groups += ipp_attr(TAG_KEYWORD, "job-creation-attributes-supported", "copies")
            return groups
        if op == OP_CREATE_JOB:
            groups = ipp_group(TAG_OPERATION)
            groups += ipp_attr(TAG_CHARSET, "attributes-charset", "utf-8")
            groups += ipp_attr(TAG_LANGUAGE, "attributes-natural-language", "en")
            groups += ipp_group(TAG_JOB)
            groups += ipp_attr(TAG_INTEGER, "job-id", ii(42))
            groups += ipp_attr(TAG_URI, "job-uri", f"ipp://127.0.0.1:{port}/jobs/42")
            groups += ipp_attr(TAG_ENUM, "job-state", ii(3))
            return groups
        if op == OP_GET_JOBS:
            groups = ipp_group(TAG_OPERATION)
            groups += ipp_attr(TAG_CHARSET, "attributes-charset", "utf-8")
            groups += ipp_attr(TAG_LANGUAGE, "attributes-natural-language", "en")
            groups += ipp_group(TAG_JOB)
            groups += ipp_attr(TAG_INTEGER, "job-id", ii(42))
            groups += ipp_attr(TAG_ENUM, "job-state", ii(3))
            groups += ipp_attr(TAG_NAME, "job-name", "regression.pdf")
            groups += ipp_attr(TAG_NAME, "job-originating-user-name", "tester")
            groups += ipp_attr(TAG_URI, "job-printer-uri",
                               f"ipp://127.0.0.1:{port}/printers/P1")
            return groups
        groups = ipp_group(TAG_OPERATION)
        groups += ipp_attr(TAG_CHARSET, "attributes-charset", "utf-8")
        groups += ipp_attr(TAG_LANGUAGE, "attributes-natural-language", "en")
        return groups

    def handle(self, connection):
        buffer = b""
        try:
            while True:
                headers, body, buffer = self._read_http(connection, buffer)
                if body is None or len(body) < 8:
                    return
                op = int.from_bytes(body[2:4], "big")
                request_id = int.from_bytes(body[4:8], "big")
                with self.lock:
                    self.counts[op] = self.counts.get(op, 0) + 1
                    fault = self.faults.pop(op, None)

                if fault == "close":
                    connection.close()
                    return
                if fault == "partial":
                    payload = ipp_response(request_id, self._groups(op))
                    connection.sendall(
                        b"HTTP/1.1 200 OK\r\nContent-Type: application/ipp\r\n"
                        + f"Content-Length: {len(payload) + 64}\r\n".encode()
                        + b"Connection: close\r\n\r\n"
                        + payload[:8])
                    connection.close()
                    return
                if fault == "silent" or fault == "stall":
                    with self.lock:
                        self.held.append(connection)
                    if op == OP_SEND_DOCUMENT:
                        self.send_document_seen.set()
                    time.sleep(600)
                    return

                if op == OP_SEND_DOCUMENT:
                    self.send_document_seen.set()
                payload = ipp_response(request_id, self._groups(op))
                connection.sendall(
                    b"HTTP/1.1 200 OK\r\nContent-Type: application/ipp\r\n"
                    + f"Content-Length: {len(payload)}\r\n".encode()
                    + b"Connection: keep-alive\r\n\r\n"
                    + payload)
        except OSError:
            pass
        finally:
            try:
                connection.close()
            except OSError:
                pass


class Backend:
    def __init__(self, binary, server, root):
        env = dict(os.environ)
        env.update({
            "HOME": os.path.join(root, "home"),
            "XDG_DATA_HOME": os.path.join(root, "data"),
            "XDG_CACHE_HOME": os.path.join(root, "cache"),
            "VIBRANIUM_CACHE": os.path.join(root, "thumbnails"),
            "VIBRANIUM_RUNTIME": os.path.join(root, "run"),
            "CUPS_SERVER": f"127.0.0.1:{server.port}",
        })
        for key in ("HOME", "XDG_DATA_HOME", "XDG_CACHE_HOME", "VIBRANIUM_CACHE",
                    "VIBRANIUM_RUNTIME"):
            os.makedirs(env[key], exist_ok=True)
        self.proc = subprocess.Popen([binary, "--vb-backend"], stdin=subprocess.PIPE,
                                     stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                                     env=env)
        self.buffer = b""
        self.ready = self._read_line(10)

    def _read_line(self, timeout):
        deadline = time.monotonic() + timeout
        while b"\n" not in self.buffer:
            remaining = deadline - time.monotonic()
            if remaining <= 0:
                raise TimeoutError("backend produced no line in time")
            ready, _, _ = select.select([self.proc.stdout], [], [], remaining)
            if not ready:
                raise TimeoutError("backend produced no line in time")
            chunk = os.read(self.proc.stdout.fileno(), 65536)
            if not chunk:
                raise TimeoutError("backend exited without a line")
            self.buffer += chunk
        line, self.buffer = self.buffer.split(b"\n", 1)
        return json.loads(line)

    def send(self, ident, command, **payload):
        request = {"id": ident, "cmd": command, "interactive": True}
        request.update(payload)
        self.proc.stdin.write((json.dumps(request) + "\n").encode())
        self.proc.stdin.flush()

    def request(self, ident, command, timeout=6, **payload):
        self.send(ident, command, **payload)
        deadline = time.monotonic() + timeout
        while True:
            reply = self._read_line(max(0.0, deadline - time.monotonic()))
            if reply.get("id") == ident and "event" not in reply:
                return reply

    def child_processes(self):
        try:
            with open(f"/proc/{self.proc.pid}/task/{self.proc.pid}/children") as handle:
                return [value for value in handle.read().split() if value]
        except OSError:
            return []

    def fd_count(self):
        return len(os.listdir(f"/proc/{self.proc.pid}/fd"))

    def thread_count(self):
        with open(f"/proc/{self.proc.pid}/status") as handle:
            for line in handle:
                if line.startswith("Threads:"):
                    return int(line.split()[1])
        return 0

    def rss_kb(self):
        with open(f"/proc/{self.proc.pid}/status") as handle:
            for line in handle:
                if line.startswith("VmRSS:"):
                    return int(line.split()[1])
        return 0

    def cpu_seconds(self):
        with open(f"/proc/{self.proc.pid}/stat") as handle:
            fields = handle.read().split()
        ticks = int(fields[13]) + int(fields[14])
        return ticks / os.sysconf("SC_CLK_TCK")

    def terminate(self, timeout=2.0):
        started = time.monotonic()
        if self.proc.poll() is None:
            self.proc.send_signal(signal.SIGTERM)
        code = self.proc.wait(timeout=timeout)
        return code, time.monotonic() - started

    def close(self):
        if self.proc.poll() is None:
            try:
                self.proc.stdin.close()
            except OSError:
                pass
            try:
                self.proc.wait(timeout=2)
            except subprocess.TimeoutExpired:
                self.proc.kill()
                self.proc.wait(timeout=2)
        for stream in (self.proc.stdout, self.proc.stderr):
            try:
                stream.close()
            except OSError:
                pass


def check(condition, message):
    if not condition:
        raise AssertionError(message)


def measure(key, value, unit=""):
    print(f"##MEASURE## {key}={value}{unit}", flush=True)


def path_key(path):
    return base64.urlsafe_b64encode(os.fsencode(path)).decode().rstrip("=")


def make_files(root):
    pdf = os.path.join(root, "report.pdf")
    text = os.path.join(root, "notes.txt")
    with open(pdf, "w") as handle:
        handle.write("%PDF-1.4\n1 0 obj\n<<>>\nendobj\ntrailer\n<<>>\n")
    with open(text, "w") as handle:
        handle.write("hello\n")
    return pdf, text


def start(binary, root):
    server = MockCups().start()
    backend = Backend(binary, server, root)
    return server, backend


def healthy_flow(binary, root):
    server, backend = start(binary, root)
    try:
        pdf, text = make_files(root)
        check(backend.ready.get("event") == "ready", backend.ready)

        started = time.monotonic()
        status = backend.request("status-1", "printStatus", paths=[pdf])
        cold_status = time.monotonic() - started
        check(status["ok"], status)
        result = status["result"]
        check(result["available"] and result["server"], result)
        check(result["defaultPrinter"] == "P1", result)
        check(result["printAs"] and result["printable"], result)
        check(result["printers"][0]["formats"] == ["application/pdf", "text/plain"], result)
        check(server.counts[OP_GET_PRINTERS] == 1, server.counts)
        check(server.counts[OP_GET_DEFAULT] == 1, server.counts)

        # The startup/menu snapshot has no selection yet. It must still expose
        # the queues and their formats so a later row menu can gate Print
        # synchronously; only the selection verdicts stay false.
        menu = backend.request("status-menu", "printStatus", paths=[])
        check(menu["ok"], menu)
        menu_result = menu["result"]
        check(menu_result["available"] and menu_result["server"], menu_result)
        check(menu_result["defaultPrinter"] == "P1", menu_result)
        check(menu_result["printable"] is False and menu_result["printAs"] is False,
              menu_result)
        check(menu_result["printers"][0]["formats"] == ["application/pdf", "text/plain"],
              menu_result)
        check(server.counts[OP_GET_PRINTERS] == 1,
              f"the menu snapshot re-queried printers: {server.counts}")

        # The window sends keyed targets, not display strings. The object's
        # pathKey is authoritative and the optional MIME lets a name whose
        # display text is lossy (or colliding) stay printable.
        structured = backend.request("status-keyed", "printStatus", paths=[{
            "path": pdf, "pathKey": path_key(pdf), "mime": "application/pdf"}])
        check(structured["ok"], structured)
        check(structured["result"]["printable"] and structured["result"]["printAs"],
              structured)
        check(structured["result"]["mimeTypes"] == ["application/pdf"], structured)
        lossy_path = os.path.join(os.fsencode(root), b"lossy-\xff.pdf")
        with open(lossy_path, "wb") as handle:
            handle.write(b"%PDF-1.4\n")
        lossy_key = path_key(lossy_path)
        lossy = backend.request("status-lossy", "printStatus", paths=[{
            "path": "lossy-\ufffd.pdf", "pathKey": lossy_key,
            "mime": "application/pdf"}])
        check(lossy["ok"] and lossy["result"]["printable"], lossy)

        started = time.monotonic()
        cached = backend.request("status-2", "printStatus", paths=[pdf])
        cached_status = time.monotonic() - started
        check(cached["ok"] and cached["result"]["available"], cached)
        check(server.counts[OP_GET_PRINTERS] == 1,
              f"consecutive status re-queried printers: {server.counts}")
        check(server.counts[OP_GET_DEFAULT] == 1,
              f"consecutive status re-queried the default: {server.counts}")

        started = time.monotonic()
        caps = backend.request("caps-1", "printCapabilities", printer="P1", paths=[pdf])
        first_caps = time.monotonic() - started
        check(caps["ok"], caps)
        check(caps["result"]["printer"] == "P1", caps)
        check(caps["result"]["options"]["copies"]["max"] == 9, caps)
        attrs_after_first = server.counts[OP_GET_PRINTER_ATTRIBUTES]
        check(attrs_after_first == 1, server.counts)

        started = time.monotonic()
        for index in range(3):
            again = backend.request(f"caps-{index + 2}", "printCapabilities",
                                    printer="P1", paths=[pdf])
            check(again["ok"], again)
        cached_caps = (time.monotonic() - started) / 3
        check(server.counts[OP_GET_PRINTER_ATTRIBUTES] == attrs_after_first,
              f"capability cache was not reused: {server.counts}")

        started = time.monotonic()
        submit = backend.request("submit", "printSubmit", printer="P1",
                                 paths=[pdf, text], title="Regression",
                                 options={"copies": 2})
        submit_latency = time.monotonic() - started
        check(submit["ok"], submit)
        check(submit["result"]["jobId"] == 42, submit)
        check(submit["result"]["documents"] == 2, submit)
        check(server.counts[OP_CREATE_JOB] == 1, server.counts)
        check(server.counts[OP_SEND_DOCUMENT] == 2, server.counts)

        jobs = backend.request("jobs", "printJobs", printer="P1")
        check(jobs["ok"] and len(jobs["result"]["jobs"]) == 1, jobs)
        check(jobs["result"]["jobs"][0]["id"] == 42, jobs)

        cancel = backend.request("cancel", "printCancel", printer="P1", job=42)
        check(cancel["ok"] and cancel["result"]["cancelled"], cancel)
        check(server.counts[OP_CANCEL_JOB] == 1, server.counts)

        diagnostics = backend.request("diag", "diagnostics")
        check(diagnostics["ok"], diagnostics)
        rows = {row["name"]: row for row in diagnostics["result"]["daemons"]}
        check(rows["cups"]["state"] == "healthy", rows.get("cups"))
        check(rows["cupsd"]["state"] == "healthy", rows.get("cupsd"))
        check(rows["cups-default"]["state"] == "healthy", rows.get("cups-default"))

        # Repeated dialog opens and cache hits must not grow descriptors,
        # threads or memory.
        fds = backend.fd_count()
        threads = backend.thread_count()
        rss = backend.rss_kb()
        cpu = backend.cpu_seconds()
        for index in range(20):
            reply = backend.request(f"loop-caps-{index}", "printCapabilities",
                                    printer="P1", paths=[pdf])
            check(reply["ok"], reply)
        for index in range(10):
            reply = backend.request(f"loop-status-{index}", "printStatus", paths=[pdf])
            check(reply["ok"], reply)
        cpu = max(0.0, backend.cpu_seconds() - cpu)
        measure("healthy_status_cold_ms", round(cold_status * 1000, 2))
        measure("healthy_status_cached_ms", round(cached_status * 1000, 2))
        measure("healthy_capabilities_first_ms", round(first_caps * 1000, 2))
        measure("healthy_capabilities_cached_ms", round(cached_caps * 1000, 2))
        measure("healthy_submit_ms", round(submit_latency * 1000, 2))
        measure("healthy_cpu_seconds_30_requests", round(cpu, 4))
        measure("healthy_rss_delta_kb", backend.rss_kb() - rss)
        measure("healthy_fd_delta", backend.fd_count() - fds)
        measure("healthy_thread_delta", backend.thread_count() - threads)
        check(backend.fd_count() - fds <= 2,
              f"descriptor leak: {fds} -> {backend.fd_count()}")
        check(backend.thread_count() == threads,
              f"thread leak: {threads} -> {backend.thread_count()}")
        check(backend.rss_kb() - rss < 32 * 1024,
              f"memory growth: {rss} -> {backend.rss_kb()} kB")

        code, elapsed = backend.terminate()
        measure("healthy_shutdown_ms", round(elapsed * 1000, 2))
        check(code == 0, f"SIGTERM exit {code}")
        check(elapsed < 0.5, f"healthy shutdown took {elapsed:.3f}s")
    finally:
        backend.close()
        server.stop()


def format_fallback_flow(binary, root):
    """Get-Printers may omit formats; one Get-Printer-Attributes fills them in."""
    server, backend = start(binary, root)
    try:
        pdf, _ = make_files(root)
        server.omit_formats = True
        status = backend.request("status", "printStatus", paths=[pdf])
        check(status["ok"], status)
        result = status["result"]
        check(result["printers"][0]["formats"] == ["application/pdf", "text/plain"],
              result)
        check(result["printable"] and result["printAs"], result)
        check(server.counts[OP_GET_PRINTER_ATTRIBUTES] == 1, server.counts)
        cached = backend.request("status-2", "printStatus", paths=[pdf])
        check(cached["ok"], cached)
        check(cached["result"]["printers"][0]["formats"]
              == ["application/pdf", "text/plain"], cached)
        check(server.counts[OP_GET_PRINTER_ATTRIBUTES] == 1,
              f"cached formats were refetched: {server.counts}")
        measure("format_fallback_attrs", server.counts[OP_GET_PRINTER_ATTRIBUTES])
        code, shutdown = backend.terminate()
        check(code == 0 and shutdown < 0.5, (code, shutdown))
    finally:
        backend.close()
        server.stop()


def cancel_timeout_flow(binary, root):
    server, backend = start(binary, root)
    try:
        server.inject(OP_CANCEL_JOB, "silent")
        started = time.monotonic()
        reply = backend.request("cancel-timeout", "printCancel", timeout=5,
                                printer="P1", job=42)
        elapsed = time.monotonic() - started
        check(not reply["ok"], reply)
        check(reply["error"]["code"] == "timeout", reply)
        measure("cancel_timeout_ms", round(elapsed * 1000, 2))
        code, shutdown = backend.terminate()
        check(code == 0 and shutdown < 2.0, (code, shutdown))
    finally:
        backend.close()
        server.stop()


def unavailable_flow(binary, root):
    server = MockCups()
    port = server.port
    server.stop()
    backend = Backend(binary, type("Closed", (), {"port": port})(), root)
    try:
        status = backend.request("status", "printStatus", timeout=6, paths=[])
        check(status["ok"], status)
        check(not status["result"]["available"], status)
        check(status["result"]["error"], status)
        caps = backend.request("caps", "printCapabilities", printer="P1", paths=[])
        check(not caps["ok"] and caps["error"]["code"] == "unavailable", caps)
        submit = backend.request("submit", "printSubmit", printer="P1", paths=[])
        check(not submit["ok"], submit)
        code, elapsed = backend.terminate()
        check(code == 0 and elapsed < 0.5, (code, elapsed))
        measure("unavailable_shutdown_ms", round(elapsed * 1000, 2))
    finally:
        backend.close()


def fault_recovery(binary, root, fault, label):
    server, backend = start(binary, root)
    try:
        server.inject(OP_GET_PRINTERS, fault)
        started = time.monotonic()
        status = backend.request("status-1", "printStatus", timeout=6, paths=[])
        elapsed = time.monotonic() - started
        check(elapsed < 5.0, f"{label}: terminal reply took {elapsed:.3f}s")
        check(not status.get("ok") or not status["result"]["available"], status)
        # The transport drops the failed connection. The next request has to
        # reconnect and answer normally.
        recovered = backend.request("status-2", "printStatus", timeout=6, paths=[])
        check(recovered["ok"] and recovered["result"]["available"], recovered)
        check(recovered["result"]["defaultPrinter"] == "P1", recovered)
        measure(f"{label}_terminal_ms", round(elapsed * 1000, 2))
        code, shutdown = backend.terminate()
        check(code == 0, code)
    finally:
        backend.close()
        server.stop()


def blocked_discovery_shutdown(binary, root):
    server, backend = start(binary, root)
    try:
        pdf, _ = make_files(root)
        server.inject(OP_GET_PRINTERS, "silent")
        backend.send("blocked-status", "printStatus", paths=[pdf])
        time.sleep(0.3)
        started = time.monotonic()
        listing = backend.request("browse", "list", timeout=4, path=root)
        browse = time.monotonic() - started
        check(listing["ok"], listing)
        check(browse < 1.0, f"browsing waited {browse:.3f}s for CUPS")

        code, elapsed = backend.terminate(timeout=2.5)
        check(code == 0, code)
        check(elapsed < 2.0, f"shutdown during discovery took {elapsed:.3f}s")
        check(not backend.child_processes(), backend.child_processes())
        measure("blocked_discovery_browse_ms", round(browse * 1000, 2))
        measure("blocked_discovery_shutdown_ms", round(elapsed * 1000, 2))
    finally:
        backend.close()
        server.stop()


def blocked_submission_shutdown(binary, root):
    server, backend = start(binary, root)
    try:
        pdf, _ = make_files(root)
        status = backend.request("status", "printStatus", paths=[pdf])
        check(status["ok"] and status["result"]["printable"], status)
        server.inject(OP_SEND_DOCUMENT, "stall")
        backend.send("blocked-submit", "printSubmit", printer="P1", paths=[pdf],
                     title="Blocked", options={})
        check(server.send_document_seen.wait(3.0), "Send-Document never started")
        code, elapsed = backend.terminate(timeout=2.5)
        check(code == 0, code)
        check(elapsed < 2.0, f"shutdown during submission took {elapsed:.3f}s")
        check(not backend.child_processes(), backend.child_processes())
        measure("blocked_submission_shutdown_ms", round(elapsed * 1000, 2))
    finally:
        backend.close()
        server.stop()


def timed_submission_is_uncertain(binary, root):
    """A Send-Document deadline must not become a confirmed cancellation or a retry.

    Create-Job is accepted, then the document stalls for the full 20 s
    submission budget and Cancel-Job also fails. The reply has to say the job
    may still print, and the mock must see exactly one Create-Job and one
    Send-Document.
    """
    server, backend = start(binary, root)
    try:
        pdf, _ = make_files(root)
        status = backend.request("status", "printStatus", paths=[pdf])
        check(status["ok"] and status["result"]["printable"], status)
        server.inject_many({OP_SEND_DOCUMENT: "stall", OP_CANCEL_JOB: "silent"})
        started = time.monotonic()
        submit = backend.request("timeout-submit", "printSubmit", timeout=25,
                                 printer="P1", paths=[pdf], title="Uncertain",
                                 options={})
        elapsed = time.monotonic() - started
        check(not submit["ok"], submit)
        check(submit["error"]["code"] == "print-failed", submit)
        check("may still print" in submit["error"]["message"], submit)
        check(server.counts[OP_CREATE_JOB] == 1, server.counts)
        check(server.counts[OP_SEND_DOCUMENT] == 1, server.counts)
        measure("timed_submission_terminal_s", round(elapsed, 2))
        recovered = backend.request("status-2", "printStatus", paths=[pdf])
        check(recovered["ok"] and recovered["result"]["available"], recovered)
    finally:
        backend.close()
        server.stop()


def repeated_sessions(binary, root):
    latencies = []
    for index in range(3):
        server, backend = start(binary, root)
        try:
            pdf, _ = make_files(root)
            started = time.monotonic()
            status = backend.request(f"session-status-{index}", "printStatus", paths=[pdf])
            check(status["ok"] and status["result"]["available"], status)
            caps = backend.request(f"session-caps-{index}", "printCapabilities",
                                   printer="P1", paths=[pdf])
            check(caps["ok"], caps)
            latencies.append(time.monotonic() - started)
            code, elapsed = backend.terminate()
            check(code == 0, code)
            check(elapsed < 0.5, f"session shutdown took {elapsed:.3f}s")
        finally:
            backend.close()
            server.stop()
    measure("repeated_session_max_ms", round(max(latencies) * 1000, 2))


def main():
    binary = sys.argv[1]
    root = tempfile.mkdtemp(prefix="vb-cups-regression.")
    try:
        healthy_flow(binary, root)
        format_fallback_flow(binary, root)
        cancel_timeout_flow(binary, root)
        unavailable_flow(binary, root)
        fault_recovery(binary, root, "close", "disconnect")
        fault_recovery(binary, root, "partial", "partial")
        blocked_discovery_shutdown(binary, root)
        blocked_submission_shutdown(binary, root)
        timed_submission_is_uncertain(binary, root)
        repeated_sessions(binary, root)
    finally:
        shutil.rmtree(root, ignore_errors=True)
    print("cups regression fixture passed")


if __name__ == "__main__":
    main()
