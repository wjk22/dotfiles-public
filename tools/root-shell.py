#!/usr/bin/env python3
"""Snapshot the reviewed shell config, then reuse install.sh inside /root.

The privileged receiver reads file bytes, never sources the invoking checkout.
Only allowlisted regular files from the working tree enter the root-owned snapshot.
"""
import grp
import hashlib
import io
import os
import pwd
from pathlib import Path
import re
import stat
import subprocess
import sys
import tarfile

ROOT = Path('/root')
FILES = (
    'install.sh', 'HELP.md', 'tools/root-shell.py', 'tools/nssh.py',
    'linux/.zshrc', 'linux/.alias', 'linux/.p10k.zsh',
    'linux/.dir_colors', 'linux/.config/tmux/tmux.conf', 'linux/.config/eza/theme.yml',
    'nvim/init.lua',
)
# The Neovim config folder: every tracked file under nvim/, with plain names only.
NVIM_FILE = re.compile(r'nvim/(?:[A-Za-z0-9_][A-Za-z0-9_.-]*/){0,4}[A-Za-z0-9_][A-Za-z0-9_.-]*')
NVIM_MAX = 200
MANAGED = ('.zshrc', '.alias', '.p10k.zsh', '.dir_colors', '.config/tmux/tmux.conf', '.config/nvim')
# Managed folders link to the snapshot's top level, everything else to linux/.
LINK_SOURCE = {'.config/nvim': 'nvim'}
SAFE_PATH = '/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin'
NIXOS = Path('/etc/NIXOS').exists()
SYSTEM_BIN = Path('/run/current-system/sw/bin' if NIXOS else '/usr/bin')
PYTHON = str(SYSTEM_BIN / 'python3')
BASH = str(SYSTEM_BIN / 'bash') if NIXOS else '/bin/bash'
if NIXOS:
    SAFE_PATH = f'{SYSTEM_BIN}:{SAFE_PATH}'


def nvim_files(repo):
    """The working tree's nvim/ files; editor droppings and dot files stay out."""
    names = []
    for folder, dirs, files in os.walk(repo / 'nvim'):
        dirs[:] = sorted(d for d in dirs if not d.startswith('.'))
        for file in files:
            name = (Path(folder) / file).relative_to(repo).as_posix()
            if NVIM_FILE.fullmatch(name) and not name.endswith('~'):
                names.append(name)
    if len(names) > NVIM_MAX:
        raise ValueError('Unexpectedly many files under nvim/')
    return names


def snapshot(repo):
    """Freeze local edits without changing Git's index or following source links."""
    buffer = io.BytesIO()
    receiver = None
    with tarfile.open(fileobj=buffer, mode='w') as archive:
        for name in sorted(set(FILES) | set(nvim_files(repo))):
            path = repo
            for part in Path(name).parts:
                path /= part
                if path.is_symlink():
                    raise ValueError(f'Snapshot source must not be a symlink: {path}')
            if not stat.S_ISREG(path.lstat().st_mode):
                raise ValueError(f'Snapshot source must be a regular file: {path}')
            with path.open('rb') as source:
                if not stat.S_ISREG(os.fstat(source.fileno()).st_mode):
                    raise ValueError(f'Snapshot source must be a regular file: {path}')
                data = source.read(8 * 1024 * 1024 + 1)
            if len(data) > 8 * 1024 * 1024:
                raise ValueError('Root snapshot is unexpectedly large')
            item = tarfile.TarInfo(name)
            item.size = len(data)
            archive.addfile(item, io.BytesIO(data))
            if buffer.tell() > 8 * 1024 * 1024:
                raise ValueError('Root snapshot is unexpectedly large')
            if name == 'tools/root-shell.py':
                receiver = data.decode('utf-8')
    payload = buffer.getvalue()
    if len(payload) > 8 * 1024 * 1024:
        raise ValueError('Root snapshot is unexpectedly large')
    return hashlib.sha256(payload).hexdigest(), payload, receiver


