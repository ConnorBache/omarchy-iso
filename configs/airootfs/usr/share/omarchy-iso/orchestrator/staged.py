"""Fail-closed gate for the RAM-backed, Windows-staged installer.

The ordinary ISO still refuses to partition its own live medium. Only the
unallocated gap after the original, now detached staging partition qualifies.
"""
from __future__ import annotations

import json
from pathlib import Path
import re
import subprocess
import sys
import tempfile

MARKER = Path("/run/omarchy-staged")
CMDLINE = Path("/proc/cmdline")
SYSFS = Path("/sys/class/block")
EFI = Path("/sys/firmware/efi")
DATA = "ebd0a0a2-b9e5-4433-87c0-68b6b72699c7"
ESP = "c12a7328-f81f-11d2-ba4b-00a0c93ec93b"
MSR = "e3c9e316-0b5c-4db8-817d-f92df00215ae"
RECOVERY = "de94bba4-06d1-4d40-a16a-bfd50179d6ac"
LINUX = "0fc63daf-8483-4772-8e79-3d69d8477de4"
MIB = 1024 ** 2
GIB = 1024 ** 3
MIN_GAP = 64 * GIB


def require(condition, reason):
    if not condition:
        raise RuntimeError(f"Windows staged installation stopped: {reason}")


def stage_id():
    """Any indication of staging needs both independent boot markers."""
    if not CMDLINE.exists() and not sys.platform.startswith("linux") and not MARKER.exists():
        return None  # Non-Linux tests and configurator previews.
    args = [a for a in CMDLINE.read_text().split() if a.split("=", 1)[0] == "omarchy_stage"]
    if not args and not MARKER.exists() and not MARKER.is_symlink():
        return None
    require(MARKER.is_file() and not MARKER.is_symlink(), "missing RAM staging marker")
    tag = MARKER.read_bytes().removesuffix(b"\n").decode("ascii")
    require(re.fullmatch(r"[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}", tag)
            and tag != "00000000-0000-0000-0000-000000000000"
            and args == ["omarchy_stage=" + tag], "invalid or conflicting staging markers")
    return tag


def run(*args):
    return subprocess.run(args, check=True, capture_output=True, text=True, timeout=20).stdout.strip()


def assert_idle(node):
    name = node["name"]
    holders = SYSFS / name / "holders"
    require(node["mountpoints"] in ([], [None]) and not any(holders.iterdir())
            and not node.get("children"), f"{name} is mounted or held by another device")


def check_windows_boot(esp):
    with tempfile.TemporaryDirectory(dir="/run") as tmp:
        run("mount", "-t", "vfat", "-o", "ro,nodev,nosuid,noexec", esp, tmp)
        try:
            require((Path(tmp) / "EFI/Microsoft/Boot/bootmgfw.efi").is_file(), "no Windows boot manager")
        finally:
            run("umount", tmp)


def layout(parts, sector, end, tag):
    """Derive a unique byte interval, end exclusive, from on-disk GPT entries."""
    require(sector in (512, 4096), "unknown sector size")
    parts = sorted(parts, key=lambda p: p["start"])
    stops = [p["start"] for p in parts[1:]] + [end]
    gaps = []
    index = None
    for i, (p, stop) in enumerate(zip(parts, stops)):
        first = p["start"] + p["size"]
        require(p["size"] > 0 and p["start"] > 0 and first <= stop, "invalid partition geometry")
        if p["uuid"].lower() == tag:
            require(index is None and p["type"].lower() == DATA and 8 * GIB <= p["size"] * sector <= 16 * GIB,
                    "invalid staging entry")
            index = i
        if (stop - first) * sector >= MIN_GAP:
            gaps.append((i, first * sector, stop * sector))
    require(index and len(gaps) == 1 and gaps[0][0] == index,
            "need one unallocated gap of at least 64 GiB immediately after OMASTAGE")
    prev = parts[index - 1]
    require(prev["type"].lower() == DATA and
            0 <= (parts[index]["start"] - prev["start"] - prev["size"]) * sector < MIB,
            "OMASTAGE must immediately follow the Windows volume")
    _, start, stop = gaps[0]
    start = (start + MIB - 1) // MIB * MIB
    stop = stop // MIB * MIB
    require(stop - start >= MIN_GAP, "insufficient aligned space after OMASTAGE")
    return start, stop


def _table(tag):
    require(EFI.is_dir(), "UEFI boot required")
    mount = run("findmnt", "-nro", "FSTYPE,OPTIONS", "--mountpoint", "/run/archiso/bootmnt").split()
    require(len(mount) == 2 and mount[0] == "tmpfs" and "ro" in mount[1].split(","),
            "installer not detached into read-only RAM")
    rows = json.loads(run("lsblk", "--json", "--bytes", "--tree", "-o",
                          "NAME,TYPE,SIZE,RM,RO,TRAN,PARTUUID,PARTTYPE,FSTYPE,FSVER,LABEL,MOUNTPOINTS"))["blockdevices"]
    matches = [d for d in rows for p in d.get("children", []) if p.get("partuuid") == tag]
    require(len(matches) == 1, "missing or duplicate staging partition")
    disk = matches[0]
    require(disk["type"] == "disk" and disk["ro"] is False and disk["rm"] is False
            and disk["tran"] in ("nvme", "ata", "sata", "sas") and re.fullmatch(r"(?:nvme\d+n\d+|sd[a-z]+)", disk["name"]),
            "unsupported or removable target")
    parts = disk.pop("children")
    assert_idle(disk)
    path = "/dev/" + disk["name"]
    run("sfdisk", "--verify", path)
    table = json.loads(run("sfdisk", "--json", path))["partitiontable"]
    entries = table["partitions"]
    sector = table["sectorsize"]
    require(table["label"] == "gpt" and table["unit"] == "sectors" and table["device"] == path
            and len(entries) == len(parts) and (table["lastlba"] + 1) * sector <= disk["size"],
            "need a consistent GPT partition table")
    devices = {"/dev/" + p["name"]: p for p in parts}
    require(table["id"] and len({p["uuid"].lower() for p in entries}) == len(entries)
            and len({p["node"] for p in entries}) == len(entries) == len(devices),
            "missing disk identity or duplicate partition")
    for entry in entries:
        node = entry["node"]
        part = devices[node]
        assert_idle(part)
        kind = entry["type"].lower()
        # sysfs reports 512-byte units even on disks with 4096-byte logical sectors.
        require(part["type"] == "part" and part["partuuid"] == entry["uuid"].lower()
                and part["parttype"] == kind and part["size"] == entry["size"] * sector
                and int((SYSFS / part["name"] / "start").read_text()) * 512 == entry["start"] * sector,
                "kernel and on-disk partition tables disagree")
    return table, devices, (disk["name"], disk["size"], disk["tran"])


