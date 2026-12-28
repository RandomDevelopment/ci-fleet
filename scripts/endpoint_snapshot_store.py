#!/usr/bin/env python3
"""Protected local snapshot reads and atomic endpoint publication."""

from __future__ import annotations

from contextlib import contextmanager
import errno
import fcntl
import io
import json
import math
import os
from pathlib import Path
import stat
import time
from typing import Any


OWNER_UID = 0
INITIAL_GID = 0
MAX_ENDPOINT_BYTES = 64 * 1024
MAX_JOB_BYTES = 4 * 1024 * 1024
MAX_EXPORT_BYTES = 16 * 1024 * 1024
MAX_JSON_DEPTH = 32
READ_TIMEOUT_SECONDS = 2.0
DIRECTORY_FLAGS = os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW | os.O_CLOEXEC
READ_FLAGS = os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK | os.O_CLOEXEC
EXPORT_NAMES = {"endpoint.json", "endpoint.json.tmp", "jobs.json", "jobs.json.tmp"}


class StoreError(ValueError):
    def __init__(self, code: str) -> None:
        self.code = code
        super().__init__(code)


def _require(condition: bool, code: str) -> None:
    if not condition:
        raise StoreError(code)


def _os_error(error: OSError) -> StoreError:
    if error.errno == errno.ENOENT:
        return StoreError("not_found")
    if error.errno in {errno.ELOOP, errno.ENOTDIR, errno.EISDIR}:
        return StoreError("unsafe_path")
    return StoreError("io")


def _no_acl(descriptor: int, code: str) -> None:
    for name in ("system.posix_acl_access", "system.posix_acl_default"):
        try:
            os.getxattr(descriptor, name)
        except OSError as error:
            _require(error.errno in (errno.ENODATA, errno.ENOTSUP), code)
        else:
            raise StoreError(code)


def _directory(metadata: os.stat_result, *, sticky_tmp: bool = False) -> None:
    _require(stat.S_ISDIR(metadata.st_mode) and metadata.st_uid in {0, OWNER_UID}, "unsafe_path")
    writable = metadata.st_mode & 0o022
    _require(not writable or sticky_tmp and metadata.st_uid == 0 and bool(metadata.st_mode & stat.S_ISVTX),
             "unsafe_path")


def _open_directory(path: Path, *, sticky_directory: Path | None = None) -> int:
    _require(path.is_absolute() and ".." not in path.parts, "unsafe_path")
    descriptor = os.open("/", DIRECTORY_FLAGS)
    try:
        _directory(os.fstat(descriptor))
        current = Path("/")
        for name in path.parts[1:]:
            child = os.open(name, DIRECTORY_FLAGS, dir_fd=descriptor)
            os.close(descriptor)
            descriptor = child
            current /= name
            _directory(os.fstat(descriptor), sticky_tmp=current in (Path("/tmp"), sticky_directory))
        return descriptor
    except BaseException:
        os.close(descriptor)
        raise


def _regular(metadata: os.stat_result, *, modes: tuple[int, ...], max_bytes: int,
             gid: int | None = None) -> None:
    _require(stat.S_ISREG(metadata.st_mode) and metadata.st_uid == OWNER_UID
             and metadata.st_nlink == 1 and stat.S_IMODE(metadata.st_mode) in modes
             and (gid is None or metadata.st_gid == gid), "unsafe_file")
    _require(metadata.st_size <= max_bytes, "too_large")


def _read_at(directory_fd: int, name: str, *, modes: tuple[int, ...], max_bytes: int,
             gid: int | None = None) -> bytes:
    before = os.stat(name, dir_fd=directory_fd, follow_symlinks=False)
    _regular(before, modes=modes, max_bytes=max_bytes, gid=gid)
    descriptor = os.open(name, READ_FLAGS, dir_fd=directory_fd)
    try:
        actual = os.fstat(descriptor)
        _regular(actual, modes=modes, max_bytes=max_bytes, gid=gid)
        if gid is not None:
            _no_acl(descriptor, "unsafe_file")
        _require((before.st_dev, before.st_ino) == (actual.st_dev, actual.st_ino), "unsafe_file")
        deadline = time.monotonic() + READ_TIMEOUT_SECONDS
        value = io.BytesIO()
        while True:
            _require(time.monotonic() <= deadline, "io")
            block = os.read(descriptor, min(65536, max_bytes + 1 - value.tell()))
            if not block:
                return value.getvalue()
            value.write(block)
            _require(value.tell() <= max_bytes, "too_large")
    finally:
        os.close(descriptor)