def secure(path, tree=False, seen=None, found=None):
    """No writable foreign code, redirected parents, or links leaving /root.

    With a found dict, ownership and mode problems are collected instead of
    raised, so they can be shown and repaired together. Everything else still
    stops at once.
    """
    path = Path(os.path.abspath(path))
    if path != ROOT and ROOT not in path.parents:
        raise ValueError(f'Path escapes /root: {path}')
    seen = set() if seen is None else seen
    info = ROOT.lstat()
    if not stat.S_ISDIR(info.st_mode) or info.st_uid != 0 or info.st_mode & 0o022:
        raise ValueError('/root must be a real, root-owned directory without group/other write access')
    current = ROOT
    for component in path.relative_to(ROOT).parts:
        current /= component
        if not current.exists() and not current.is_symlink():
            return
        info = current.lstat()
        if not (stat.S_ISREG(info.st_mode) or stat.S_ISDIR(info.st_mode) or stat.S_ISLNK(info.st_mode)):
            raise ValueError(f'Special file in root configuration: {current}')
        if info.st_uid != 0 or (not stat.S_ISLNK(info.st_mode) and info.st_mode & 0o022):
            if found is None:
                raise ValueError(f'Not root-owned or writable by others: {current}')
            found[current] = info
        if stat.S_ISLNK(info.st_mode):
            if current in seen:
                raise ValueError(f'Link loop: {current}')
            target = Path(os.path.abspath(current.parent / os.readlink(current)))
            secure(target, tree=True, seen=seen | {current}, found=found)
    if tree and path.is_dir():
        for child in path.iterdir():
            secure(child, tree=True, seen=seen, found=found)


def audit(found=None):
    secure(ROOT)
    for name in ('.dotfiles', '.dotfiles-backup', '.config', '.config/tmux',
                 '.local', '.local/share', '.local/state', '.cache'):
        path = ROOT / name
        secure(path, found=found)
        if path.is_symlink():
            raise ValueError(f'Redirected install parent: {path}')
    for name in ('.oh-my-zsh', '.local/bin', '.local/opt', '.local/state/dotfiles',
                 '.zshrc.local', '.alias.local', '.zshenv', '.zprofile', '.zlogin', '.zlogout'):
        secure(ROOT / name, tree=True, found=found)
        secure(ROOT / (name + '.zwc'), tree=True, found=found)
    for pattern in ('p10k-*', '.zcompdump*'):
        directory = ROOT / '.cache' if pattern == 'p10k-*' else ROOT
        for path in directory.glob(pattern):
            secure(path, tree=True, found=found)
    # Replaced links are backed up as links, never followed for writing.
    for name in MANAGED:
        path = ROOT / name
        compiled = Path(str(path) + '.zwc')
        if compiled.exists() or compiled.is_symlink():
            raise ValueError(f'Remove or back up stale compiled config before installing: {compiled}')
        if path.is_dir() and not path.is_symlink() and name not in LINK_SOURCE:
            raise ValueError(f'Expected a config file, found a directory: {path}')
        if path.exists() and not path.is_symlink() and not path.is_file():
            raise ValueError(f'Expected a config file, found a special file: {path}')


def account(lookup, number):
    try:
        return lookup(number)[0]
    except KeyError:
        return str(number)


def repair(found, yes):
    """Show every ownership/mode problem at once; fix them only after a yes."""
    print(f'{len(found)} path(s) under /root are not root-owned or are writable by group/others:')
    for path in sorted(found):
        info = found[path]
        kind = 'link' if stat.S_ISLNK(info.st_mode) else f'{stat.S_IMODE(info.st_mode):04o}'
        print(f'  {account(pwd.getpwuid, info.st_uid)}:{account(grp.getgrgid, info.st_gid)}  {kind:>4}  {path}')
    print('Check that nothing in this list was put there by someone else.', flush=True)
    if yes:
        raise ValueError('these need a look first (--yes never changes them); '
                         'to fix: sudo chown -R root:root /root && sudo chmod -R go-w /root')
    with open('/dev/tty', 'w') as prompt, open('/dev/tty', 'r') as reply:
        prompt.write('Make these root-owned and remove group/other write, then continue? [y/N] ')
        prompt.flush()
        if reply.readline().strip().lower() != 'y':
            raise ValueError('nothing changed')
    # Parents sort before their children, so each path's parents are already
    # root-owned when it is changed. Files are changed through a descriptor
    # opened without following links, so a swapped-in link is never followed.
    for path in sorted(found):
        info = os.lstat(path)
        if stat.S_ISLNK(info.st_mode):
            os.chown(path, 0, 0, follow_symlinks=False)
            continue
        flags = os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK | os.O_CLOEXEC
        fd = os.open(path, flags | (os.O_DIRECTORY if stat.S_ISDIR(info.st_mode) else 0))
        try:
            opened = os.fstat(fd)
            if (opened.st_dev, opened.st_ino) != (info.st_dev, info.st_ino):
                raise ValueError(f'Changed while repairing: {path}')
            os.fchown(fd, 0, 0)
            os.fchmod(fd, stat.S_IMODE(opened.st_mode) & ~0o022)
        finally:
            os.close(fd)
    print(f'Repaired {len(found)} path(s).', flush=True)


