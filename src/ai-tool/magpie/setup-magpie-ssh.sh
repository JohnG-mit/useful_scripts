#!/usr/bin/env bash
# Run on the Magpie Mac. Requires OpenSSH and OpenSSL locally, Python 3.8+ remotely.
set -euo pipefail
umask 077

usage() {
    printf '%s\n' 'Usage: bash setup-magpie-ssh.sh [options] SSH_ALIAS [SSH_ALIAS ...]' \
        '' '  --dry-run       Inspect the named hosts without writing remote files.' \
        '  --gateway URL   Verify HTTPS from each host before any writes (optional).' \
        '  --cert FILE     Use this public root CA instead of ~/.config/magpie/mtls/ca.pem.' \
        '  --replace-ca    Back up and replace a different single CA at the managed path.' \
        '  -h, --help      Show this help.' \
        '' 'Uses ~/.ssh/config, requires a trusted SSH host key and noninteractive login.' \
        'Updates only ~/.claude/magpie-ca.crt and env.NODE_EXTRA_CA_CERTS in ~/.claude/settings.json.'
}

die() { printf 'Error: %s\n' "$*" >&2; exit 1; }

cert="$HOME/.config/magpie/mtls/ca.pem"
dry_run=0
replace_ca=0
gateway=''
hosts=()
while (( $# )); do
    case "$1" in
        -h|--help) usage; exit 0 ;;
        --dry-run) dry_run=1; shift ;;
        --replace-ca) replace_ca=1; shift ;;
        --cert|--gateway)
            (( $# >= 2 )) && [[ -n $2 && $2 != -* ]] || die "$1 needs a value"
            if [[ $1 == --cert ]]; then cert=$2; else gateway=$2; fi
            shift 2 ;;
        --) shift; while (( $# )); do hosts+=("$1"); shift; done ;;
        -*) die "Unknown option: $1" ;;
        *) hosts+=("$1"); shift ;;
    esac
done
(( ${#hosts[@]} > 0 )) || { usage >&2; exit 2; }
for host in "${hosts[@]}"; do
    [[ $host =~ ^[a-zA-Z0-9][a-zA-Z0-9_.-]*$ ]] || die "Invalid SSH alias: $host"
done
command -v ssh >/dev/null || die 'ssh not found'
command -v openssl >/dev/null || die 'openssl not found'
[[ -f $cert && -r $cert ]] || die "Cannot read CA file: $cert"
if grep -q -e 'PRIVATE KEY-----' "$cert"; then
    die 'The input contains a private key. Use only the public CA certificate.'
fi

work=$(mktemp -d "${TMPDIR:-/tmp}/magpie-ssh.XXXXXXXX")
trap 'rm -f "$work/ca.pem"; rmdir "$work"' EXIT
# Serialize only a single parsed X.509 certificate, never the source file itself.
openssl x509 -in "$cert" -out "$work/ca.pem" -outform PEM || die 'Cannot parse the public CA certificate'
openssl x509 -in "$work/ca.pem" -noout -text | grep -E 'CA:TRUE([,[:space:]]|$)' >/dev/null || die 'Certificate is not a CA'
openssl verify -check_ss_sig -CAfile "$work/ca.pem" "$work/ca.pem" >/dev/null || die 'Root CA self-signature or validity check failed'
openssl x509 -in "$work/ca.pem" -noout -sha256 -fingerprint

# Quote the optional URL for the remote shell; it is never interpolated into Python.
quote() { printf "'%s'" "${1//\'/\'\\\'\'}"; }
remote_cmd="python3 -I - $dry_run $replace_ca $(quote "$gateway")"

remote_program() {
    printf 'PEM = b"""\n'
    /bin/cat "$work/ca.pem" || return
    printf '""".lstrip()\n'
    /bin/cat <<'PYTHON'
import base64
import binascii
import http.client
import json
import os
from pathlib import Path
import re
import ssl
import stat
import sys
import tempfile
from urllib.parse import urlsplit


class ConfigError(Exception):
    pass


def read_regular(path):
    try:
        info = path.lstat()
    except FileNotFoundError:
        return None
    if not stat.S_ISREG(info.st_mode) or info.st_uid != os.getuid():
        raise ConfigError(f'{path} must be a regular file owned by the SSH user (not a symlink)')
    return path.read_bytes()


def unique_object(pairs):
    result = {}
    for key, value in pairs:
        if key in result:
            raise ConfigError('settings.json has duplicate JSON keys; resolve them first')
        result[key] = value
    return result


def invalid_constant(_):
    raise ConfigError('settings.json contains an invalid JSON number; fix it first')


def load_settings(before):
    if before is None:
        return {}, {}
    try:
        cfg = json.loads(before.decode('utf-8-sig'), object_pairs_hook=unique_object,
                         parse_constant=invalid_constant)
    except json.JSONDecodeError as exc:
        raise ConfigError(f'settings.json has invalid JSON at line {exc.lineno}, column {exc.colno}; no files changed') from None
    except UnicodeDecodeError:
        raise ConfigError('settings.json is not valid UTF-8; no files changed') from None
    if not isinstance(cfg, dict) or not isinstance(cfg.get('env', {}), dict):
        raise ConfigError('settings.json and its env field must be JSON objects')
    return cfg, cfg.get('env', {})


def single_cert_der(pem):
    match = re.fullmatch(rb'\s*-----BEGIN CERTIFICATE-----([A-Za-z0-9+/=\s]+)-----END CERTIFICATE-----\s*', pem)
    if not match:
        raise ConfigError('Existing magpie-ca.crt is not a single PEM certificate; not overwriting it')
    try:
        return base64.b64decode(b''.join(match[1].split()), validate=True)
    except binascii.Error:
        raise ConfigError('Existing magpie-ca.crt contains malformed PEM; not overwriting it') from None


def verify_gateway(origin):
    url = urlsplit(origin)
    if (url.scheme != 'https' or not url.hostname or url.username is not None
            or url.password is not None or url.path not in ('', '/') or url.query or url.fragment):
        raise ConfigError('--gateway must be an HTTPS origin like https://100.x.y.z:3425, without credentials')
    # Use only the supplied CA for this direct, credential-free test, and follow no redirects.
    context = ssl.create_default_context(cadata=PEM.decode('ascii'))
    conn = http.client.HTTPSConnection(url.hostname, url.port, context=context, timeout=5)
    try:
        conn.request('GET', '/')
        with conn.getresponse() as response:
            status = response.status
    finally:
        conn.close()
    print(f'Gateway TLS verified: HTTP {status} (no API key sent)', flush=True)


def write_temp(path, prefix, data):
    fd, name = tempfile.mkstemp(prefix=prefix, dir=path.parent)
    temp = Path(name)
    try:
        with os.fdopen(fd, 'wb') as stream:
            stream.write(data)
            stream.flush()
            os.fsync(stream.fileno())
    except BaseException:
        temp.unlink(missing_ok=True)
        raise
    return temp


def main():
    dry_run, replace_ca, gateway = sys.argv[1:]
    directory = Path.home() / '.claude'
    ca, settings = directory / 'magpie-ca.crt', directory / 'settings.json'
    try:
        info = directory.lstat()
    except FileNotFoundError:
        info = None
    if info is not None and (not stat.S_ISDIR(info.st_mode) or info.st_uid != os.getuid()
                             or info.st_mode & 0o022):
        raise ConfigError('~/.claude must be a directory owned by the SSH user and not writable by others or a symlink')
    before_settings = read_regular(settings)
    cfg, env = load_settings(before_settings)
    same_path_spellings = (str(ca), '~/.claude/magpie-ca.crt', '$HOME/.claude/magpie-ca.crt',
                           '${HOME}/.claude/magpie-ca.crt')
    if 'NODE_EXTRA_CA_CERTS' in env and env['NODE_EXTRA_CA_CERTS'] not in same_path_spellings:
        raise ConfigError('NODE_EXTRA_CA_CERTS already points elsewhere; existing trust was not changed')

    before_ca = read_regular(ca)
    change_ca = before_ca is None or single_cert_der(before_ca) != single_cert_der(PEM)
    if change_ca and before_ca is not None and replace_ca != '1':
        raise ConfigError('Existing magpie-ca.crt differs; use --replace-ca only for an intended CA rotation')

    changes = []
    if change_ca:
        changes.append((ca, before_ca, PEM))
    if env.get('NODE_EXTRA_CA_CERTS') != str(ca):
        env['NODE_EXTRA_CA_CERTS'] = str(ca)
        cfg['env'] = env
        changes.append((settings, before_settings, (json.dumps(cfg, indent=2, ensure_ascii=True, allow_nan=False) + '\n').encode('utf-8')))

    if gateway:
        verify_gateway(gateway)
    if not changes:
        print('Already configured; no changes.')
        return
    if dry_run == '1':
        for path, before, _ in changes:
            action = 'back up and update' if before is not None else 'create'
            print(f'Would {action}: {path}')
        return

    directory.mkdir(mode=0o700, exist_ok=True)
    staged = []
    try:
        for path, before, after in changes:
            if read_regular(path) != before:
                raise ConfigError(f'{path} changed during setup; rerun after edits finish')
            staged.append((path, before, write_temp(path, '.magpie-stage-', after)))
        for path, before, _ in staged:
            if before is not None:
                backup = write_temp(path, path.name + '.bak-magpie-', before)
                print(f'Backup: {backup}', flush=True)
        for path, before, temp in staged:
            if read_regular(path) != before:
                raise ConfigError(f'{path} changed during setup; rerun after edits finish')
            os.replace(temp, path)
            print(f'Configured: {path}', flush=True)
    finally:
        for _, _, temp in staged:
            temp.unlink(missing_ok=True)


try:
    main()
except (ConfigError, OSError, http.client.HTTPException, ValueError) as error:
    print(f'Error: {error}', file=sys.stderr)
    sys.exit(1)
PYTHON
}

failures=0
for host in "${hosts[@]}"; do
    printf '\n[%s]\n' "$host"
    if ! remote_program | ssh -T -o BatchMode=yes -o StrictHostKeyChecking=yes \
        -o ConnectTimeout=8 -o ServerAliveInterval=10 -o ServerAliveCountMax=2 \
        -o ClearAllForwardings=yes -o ForwardAgent=no -o ForwardX11=no \
        -o PermitLocalCommand=no "$host" "$remote_cmd"; then
        printf '[%s] Setup failed; check the message above (remote Python 3.8+ is required).\n' "$host" >&2
        failures=$((failures + 1))
    fi
done

if (( failures )); then exit 1; fi
if (( ! dry_run )); then printf '\nStart a new remote Claude Code session to load the settings.\n'; fi