def inspect_disk(tag, ctx=None):
    table, devices, identity = _table(tag)
    entries = table["partitions"]
    start, stop = layout(entries, table["sectorsize"], table["lastlba"] + 1, tag)
    esps = []
    windows = 0
    for entry in entries:
        node, kind = entry["node"], entry["type"].lower()
        part = devices[node]
        fs = part["fstype"]
        if part["partuuid"] == tag:
            require(part["label"] == "OMASTAGE" and fs == "vfat" and part["fsver"] == "FAT32",
                    "unexpected staging filesystem")
        elif kind == ESP and fs == "vfat":
            esps.append(node)
        elif kind == DATA and fs == "ntfs":
            windows += 1
        elif not ((kind == MSR and fs is None) or (kind == RECOVERY and fs in ("ntfs", "vfat"))):
            raise RuntimeError(f"Unknown or encrypted partition {node}. Fully decrypt BitLocker before staging.")
    require(windows == 1 and len(esps) == 1, "need one unencrypted Windows volume and one EFI partition")
    check_windows_boot(esps[0])
    if ctx is not None:
        snapshot = (identity, table)
        require(getattr(ctx, "_staged_gpt", snapshot) == snapshot, "GPT changed since preflight")
        ctx._staged_gpt = snapshot
    return table["device"], start, stop


def check_mode(ctx):
    tag = stage_id()
    config = getattr(ctx, "omarchy_install", {}) or {}
    if not tag and "staged_partuuid" not in config:
        return None
    plan = config.get("free_space_plan")
    require(tag and tag == config.get("staged_partuuid") and ctx.is_protected and not ctx.defer_provisioning
            and isinstance(plan, dict) and plan.get("needs_mklabel") is False
            and ctx.user_configuration.get("disk_config") == {"config_type": "pre_mounted_config", "mountpoint": "/mnt"}
            and ctx.target == Path("/mnt") and ctx.user_credentials.get("encryption_password"),
            "only interactive protected free-space installation is allowed")
    return tag


def check_plan(ctx, plan):
    tag = check_mode(ctx)
    if tag:
        disk, start, stop = inspect_disk(tag, ctx)
        require(plan["disk"] == disk and plan["efi_start_b"] == start and plan["efi_end_b"] == start + 2 * GIB
                and plan["root_start_b"] == start + 2 * GIB + MIB and plan["root_end_b"] == stop,
                "installation plan differs from the verified free space")


def check_created(ctx, efi, root):
    """Before formatting, prove the only GPT changes are the requested two additions."""
    tag = check_mode(ctx)
    require(tag and hasattr(ctx, "_staged_gpt"), "missing original GPT")
    identity, original = ctx._staged_gpt
    # Setting the ESP flag changes the GPT type after mkpart. A queue
    # settle alone may still leave lsblk reporting the initial FAT type.
    # Refresh only the two new nodes, then require full agreement as usual.
    old_nodes = {p["node"] for p in original["partitions"]}
    require(efi != root and not old_nodes.intersection({efi, root})
            and all(re.fullmatch(re.escape(original["device"]) + r"p?[1-9][0-9]*", p) for p in (efi, root)),
            "invalid new partition paths")
    run("udevadm", "trigger", "--action=change", "--settle", efi, root)
    table, _, current = _table(tag)
    new = {p["node"]: p for p in table["partitions"] if p["node"] not in old_nodes}
    table["partitions"] = [p for p in table["partitions"] if p["node"] in old_nodes]
    require(identity == current and table == original and len(new) == 2 and set(new) == {efi, root},
            "unexpected change to original disk, partitions or device paths")
    sector = table["sectorsize"]
    start, stop = layout(original["partitions"], sector, table["lastlba"] + 1, tag)
    for node, kind, first, end in ((efi, ESP, start, start + 2 * GIB),
                                   (root, LINUX, start + 2 * GIB + MIB, stop)):
        part = new[node]
        require(part["type"].lower() == kind and part["start"] * sector == first
                and (part["start"] + part["size"]) * sector == end
                and re.fullmatch(r"[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}", part["uuid"].lower())
                and part["uuid"] != "00000000-0000-0000-0000-000000000000",
                f"unexpected new partition on {node}")


if __name__ == "__main__":
    try:
        identity = stage_id()
        if sys.argv[1:] == ["mode"]:
            print(identity or "")
        else:
            require(identity and sys.argv[1:] == ["disk"], "missing staged boot identity")
            print(*inspect_disk(identity))
    except (OSError, RuntimeError, ValueError, TypeError, KeyError, subprocess.SubprocessError) as error:
        sys.exit(str(error))