def read_bytes(path: Path, *, modes: tuple[int, ...] = (0o600,), max_bytes: int = MAX_ENDPOINT_BYTES,
               gid: int | None = None, directory_mode: int | None = None) -> bytes:
    _require(type(max_bytes) is int and max_bytes > 0, "invalid_argument")
    directory_fd = None
    try:
        directory_fd = _open_directory(path.parent)
        if directory_mode is not None:
            metadata = os.fstat(directory_fd)
            _require(metadata.st_uid == OWNER_UID and stat.S_IMODE(metadata.st_mode) == directory_mode, "unsafe_path")
            _no_acl(directory_fd, "unsafe_path")
        return _read_at(directory_fd, path.name, modes=modes, max_bytes=max_bytes, gid=gid)
    except OSError as error:
        raise _os_error(error) from None
    finally:
        if directory_fd is not None:
            os.close(directory_fd)


def check_file(path: Path, *, modes: tuple[int, ...], max_bytes: int) -> None:
    """Check presence and metadata without opening the file."""
    directory_fd = None
    try:
        directory_fd = _open_directory(path.parent)
        metadata = os.stat(path.name, dir_fd=directory_fd, follow_symlinks=False)
        _regular(metadata, modes=modes, max_bytes=max_bytes)
        _require(metadata.st_size > 0, "invalid_argument")
    except OSError as error:
        raise _os_error(error) from None
    finally:
        if directory_fd is not None:
            os.close(directory_fd)


def read_selection(path: Path) -> str:
    """Read an installer's selection pointer without following it."""
    directory_fd = None
    try:
        directory_fd = _open_directory(path.parent)
        metadata = os.stat(path.name, dir_fd=directory_fd, follow_symlinks=False)
        _require(stat.S_ISLNK(metadata.st_mode) and metadata.st_uid == OWNER_UID
                 and metadata.st_nlink == 1, "unsafe_file")
        return os.readlink(path.name, dir_fd=directory_fd)
    except OSError as error:
        raise _os_error(error) from None
    finally:
        if directory_fd is not None:
            os.close(directory_fd)


def _unique_object(pairs: list[tuple[str, Any]]) -> dict[str, Any]:
    value: dict[str, Any] = {}
    for key, item in pairs:
        _require(key not in value, "invalid_json")
        value[key] = item
    return value


def _reject_constant(value: str) -> None:
    raise StoreError("invalid_json")


def _finite_float(value: str) -> float:
    result = float(value)
    _require(math.isfinite(result), "invalid_json")
    return result


def decode_json(value: bytes, *, max_bytes: int = MAX_ENDPOINT_BYTES) -> dict[str, Any]:
    _require(type(max_bytes) is int and max_bytes > 0, "invalid_argument")
    _require(isinstance(value, bytes), "invalid_json")
    _require(len(value) <= max_bytes, "too_large")
    try:
        result = json.loads(value.decode("utf-8"), object_pairs_hook=_unique_object,
                            parse_constant=_reject_constant, parse_float=_finite_float)
    except (UnicodeError, ValueError, RecursionError):
        raise StoreError("invalid_json") from None
    _require(isinstance(result, dict), "invalid_json")
    pending = [(result, 1)]
    while pending:
        item, depth = pending.pop()
        _require(depth <= MAX_JSON_DEPTH, "invalid_json")
        children = item.values() if isinstance(item, dict) else item if isinstance(item, list) else ()
        pending.extend((child, depth + 1) for child in children if isinstance(child, (dict, list)))
    return result


def read_json(path: Path, *, modes: tuple[int, ...] = (0o600,), max_bytes: int = MAX_ENDPOINT_BYTES,
              gid: int | None = None) -> dict[str, Any]:
    return decode_json(read_bytes(path, modes=modes, max_bytes=max_bytes, gid=gid), max_bytes=max_bytes)


