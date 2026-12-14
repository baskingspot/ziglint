#!/usr/bin/env python3
"""Smoke-test the ziglint language server over stdio.

This is a test driver, not a product dependency. It builds a small project in
a temporary directory, starts the server from a different working directory,
and checks the protocol path an editor uses: initialize, diagnostics, code
actions, shutdown.
"""

import json
import pathlib
import subprocess
import sys
import tempfile


class Client:
    def __init__(self, binary: str, cwd: pathlib.Path):
        self.process = subprocess.Popen(
            [binary, "lsp"],
            cwd=cwd,
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
        )

    def send(self, message: dict) -> None:
        payload = json.dumps(message, separators=(",", ":")).encode()
        self.process.stdin.write(f"Content-Length: {len(payload)}\r\n\r\n".encode())
        self.process.stdin.write(payload)
        self.process.stdin.flush()

    def read(self) -> dict:
        headers = {}
        while True:
            line = self.process.stdout.readline()
            if not line:
                raise EOFError("language server closed stdout")
            if line in (b"\r\n", b"\n"):
                break
            key, value = line.decode().split(":", 1)
            headers[key.lower()] = value.strip()
        return json.loads(self.process.stdout.read(int(headers["content-length"])))

    def request(self, request_id: int, method: str, params: dict | None = None):
        message = {"jsonrpc": "2.0", "id": request_id, "method": method}
        if params is not None:
            message["params"] = params
        self.send(message)
        while True:
            response = self.read()
            if response.get("id") == request_id:
                if "error" in response:
                    raise AssertionError(f"{method} failed: {response['error']}")
                return response.get("result")
            if response.get("method") == "textDocument/publishDiagnostics":
                raise AssertionError(f"unexpected diagnostics while waiting for {method}")

    def publish(self) -> dict:
        while True:
            message = self.read()
            if message.get("method") == "textDocument/publishDiagnostics":
                return message["params"]

    def stop(self) -> None:
        self.request(99, "shutdown")
        self.send({"jsonrpc": "2.0", "method": "exit"})
        self.process.stdin.close()
        self.process.wait(timeout=10)
        stderr = self.process.stderr.read().decode()
        if stderr:
            raise AssertionError(f"language server wrote to stderr: {stderr}")

    def kill(self) -> None:
        self.process.kill()
        self.process.wait(timeout=10)


def open_document(client: Client, path: pathlib.Path, version: int = 1) -> None:
    client.send(
        {
            "jsonrpc": "2.0",
            "method": "textDocument/didOpen",
            "params": {
                "textDocument": {
                    "uri": path.as_uri(),
                    "languageId": "zig",
                    "version": version,
                    "text": path.read_text(),
                }
            },
        }
    )


def main() -> int:
    binary = str(pathlib.Path(sys.argv[1] if len(sys.argv) > 1 else "zig-out/bin/ziglint").resolve())

    with tempfile.TemporaryDirectory(prefix="ziglint-lsp-") as temporary:
        root = pathlib.Path(temporary) / "project"
        elsewhere = pathlib.Path(temporary) / "elsewhere"
        (root / "src").mkdir(parents=True)
        elsewhere.mkdir()

        (root / ".ziglint.zon").write_text('.{ .paths = .{ "src" }, }\n')
        main = root / "src" / "main.zig"
        main.write_text(
            'const zed = @import("zed");\n'
            'const std = @import("std");\n'
            'const Foo = @import("foo");\n'
            "\n"
            "pub fn main() void {\n"
            "    _ = std;\n"
            "}\n"
        )
        zon = root / "build.zig.zon"
        zon.write_text('.{ .name = .smoke, .version = "0.0.0", .fingerprint = 0x1, .paths = .{""} }\n')
        outside = root / "outside.zig"
        outside.write_text("fn BadName() void {}\n")

        client = Client(binary, elsewhere)
        try:
            initialized = client.request(
                1,
                "initialize",
                {
                    "rootUri": root.as_uri(),
                    "capabilities": {
                        "general": {"positionEncodings": ["utf-16"]},
                        "textDocument": {
                            "codeAction": {
                                "codeActionLiteralSupport": {
                                    "codeActionKind": {
                                        "valueSet": [
                                            "quickfix",
                                            "source.fixAll",
                                            "source.fixAll.ziglint",
                                            "source.organizeImports",
                                            "source.organizeImports.ziglint",
                                        ]
                                    }
                                }
                            }
                        },
                    },
                },
            )
            capabilities = initialized["capabilities"]
            assert capabilities["positionEncoding"] == "utf-16"
            assert capabilities["textDocumentSync"]["openClose"] is True
            kinds = capabilities["codeActionProvider"]["codeActionKinds"]
            assert "source.fixAll.ziglint" in kinds
            assert "source.organizeImports.ziglint" in kinds

            client.send({"jsonrpc": "2.0", "method": "initialized", "params": {}})

            open_document(client, main)
            diagnostics = client.publish()["diagnostics"]
            codes = {diagnostic["code"] for diagnostic in diagnostics}
            assert "Z013" in codes, codes
            assert "Z039" in codes, codes

            actions = client.request(
                2,
                "textDocument/codeAction",
                {
                    "textDocument": {"uri": main.as_uri()},
                    "range": {"start": {"line": 0, "character": 0}, "end": {"line": 7, "character": 0}},
                    "context": {
                        "diagnostics": [],
                        "only": ["source.fixAll.ziglint", "source.organizeImports.ziglint"],
                    },
                },
            )
            action_kinds = {action["kind"] for action in actions or []}
            assert "source.fixAll.ziglint" in action_kinds, action_kinds
            assert "source.organizeImports.ziglint" in action_kinds, action_kinds
            for action in actions:
                assert action.get("edit"), action

            open_document(client, zon)
            assert client.publish()["diagnostics"] == [], ".zon file was linted"

            open_document(client, outside)
            assert client.publish()["diagnostics"] == [], "out-of-scope file was linted"

            client.stop()
        except Exception:
            client.kill()
            raise

    print("lsp smoke passed")
    return 0


if __name__ == "__main__":
    sys.exit(main())
