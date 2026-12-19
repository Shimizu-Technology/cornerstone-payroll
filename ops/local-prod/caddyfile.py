"""Write the Caddyfile for the local production copy to standard output.

Each web surface is served from its built dist with the same headers and
rewrites Netlify applies: the dist's own _headers and _redirects (written by
web/scripts/finalize-surface-dist.mjs) are translated, not restated, so a
change to either file reaches the local copy on the next build.

usage: caddyfile.py STATE ROOT_DOMAIN HTTPS_PORT STAFF_PORT EMPLOYEE_PORT ADMIN [STUB_KEYS_DIR]

With STUB_KEYS_DIR (Clerk stub mode), https://clerk-stub.ROOT_DOMAIN:PORT
serves that directory: the home's own JWKS for stub session tokens
(stub_session.py), and nothing else.
"""

import os
import re
import sys
from urllib.parse import urlparse


def parse_headers(path):
    """Netlify _headers: a path line, then indented "Name: value" lines."""
    rules, current = [], None
    with open(path, encoding="utf-8") as handle:
        for raw in handle:
            line = raw.rstrip("\r\n")
            if not line.strip() or line.lstrip().startswith("#"):
                continue
            if not line[0].isspace():
                current = (line.strip(), [])
                rules.append(current)
            elif current is not None:
                name, _, value = line.strip().partition(":")
                current[1].append((name.strip(), value.strip()))
    return rules


def parse_redirects(path):
    """Netlify _redirects: "from to [status][!]"; host-specific rules are skipped."""
    rules = []
    with open(path, encoding="utf-8") as handle:
        for raw in handle:
            parts = raw.split("#", 1)[0].split()
            if len(parts) < 2 or "://" in parts[0]:
                continue
            status = parts[2] if len(parts) > 2 else "301"
            rules.append((parts[0], parts[1], status.rstrip("!"), status.endswith("!")))
    return rules


def quote(value):
    if "`" in value:
        raise SystemExit("header value contains a backtick")
    return f"`{value}`"


# Netlify's default for responses its _headers don't set (the staff surface).
NETLIFY_DEFAULT_CACHE = "public, max-age=0, must-revalidate"
# Files the build writes for the host, never served by Netlify.
HIDDEN = ("/_headers", "/_redirects", "/.built-from")


def site_body(dist, default_cache=None, proxy_upstreams=None):
    proxy_upstreams = proxy_upstreams or {}
    lines = [f'\troot * "{dist}"', f"\t@hidden path {' '.join(HIDDEN)}"]
    if default_cache:
        lines.append(f"\theader ?Cache-Control {quote(default_cache)}")
    headers = os.path.join(dist, "_headers")
    for index, (pattern, values) in enumerate(parse_headers(headers) if os.path.exists(headers) else []):
        matcher = "" if pattern == "/*" else f"@h{index}"
        if matcher:
            lines.append(f"\t{matcher} path {pattern}")
        for name, value in values:
            lines.append(f"\theader {matcher + ' ' if matcher else ''}{name} {quote(value)}")
    lines.append("\troute {")
    lines.append("\t\trespond @hidden 404")
    redirects = os.path.join(dist, "_redirects")
    for index, (source, target, status, force) in enumerate(parse_redirects(redirects) if os.path.exists(redirects) else []):
        if status == "200":
            if source == target:
                continue
            if target.startswith(("https://", "http://")):
                parsed = urlparse(target)
                upstream = proxy_upstreams.get(parsed.netloc)
                if not upstream:
                    raise SystemExit(f"unmapped proxy rewrite target: {target}")
                target_path = parsed.path
                if source == target_path and ":employee_id" in source:
                    pattern = re.escape(source).replace(":employee_id", "[0-9]+")
                    matcher = f"path_regexp ^{pattern}$"
                else:
                    matcher = f"path {source}"
                lines.append(f"\t\t@r{index} {{\n\t\t\t{matcher}\n" + ("" if force else "\t\t\tnot file\n") + "\t\t}")
                lines.append(f"\t\thandle @r{index} {{")
                if source.endswith("/*") and target_path.endswith("/:splat"):
                    source_prefix = source[:-1]
                    target_prefix = target_path[: -len(":splat")]
                    lines.append(f"\t\t\turi replace {source_prefix} {target_prefix} 1")
                elif source != target_path:
                    lines.append(f"\t\t\trewrite * {target_path}")
                lines.append(f"\t\t\treverse_proxy {upstream} {{\n\t\t\t\theader_up Host {parsed.netloc}\n\t\t\t}}")
                lines.append("\t\t}")
                continue
            if source == "/*":
                # Real files win over the shell, as on Netlify.
                lines.append(f"\t\ttry_files {{path}} {target}")
                continue
            lines.append(f"\t\t@r{index} {{\n\t\t\tpath {source}\n" + ("" if force else "\t\t\tnot file\n") + "\t\t}")
            lines.append(f"\t\trewrite @r{index} {target}")
        elif not status.startswith("3"):
            # A 4xx rule (e.g. "/assets/* /404.html 404") serves the target
            # with that status instead of redirecting, as Netlify does.
            lines.append(f"\t\t@r{index} {{\n\t\t\tpath {source}\n" + ("" if force else "\t\t\tnot file\n") + "\t\t}")
            lines.append(f"\t\thandle @r{index} {{\n\t\t\trewrite * {target}\n\t\t\tfile_server {{\n\t\t\t\tstatus {status}\n\t\t\t}}\n\t\t}}")
        else:
            # Without "!", Netlify redirects only when no file matches.
            lines.append(f"\t\t@r{index} {{\n\t\t\tpath {source}\n" + ("" if force else "\t\t\tnot file\n") + "\t\t}")
            lines.append(f"\t\tredir @r{index} {target} {status}")
    lines.append("\t\tfile_server")
    lines.append("\t}")
    return "\n".join(lines)


def main():
    state, root, port, staff_port, employee_port, admin = sys.argv[1:7]
    stub_keys = sys.argv[7] if len(sys.argv) > 7 else None
    certs = os.path.join(state, "certs")
    tls = f'\ttls "{certs}/site.pem" "{certs}/site-key.pem"'
    proxy_upstreams = {
        f"api.{root}:{port}": f"127.0.0.1:{staff_port}",
        f"employee-api.{root}:{port}": f"127.0.0.1:{employee_port}",
    }
    blocks = [
        "{\n"
        f"\tadmin {admin}\n"
        "\tdefault_bind 127.0.0.1 [::1]\n"
        "\tauto_https disable_redirects\n"
        "\tskip_install_trust\n"
        f'\tstorage file_system "{state}/caddy"\n'
        "}",
        f"https://payroll.{root}:{port} {{\n{tls}\n{site_body(os.path.join(state, 'web', 'staff'), NETLIFY_DEFAULT_CACHE, proxy_upstreams)}\n}}",
        f"https://api.{root}:{port} {{\n{tls}\n\treverse_proxy 127.0.0.1:{staff_port}\n}}",
        f"https://employee-api.{root}:{port} {{\n{tls}\n\treverse_proxy 127.0.0.1:{employee_port}\n}}",
        *([f'https://clerk-stub.{root}:{port} {{\n{tls}\n\troot * "{stub_keys}"\n\tfile_server\n}}'] if stub_keys else []),
        # Every other name is a client's employee address, as on the employee site.
        f"https://*.{root}:{port} {{\n{tls}\n{site_body(os.path.join(state, 'web', 'employee'), proxy_upstreams=proxy_upstreams)}\n}}",
    ]
    print("\n\n".join(blocks))


if __name__ == "__main__":
    main()