def _open_exports(base: Path, observer_gid: int) -> int:
    _require(type(observer_gid) is int and 0 <= observer_gid < 2**32 - 1, "invalid_argument")
    base_fd = _open_directory(base)
    exports_fd = None
    try:
        metadata = os.fstat(base_fd)
        _require(metadata.st_uid == OWNER_UID and metadata.st_gid == observer_gid
                 and stat.S_IMODE(metadata.st_mode) == 0o750, "unsafe_path")
        _no_acl(base_fd, "unsafe_path")
        exports_fd = os.open("exports", DIRECTORY_FLAGS, dir_fd=base_fd)
        metadata = os.fstat(exports_fd)
        _require(metadata.st_uid == OWNER_UID and metadata.st_gid == observer_gid
                 and stat.S_IMODE(metadata.st_mode) == 0o750, "unsafe_path")
        _no_acl(exports_fd, "unsafe_path")
        return exports_fd
    except BaseException:
        if exports_fd is not None:
            os.close(exports_fd)
        raise
    finally:
        os.close(base_fd)


@contextmanager
def publication_lock(base: Path, observer_gid: int):
    descriptor = None
    try:
        descriptor = _open_exports(base, observer_gid)
        try:
            fcntl.flock(descriptor, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            raise StoreError("busy") from None
        yield descriptor
    except OSError as error:
        raise _os_error(error) from None
    finally:
        if descriptor is not None:
            os.close(descriptor)


def _validate_exports(directory_fd: int, observer_gid: int) -> tuple[list[str], int]:
    metadata = os.fstat(directory_fd)
    _require(stat.S_ISDIR(metadata.st_mode) and metadata.st_uid == OWNER_UID
             and metadata.st_gid == observer_gid and stat.S_IMODE(metadata.st_mode) == 0o750, "unsafe_path")
    _no_acl(directory_fd, "unsafe_path")
    temporary = []
    total = 0
    with os.scandir(directory_fd) as entries:
        for count, entry in enumerate(entries, 1):
            _require(count <= len(EXPORT_NAMES) and entry.name in EXPORT_NAMES, "unsafe_file")
            metadata = entry.stat(follow_symlinks=False)
            limit = MAX_ENDPOINT_BYTES if entry.name.startswith("endpoint.") else MAX_JOB_BYTES
            if entry.name.endswith(".tmp"):
                _regular(metadata, modes=(0o600, 0o640), max_bytes=limit)
                _require(metadata.st_gid in {INITIAL_GID, observer_gid}
                         if stat.S_IMODE(metadata.st_mode) == 0o600 else metadata.st_gid == observer_gid,
                         "unsafe_file")
                temporary.append(entry.name)
            else:
                _regular(metadata, modes=(0o640,), max_bytes=limit, gid=observer_gid)
            if stat.S_IMODE(metadata.st_mode) == 0o640:
                descriptor = os.open(entry.name, READ_FLAGS, dir_fd=directory_fd)
                try:
                    actual = os.fstat(descriptor)
                    _regular(actual, modes=(0o640,), max_bytes=limit, gid=observer_gid)
                    _require((metadata.st_dev, metadata.st_ino) == (actual.st_dev, actual.st_ino), "unsafe_file")
                    _no_acl(descriptor, "unsafe_file")
                finally:
                    os.close(descriptor)
            total += metadata.st_size
            _require(total <= MAX_EXPORT_BYTES, "too_large")
    return temporary, total


def publish_endpoint(base: Path, snapshot: dict[str, Any], observer_gid: int, *, _directory_fd: int | None = None) -> None:
    _publish_export(base, snapshot, observer_gid, "endpoint.json", MAX_ENDPOINT_BYTES, _directory_fd)


def publish_jobs(base: Path, snapshot: dict[str, Any], observer_gid: int, *, directory_fd: int) -> None:
    _publish_export(base, snapshot, observer_gid, "jobs.json", MAX_JOB_BYTES, directory_fd)


def encode_json(value: dict[str, Any]) -> bytes:
    return (json.dumps(value, separators=(",", ":"), sort_keys=True, ensure_ascii=False,
                       allow_nan=False) + "\n").encode("utf-8")


def _publish_export(base: Path, snapshot: dict[str, Any], observer_gid: int, name: str,
                    limit: int, _directory_fd: int | None) -> None:
    _require(isinstance(snapshot, dict), "invalid_json")
    try:
        value = encode_json(snapshot)
    except (UnicodeError, TypeError, ValueError, RecursionError):
        raise StoreError("invalid_json") from None
    _require(len(value) <= limit, "too_large")
    directory_fd = _directory_fd
    temporary_fd = None
    try:
        if directory_fd is None:
            directory_fd = _open_exports(base, observer_gid)
            try:
                fcntl.flock(directory_fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
            except BlockingIOError:
                raise StoreError("busy") from None
        temporary, _ = _validate_exports(directory_fd, observer_gid)
        for abandoned in temporary:
            os.unlink(abandoned, dir_fd=directory_fd)
        _, total = _validate_exports(directory_fd, observer_gid)
        _require(total + len(value) <= MAX_EXPORT_BYTES, "too_large")
        temporary_name = name + ".tmp"
        temporary_fd = os.open(temporary_name, os.O_CREAT | os.O_EXCL | os.O_WRONLY
                               | os.O_NOFOLLOW | os.O_NONBLOCK | os.O_CLOEXEC, 0o600, dir_fd=directory_fd)
        os.fchmod(temporary_fd, 0o600)
        metadata = os.fstat(temporary_fd)
        _regular(metadata, modes=(0o600,), max_bytes=limit, gid=INITIAL_GID)
        _no_acl(temporary_fd, "unsafe_file")
        offset = 0
        while offset < len(value):
            written = os.write(temporary_fd, value[offset:])
            _require(written > 0, "io")
            offset += written
        os.fchown(temporary_fd, -1, observer_gid)
        os.fchmod(temporary_fd, 0o640)
        os.fsync(temporary_fd)
        os.close(temporary_fd)
        temporary_fd = None
        os.replace(temporary_name, name, src_dir_fd=directory_fd, dst_dir_fd=directory_fd)
        os.fsync(directory_fd)
    except OSError as error:
        raise _os_error(error) from None
    finally:
        if temporary_fd is not None:
            os.close(temporary_fd)
        if _directory_fd is None and directory_fd is not None:
            os.close(directory_fd)


def read_endpoint(base: Path, observer_gid: int, *, _directory_fd: int | None = None) -> dict[str, Any]:
    directory_fd = _directory_fd
    try:
        if directory_fd is None:
            directory_fd = _open_exports(base, observer_gid)
        _validate_exports(directory_fd, observer_gid)
        return decode_json(_read_at(directory_fd, "endpoint.json", modes=(0o640,),
                                   max_bytes=MAX_ENDPOINT_BYTES, gid=observer_gid))
    except OSError as error:
        raise _os_error(error) from None
    finally:
        if _directory_fd is None and directory_fd is not None:
            os.close(directory_fd)


def read_jobs(base: Path, observer_gid: int, *, directory_fd: int | None = None,
              cached: tuple | None = None) -> tuple[tuple, dict]:
    fd = directory_fd
    try:
        if fd is None:
            fd = _open_exports(base, observer_gid)
        identity = jobs_identity(fd, observer_gid)
        if cached is not None and cached[0] == identity:
            return cached
        value = _read_at(fd, "jobs.json", modes=(0o640,), max_bytes=MAX_JOB_BYTES, gid=observer_gid)
        return identity, decode_json(value, max_bytes=MAX_JOB_BYTES)
    except OSError as error:
        raise _os_error(error) from None
    finally:
        if directory_fd is None and fd is not None:
            os.close(fd)


def jobs_identity(directory_fd: int, observer_gid: int) -> tuple:
    try:
        _validate_exports(directory_fd, observer_gid)
        metadata = os.stat("jobs.json", dir_fd=directory_fd, follow_symlinks=False)
        _regular(metadata, modes=(0o640,), max_bytes=MAX_JOB_BYTES, gid=observer_gid)
        return metadata.st_dev, metadata.st_ino, metadata.st_size, metadata.st_ctime_ns
    except OSError as error:
        raise _os_error(error) from None
