"""Write the Caddy directive that sets the website's Content-Security-Policy.

The policy is the one declared in website.nix, with `script-src` extended by
the hashes of the inline scripts the server renders into its pages. The
server is run on loopback and asked for each route, so the hashes are those
of the exact build that is deployed.
"""

import argparse
import base64
import collections
import dataclasses
import enum
import hashlib
import json
import os
import pathlib
import socket
import subprocess
import tempfile
import urllib.request
from html.parser import HTMLParser

LOOPBACK = "127.0.0.1"

# Pause between two connection attempts while the server starts.
READINESS_POLL_SECONDS = 0.05

SCRIPT_DIRECTIVE = "script-src"


class PolicyError(Exception):
    pass


class InlineScriptKind(enum.Enum):
    CLASSIC = "classic"
    IMPORT_MAP = "importmap"
    DATA = "application/json"

    @classmethod
    def from_type_attribute(cls, value):
        return cls.CLASSIC if value is None else cls(value)

    @property
    def executes(self):
        return self is not InlineScriptKind.DATA


# What Nuxt renders inline: the import map of the entry chunk and the script
# that sets `window.__NUXT__`. Anything else is a change of the upstream
# rendering that this policy has to be reviewed for.
EXPECTED_EXECUTABLE_SCRIPTS = collections.Counter(
    {InlineScriptKind.IMPORT_MAP: 1, InlineScriptKind.CLASSIC: 1}
)


@dataclasses.dataclass(frozen=True)
class Directive:
    name: str
    sources: tuple[str, ...]

    def serialize(self):
        return " ".join((self.name, *self.sources))


@dataclasses.dataclass(frozen=True)
class InlineScript:
    kind: InlineScriptKind
    text: str

    @property
    def source_expression(self):
        digest = hashlib.sha256(self.text.encode("utf-8")).digest()
        return f"'sha256-{base64.b64encode(digest).decode('ascii')}'"


class InlineScriptCollector(HTMLParser):
    def __init__(self):
        super().__init__()
        self.scripts: list[InlineScript] = []
        self.style_elements = 0
        self.unknown_script_types: list[str] = []
        self._open_script: InlineScriptKind | None = None
        self._open_script_text: list[str] = []

    def handle_starttag(self, tag, attrs):
        attributes = dict(attrs)
        if tag == "style":
            self.style_elements += 1
        elif tag == "script" and "src" not in attributes:
            script_type = attributes.get("type")
            try:
                kind = InlineScriptKind.from_type_attribute(script_type)
            except ValueError:
                self.unknown_script_types.append(script_type)
                return
            self._open_script = kind
            self._open_script_text = []

    def handle_data(self, data):
        if self._open_script is not None:
            self._open_script_text.append(data)

    def handle_endtag(self, tag):
        if tag == "script" and self._open_script is not None:
            self.scripts.append(
                InlineScript(
                    self._open_script, "".join(self._open_script_text)
                )
            )
            self._open_script = None


def read_directives(path):
    return [
        Directive(entry["name"], tuple(entry["sources"]))
        for entry in json.loads(path.read_text(encoding="utf-8"))
    ]


def reserve_free_port():
    with socket.socket() as probe:
        probe.bind((LOOPBACK, 0))
        return probe.getsockname()[1]


def accepts_connections(port):
    try:
        with socket.create_connection((LOOPBACK, port)):
            return True
    except ConnectionRefusedError:
        return False


def wait_until_listening(server, port):
    while not accepts_connections(port):
        try:
            status = server.wait(timeout=READINESS_POLL_SECONDS)
        except subprocess.TimeoutExpired:
            continue
        raise PolicyError(
            f"The website server exited with status {status} "
            f"before it listened on port {port}."
        )