def receive(revision, yes):
    if os.geteuid() != 0 or not re.fullmatch(r'[0-9a-f]{40,64}', revision):
        raise ValueError('Receiver requires root and a snapshot ID')
    found = {}
    audit(found)
    if found:
        repair(found, yes)
        audit()
    data = sys.stdin.buffer.read(8 * 1024 * 1024 + 1)
    if len(data) > 8 * 1024 * 1024:
        raise ValueError('Root snapshot is unexpectedly large')
    contents = {}
    with tarfile.open(fileobj=io.BytesIO(data)) as archive:
        for item in archive:
            if item.isdir():
                continue
            allowed = item.name in FILES or NVIM_FILE.fullmatch(item.name)
            if not allowed or not item.isfile() or item.name in contents or len(contents) > len(FILES) + NVIM_MAX:
                raise ValueError(f'Unexpected file or link in snapshot: {item.name}')
            contents[item.name] = archive.extractfile(item).read()
    if not set(FILES) <= set(contents):
        raise ValueError('Incomplete root snapshot')
    destination = ROOT / '.dotfiles' / revision
    secure(destination, tree=True)
    print(f'Root shell preview: snapshot {revision[:12]} -> {destination}', flush=True)
    for name in MANAGED:
        path = ROOT / name
        source = destination / LINK_SOURCE.get(name, 'linux/' + name)
        if path.is_symlink() and os.readlink(path) == str(source):
            action = 'already linked'
        else:
            action = 'replace with timestamped backups' if path.exists() or path.is_symlink() else 'create'
        print(f'  {path}: {action}')
    if NIXOS:
        print('  Packages and the login shell are managed by NixOS.')
    else:
        print('  /root/.oh-my-zsh: root-owned upstream plugins; root login shell: zsh')
        print('  /root/.local/bin/lazydocker: pinned release, checksum-checked')
        print('  /root/.local/opt/nvim: latest Neovim release, checksum-checked')
    print('  Local overrides kept; no system packages, fonts or normal-user config copied.', flush=True)
    if not yes:
        # A buffered read/write stream (r+) requires seeking; a TTY cannot seek.
        # Keep separate streams while stdin remains reserved for the archive.
        with open('/dev/tty', 'w') as prompt, open('/dev/tty', 'r') as reply:
            prompt.write('Apply [a], or quit [q]? ')
            prompt.flush()
            if reply.readline().strip().lower() != 'a':
                print('Nothing changed.')
                return
    os.umask(0o077)
    destination.mkdir(parents=True, exist_ok=True, mode=0o700)
    for name, content in {**contents, '.revision': (revision + '\n').encode()}.items():
        path = destination / name
        if path.is_symlink():
            raise ValueError(f'Snapshot must contain regular files: {path}')
        if path.exists():
            if path.read_bytes() != content:
                raise ValueError(f'Existing snapshot differs: {path}')
        else:
            path.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
            with path.open('xb') as output:
                output.write(content)
            path.chmod(0o600)
    secure(destination, tree=True)
    environment = {'HOME': '/root', 'USER': 'root', 'LOGNAME': 'root', 'PATH': SAFE_PATH,
                   'LANG': 'C.UTF-8', 'TERM': os.environ.get('TERM', 'xterm-256color')}
    os.chdir(ROOT)
    os.execve(BASH, ['bash', str(destination / 'install.sh'), '--root-apply', '--yes'], environment)


def main():
    if len(sys.argv) > 1 and sys.argv[1] == '--receive':
        receive(sys.argv[2], sys.argv[3] == 'yes')
    elif len(sys.argv) > 1 and sys.argv[1] == '--audit':
        path = Path(sys.argv[2]).absolute()
        if os.geteuid() != 0 or path.parent != ROOT / '.dotfiles' or not re.fullmatch(r'[0-9a-f]{40,64}', path.name):
            raise ValueError('Internal root mode requires a root-owned snapshot')
        audit()
        secure(path, tree=True)
    else:
        if os.geteuid() == 0:
            raise ValueError('Invoke ./install.sh root --sudo as your normal user')
        repo = Path(__file__).resolve().parents[1]
        revision, payload, receiver = snapshot(repo)
        # -I and env -i exclude user Python modules, shell hooks and PATH overrides.
        subprocess.run(['sudo', str(SYSTEM_BIN / 'env'), '-i', 'HOME=/root', f'PATH={SAFE_PATH}',
                        'LANG=C.UTF-8', f'TERM={os.environ.get("TERM", "xterm-256color")}',
                        PYTHON, '-I', '-c', receiver, '--receive', revision,
                        sys.argv[1] if len(sys.argv) > 1 else 'no'], input=payload, check=True)


if __name__ == '__main__':
    try:
        main()
    except subprocess.CalledProcessError as error:
        # The sudo argv includes the whole receiver: never dump it on failure.
        sys.exit(f'Root install stopped: {error.cmd[0]} failed (exit {error.returncode}); see the error above.')
    except (ValueError, OSError, tarfile.TarError) as error:
        sys.exit(f'Root install stopped: {error}')
