"""Windows staging safety gates. All disk and mount probes are fixtures."""
import json
from pathlib import Path
import sys
import tempfile
from types import SimpleNamespace
import unittest
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[2] / "configs/airootfs"
sys.path.insert(0, str(ROOT / "usr/share/omarchy-iso"))
from orchestrator import staged as s

TAG = "aabc0000-1111-2222-3333-444444444444"
DISK = "/dev/nvme0n1"
G = s.GIB


class StageTests(unittest.TestCase):
    def setUp(self):
        temp = Path(self.enterContext(tempfile.TemporaryDirectory()))
        self.enterContext(patch.multiple(s, CMDLINE=temp / "cmdline", MARKER=temp / "mark", SYSFS=temp, EFI=temp))
        s.CMDLINE.write_text("quiet omarchy_stage=" + TAG)
        s.MARKER.write_bytes((TAG + "\n").encode())
        self.parts = []
        self.table = dict(device=DISK, id="original-gpt", label="gpt", unit="sectors", sectorsize=512,
                          lastlba=500 * G // 512 - 34, partitions=[])
        self.disk = dict(type="disk", name="nvme0n1", ro=False, rm=False, tran="nvme",
                         size=500 * G, mountpoints=[None], children=self.parts)
        (temp / self.disk["name"] / "holders").mkdir(parents=True)
        for i, (start, length, kind, fs) in enumerate((
                (1, 1, s.ESP, "vfat"), (2, 95, s.DATA, "ntfs"),
                (97, 8, s.DATA, "vfat"), (490, 9, s.RECOVERY, "ntfs")), 1):
            name = f"nvme0n1p{i}"
            (temp / name / "holders").mkdir(parents=True)
            (temp / name / "start").write_text(str(start * G // 512))
            uuid = TAG if i == 3 else str(i)
            self.parts.append(dict(name=name, type="part", size=length * G, partuuid=uuid,
                                   parttype=kind, fstype=fs, mountpoints=[None], fsver="FAT32", label="OMASTAGE"))
            self.table["partitions"].append(dict(node="/dev/" + name, type=kind, uuid=uuid,
                                                 start=start * G // 512, size=length * G // 512))
        self.mount = "tmpfs ro,nodev,nosuid"
        self.enterContext(patch.object(s, "run", self.probe))
        self.boot = self.enterContext(patch.object(s, "check_windows_boot"))
        self.plan = dict(disk=DISK, needs_mklabel=False, efi_start_b=105*G, efi_end_b=107*G,
                         root_start_b=107*G+s.MIB, root_end_b=490*G)
        self.ctx = SimpleNamespace(is_protected=True, defer_provisioning=False, target=Path("/mnt"),
            omarchy_install=dict(staged_partuuid=TAG, free_space_plan=self.plan),
            user_configuration=dict(disk_config=dict(config_type="pre_mounted_config", mountpoint="/mnt")),
            user_credentials=dict(encryption_password="fixture"))

    def probe(self, cmd, *args):
        if cmd == "udevadm":
            self.assertEqual(args[:3], ("trigger", "--action=change", "--settle"))
            self.assertEqual(set(args[3:]), {DISK + "p5", DISK + "p6"})
            return ""
        if cmd == "findmnt":
            return self.mount
        if cmd == "lsblk":
            return json.dumps({"blockdevices": [self.disk]})
        if cmd == "sfdisk" and args[0] == "--json":
            return json.dumps({"partitiontable": self.table})
        if cmd != "sfdisk" or args[0] != "--verify":
            self.fail(f"unexpected command {cmd}")

    def test_exact_plan_rechecked_at_execution(self):
        s.check_plan(self.ctx, self.plan)
        self.boot.assert_called_once_with("/dev/nvme0n1p1")
        self.parts[1]["mountpoints"] = ["/mnt/windows"]
        with self.assertRaises(RuntimeError):
            s.check_plan(self.ctx, self.plan)

    def test_command_and_marker_are_both_required(self):
        for cmd in ("", "omarchy_stage=bad", ("omarchy_stage=" + TAG + " ") * 2):
            s.CMDLINE.write_text(cmd)
            with self.assertRaises(RuntimeError):
                s.stage_id()
        s.MARKER.unlink()
        with self.assertRaises(RuntimeError):
            s.stage_id()
        s.CMDLINE.write_text("quiet")
        self.assertIsNone(s.check_mode(SimpleNamespace()))
        with self.assertRaises(RuntimeError):
            s.check_mode(self.ctx)

    def test_full_disk_deferred_and_missing_intent_refused(self):
        for attr, bad in (("is_protected", False), ("defer_provisioning", True),
                          ("omarchy_install", {}), ("user_configuration", {})):
            with self.subTest(attr=attr), patch.object(self.ctx, attr, bad), self.assertRaises(RuntimeError):
                s.check_mode(self.ctx)

    def test_wrong_disk_mklabel_and_any_changed_range_refused(self):
        for field, value in self.plan.items():
            bad = "/dev/sda" if field == "disk" else True if field == "needs_mklabel" else value + 1
            with self.subTest(field=field), patch.dict(self.plan, {field: bad}), self.assertRaises(RuntimeError):
                s.check_plan(self.ctx, self.plan)

    def test_health_and_identity_refusals(self):
        for obj, changes in ((self.disk, {"ro": True}), (self.table, {"label": "dos"}),
                             (self.parts[0], {"fstype": "ntfs"}), (self.parts[1], {"fstype": "BitLocker"}),
                             (self.parts[2], {"label": "OTHER"}), (self.parts[2], {"fsver": "FAT16"}),
                             (self.parts[3], {"partuuid": TAG}), (self.parts[3], {"size": 512})):
            with self.subTest(changes=changes), patch.dict(obj, changes), self.assertRaises(RuntimeError):
                s.inspect_disk(TAG)
        (s.SYSFS / "nvme0n1p1/holders/dm-0").touch()
        with self.assertRaises(RuntimeError):
            s.inspect_disk(TAG)

    def test_no_active_boot_disk_or_ambiguous_gaps(self):
        for mount in ("vfat ro", "tmpfs rw", ""):
            with patch.object(self, "mount", mount), self.assertRaises(RuntimeError):
                s.inspect_disk(TAG)
        for idx, field, n in ((3, "start", 152), (1, "size", 1), (2, "start", 95), (2, "size", 23)):
            with patch.dict(self.table["partitions"][idx], {field: n * G // 512}), self.assertRaises(RuntimeError):
                s.inspect_disk(TAG)

    def test_staged_ui_has_no_fallback(self):
        src = (ROOT / "root/configurator").read_text(encoding="utf-8")
        block = src.split("stage_region=$(", 1)[1].split("elif $defer_provisioning", 1)[0]
        self.assertIn("run_partition_decide || abort", block)
        self.assertIn('install_target="free_space"', block)
        self.assertNotIn("full_disk", block)
        self.assertIn('[[ -z $staged_id ]] || abort', src.split("not_enough_space() {")[1].split("}", 2)[0])
        auto = (ROOT / "root/.automated_script.sh").read_text(encoding="utf-8")
        self.assertIn("if [[ -z $staged_id && -f /usr/share/omarchy-iso/oem-install", auto)
        self.assertIn("elif [[ -z $staged_id && (", auto)

    def new_partitions(self):
        s.check_plan(self.ctx, self.plan)
        sector = self.table["sectorsize"]
        nodes = []
        for i, kind, role in ((5, s.ESP, "efi"), (6, s.LINUX, "root")):
            name = f"nvme0n1p{i}"
            nodes.append("/dev/" + name)
            start = self.plan[role + "_start_b"]
            size = self.plan[role + "_end_b"] - start
            (s.SYSFS / name / "holders").mkdir(parents=True)
            (s.SYSFS / name / "start").write_text(str(start // 512))
            guid = f"0abc0000-1111-2222-3333-44444444444{i}"
            self.parts.append(dict(name=name, type="part", size=size, partuuid=guid,
                                   parttype=kind, mountpoints=[None]))
            self.table["partitions"].append(dict(node=nodes[-1], type=kind, uuid=guid,
                                                 start=start // sector, size=size // sector))
        return nodes

    def test_only_verified_additions_can_be_formatted(self):
        nodes = self.new_partitions()
        s.check_created(self.ctx, *nodes)
        for other in (nodes[1], DISK + "p2", "/dev/sda5"):
            with self.subTest(other=other), self.assertRaises(RuntimeError):
                s.check_created(self.ctx, other, nodes[1])
        with self.assertRaises(RuntimeError):
            s.check_created(self.ctx, *reversed(nodes))
        entries = self.table["partitions"]
        for obj, changes in ((entries[0], {"name": "changed"}), (self.table, {"id": "different-gpt"}),
                             (self.parts[-1], {"partuuid": TAG}), (self.parts[-2], {"mountpoints": ["/mnt"]}),
                             (self.parts[-2], {"parttype": s.DATA}),
                             (self.disk, {"size": 512*G})):
            with self.subTest(changes=changes), patch.dict(obj, changes), self.assertRaises(RuntimeError):
                s.check_created(self.ctx, *nodes)
        with patch.dict(entries[-1], {"size": entries[-1]["size"] - 1}), \
                patch.dict(self.parts[-1], {"size": self.parts[-1]["size"] - 512}), self.assertRaises(RuntimeError):
            s.check_created(self.ctx, *nodes)
        (s.SYSFS / "nvme0n1p5/holders/dm-0").touch()
        with self.assertRaises(RuntimeError):
            s.check_created(self.ctx, *nodes)

    def test_4kn_sysfs_uses_512_byte_sectors(self):
        self.table.update(sectorsize=4096, lastlba=500*G // 4096 - 6)
        for p in self.table["partitions"]:
            p["start"] //= 8
            p["size"] //= 8
        nodes = self.new_partitions()
        s.check_created(self.ctx, *nodes)
        (s.SYSFS / "nvme0n1p6/start").write_text("0")
        with self.assertRaises(RuntimeError):
            s.check_created(self.ctx, *nodes)


if __name__ == "__main__":
    unittest.main()
