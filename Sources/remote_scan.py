import base64
import heapq
import json
import os
import re
import stat
import sys
import time

SYSTEM_TYPES = {
    "autofs", "binfmt_misc", "bpf", "cgroup", "cgroup2", "configfs", "debugfs",
    "devpts", "devtmpfs", "efivarfs", "fusectl", "hugetlbfs", "mqueue", "nsfs",
    "proc", "pstore", "ramfs", "rpc_pipefs", "securityfs", "squashfs", "sysfs",
    "tmpfs", "tracefs",
}


def emit(kind, **fields):
    print(json.dumps(dict(kind=kind, **fields), separators=(",", ":")))


def mount_text(text):
    raw = os.fsencode(text)
    return os.fsdecode(re.sub(rb"\\([0-7]{3})", lambda match: bytes([int(match[1], 8)]), raw))


def displayable(text):
    return not any(0xD800 <= ord(character) <= 0xDFFF for character in text)


def mounts():
    result = {}
    with open("/proc/self/mountinfo", encoding="utf-8", errors="surrogateescape") as table:
        for line in table:
            before, after = line.rstrip("\n").split(" - ", 1)
            mount_id, _, device, root, path, *_ = before.split()
            fs_type, source, *_ = after.split()
            result[mount_text(path)] = (mount_id, device, mount_text(root), fs_type, mount_text(source))
    return result


def mount_id_for(descriptor):
    with open(f"/proc/self/fdinfo/{descriptor}", encoding="utf-8") as info:
        for line in info:
            if line.startswith("mnt_id:"):
                return line.split()[1]
    raise OSError("Linux did not report the directory's mount ID")


def volume_identity(path, record, boot_id):
    mount_id, device, root, fs_type, source = record
    entry = os.stat(path)
    numbers = os.statvfs(path)
    identity = json.dumps([boot_id, mount_id, device, root, fs_type, source,
                           entry.st_dev, entry.st_ino, numbers.f_fsid])
    return {
        "path": path, "identity": identity, "capacity": numbers.f_frsize * numbers.f_blocks or None,
        "available": numbers.f_frsize * max(0, numbers.f_bavail),
        "usedFraction": ((numbers.f_blocks - numbers.f_bfree) /
                         (numbers.f_blocks - numbers.f_bfree + max(0, numbers.f_bavail)))
        if numbers.f_blocks > numbers.f_bfree else 0,
    }


def discover(records, boot_id):
    volumes = []
    primary = {(record[1], record[3], record[4]) for record in records.values() if record[2] == "/"}
    for path, record in sorted(records.items()):
        if record[3] in SYSTEM_TYPES or path.startswith(("/proc/", "/sys/", "/dev/")):
            continue
        if path != "/" and record[2] != "/" and (record[1], record[3], record[4]) in primary:
            continue
        if not displayable(path):
            continue
        try:
            volume = volume_identity(path, record, boot_id)
            mode = os.stat(path).st_mode
        except OSError:
            continue
        if volume["capacity"] and stat.S_ISDIR(mode):
            volumes.append(volume)
    emit("volumes", volumes=volumes)


def open_folder(path, expected):
    descriptor = os.open(path, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW | os.O_CLOEXEC)
    info = os.fstat(descriptor)
    if (info.st_dev, info.st_ino) == (expected.st_dev, expected.st_ino):
        return descriptor
    os.close(descriptor)
    raise OSError("Directory changed during the scan")


def scan(request, records, boot_id):
    raw_root = request["path"]
    root = os.path.realpath(raw_root)
    expected_identity = request.get("identity")
    if expected_identity is not None and (root != raw_root or root not in records):
        emit("changed")
        return
    root_info = os.stat(root, follow_symlinks=False)
    with_descriptor = open_folder(root, root_info)
    try:
        current_mount = mount_id_for(with_descriptor)
        numbers = os.fstatvfs(with_descriptor)
    finally:
        os.close(with_descriptor)
    root_record = records.get(root)
    if expected_identity is not None and (
        root_record[0] != current_mount or volume_identity(root, root_record, boot_id)["identity"] != expected_identity
    ):
        emit("changed")
        return

    emit("root", path=root, capacity=numbers.f_frsize * numbers.f_blocks or None)
    limit = request["fileLimit"]
    pending = [(root, None, root_info)]
    directories = {}
    progress = dict(files=0, folders=0, bytes=0, skipped=0)
    last_update = time.monotonic()

    def report(force=False):
        nonlocal last_update
        now = time.monotonic()
        if force or now - last_update >= 0.125:
            emit("progress", progress=progress)
            last_update = now

    while pending:
        path, parent, expected = pending.pop()
        kept = []
        children = []
        size = count = 0
        try:
            descriptor = open_folder(path, expected)
            try:
                if mount_id_for(descriptor) != current_mount:
                    raise OSError("Directory crossed a mount boundary")
                with os.scandir(descriptor) as entries:
                    for entry in entries:
                        child = os.path.join(path, entry.name)
                        try:
                            if child in records or not displayable(entry.name):
                                raise OSError("Entry is outside the scan scope")
                            info = entry.stat(follow_symlinks=False)
                        except OSError:
                            progress["skipped"] += 1
                            report()
                            continue
                        if info.st_dev != root_info.st_dev:
                            progress["skipped"] += 1
                        elif stat.S_ISDIR(info.st_mode):
                            children.append((child, path, info))
                        elif stat.S_ISREG(info.st_mode):
                            size += info.st_size
                            count += 1
                            progress["files"] += 1
                            progress["bytes"] += info.st_size
                            row = (info.st_size, entry.name)
                            if len(kept) < limit:
                                heapq.heappush(kept, row)
                            else:
                                heapq.heappushpop(kept, row)
                        else:
                            progress["skipped"] += 1
                        report()
            finally:
                os.close(descriptor)
        except OSError:
            if parent is None:
                raise
            progress["skipped"] += 1
            if not count and not children:
                report()
                continue
        directories[path] = dict(parent=parent, bytes=size, fileCount=count, directFileCount=count, files=kept)
        progress["folders"] += 1
        pending.extend(children)
        report()

    for path in reversed(directories):
        folder = directories[path]
        parent = folder["parent"]
        if parent is not None:
            directories[parent]["bytes"] += folder["bytes"]
            directories[parent]["fileCount"] += folder["fileCount"]
        emit("folder", path=path, **folder)
    if expected_identity is not None:
        mounted = mounts().get(root)
        try:
            unchanged = mounted is not None and volume_identity(root, mounted, boot_id)["identity"] == expected_identity
        except OSError:
            unchanged = False
        if not unchanged:
            emit("changed")
            return
    report(force=True)
    emit("done")


def main():
    if sys.platform != "linux":
        emit("error", message="This SSH scanner requires Linux.")
        return
    request = json.loads(base64.b64decode(sys.argv[1]))
    with open("/proc/sys/kernel/random/boot_id", encoding="ascii") as boot:
        boot_id = boot.read().strip()
    records = mounts()
    if request["operation"] == "volumes":
        discover(records, boot_id)
    else:
        scan(request, records, boot_id)


try:
    main()
except BrokenPipeError:
    sys.exit(1)
except OSError as error:
    emit("error", message=f"Cannot read remote filesystem: {error.strerror or str(error)}")