def fetch_page(opener, port, route):
    with opener.open(f"http://{LOOPBACK}:{port}{route}") as response:
        content_type = response.headers.get_content_type()
        charset = response.headers.get_content_charset()
        if (content_type, charset) != ("text/html", "utf-8"):
            raise PolicyError(
                f"{route} was served as {content_type} with charset "
                f"{charset}, not as text/html in UTF-8."
            )
        return response.read().decode("utf-8")


def describe_kinds(counts):
    return {kind.value: count for kind, count in counts.items()}


def collect_executable_scripts(route, page):
    collector = InlineScriptCollector()
    # Browsers normalize line breaks before parsing, and hash the result.
    collector.feed(page.replace("\r\n", "\n").replace("\r", "\n"))
    collector.close()
    if collector.unknown_script_types:
        raise PolicyError(
            f"{route} has inline scripts of the types "
            f"{collector.unknown_script_types}, which this policy has no "
            f"rule for."
        )
    if collector.style_elements:
        raise PolicyError(
            f"{route} has {collector.style_elements} inline <style> "
            f"elements, which `style-src 'self'` blocks."
        )
    executable = [
        script for script in collector.scripts if script.kind.executes
    ]
    found = collections.Counter(script.kind for script in executable)
    if found != EXPECTED_EXECUTABLE_SCRIPTS:
        raise PolicyError(
            f"{route} has the executable inline scripts "
            f"{describe_kinds(found)}, not "
            f"{describe_kinds(EXPECTED_EXECUTABLE_SCRIPTS)}."
        )
    return sorted(
        (script.kind.value, script.source_expression) for script in executable
    )


def render_script_hashes(server_executable, routes):
    opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))
    # Bound without listening, so the release catalog fetch is refused at
    # once instead of leaving the build.
    with socket.socket() as unreachable, tempfile.TemporaryDirectory() as cwd:
        unreachable.bind((LOOPBACK, 0))
        release_catalog = f"http://{LOOPBACK}:{unreachable.getsockname()[1]}"
        port = reserve_free_port()
        server = subprocess.Popen(
            [server_executable],
            cwd=cwd,
            env={
                **os.environ,
                "NITRO_HOST": LOOPBACK,
                "NITRO_PORT": str(port),
                "NUXT_GITHUB_API_BASE": release_catalog,
            },
        )
        try:
            wait_until_listening(server, port)
            hashes_by_route = {
                route: collect_executable_scripts(
                    route, fetch_page(opener, port, route)
                )
                for route in routes
            }
        finally:
            server.terminate()
            server.wait()
    first_route, first_hashes = next(iter(hashes_by_route.items()))
    for route, hashes in hashes_by_route.items():
        if hashes != first_hashes:
            raise PolicyError(
                f"{route} has the inline scripts {hashes}, "
                f"but {first_route} has {first_hashes}."
            )
    return [source for _kind, source in first_hashes]


def add_script_hashes(directives, script_hashes):
    if SCRIPT_DIRECTIVE not in (directive.name for directive in directives):
        raise PolicyError(f"The policy declares no {SCRIPT_DIRECTIVE}.")
    return [
        dataclasses.replace(
            directive, sources=(*directive.sources, *script_hashes)
        )
        if directive.name == SCRIPT_DIRECTIVE
        else directive
        for directive in directives
    ]


def render_caddy_header(directives):
    policy = "; ".join(directive.serialize() for directive in directives)
    if '"' in policy or "\\" in policy:
        raise PolicyError(f"The policy cannot be quoted for Caddy: {policy}")
    return f'header >Content-Security-Policy "{policy}"\n'


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--server", required=True)
    parser.add_argument("--directives", required=True, type=pathlib.Path)
    parser.add_argument("--route", required=True, action="append")
    parser.add_argument("--output", required=True, type=pathlib.Path)
    arguments = parser.parse_args()

    script_hashes = render_script_hashes(arguments.server, arguments.route)
    directives = add_script_hashes(
        read_directives(arguments.directives), script_hashes
    )
    arguments.output.write_text(
        render_caddy_header(directives), encoding="utf-8"
    )


if __name__ == "__main__":
    main()
