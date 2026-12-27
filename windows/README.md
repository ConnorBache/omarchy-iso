# Windows to Omarchy without a USB drive

**Experimental, x86-64 only.** This is an unofficial installer fork.
Use **Start Here.cmd** for a read-only check. Treat **Prepare.cmd**
as a disk utility. It can shrink Windows and format a newly created partition
after approval. A power failure, disk fault or software error can cause data loss.
A whole-machine backup and a way to recover Windows independently are important.
If you cannot verify both, stop after the check.

## 1. Inspect before changing anything

1. On the **destination Windows PC**, extract the entire download to a short local
   path. Keep the `configs` and `windows` folders together. Open `windows`.
2. Review the files before approving administrator access. Double-click
   **Start Here.cmd** and approve the Windows check. This launcher has no
   partitioning or download step. If local policy blocks scripts, stop and use
   the [standard installer](https://omarchy.org/manual/getting-started/).
3. If encryption is unknown, open **Settings → Privacy & security → Device
   encryption**. Check your [recovery key](https://aka.ms/myrecoverykey)
   privately from a second device. [Omarchy's same-disk install](https://omarchy.org/manual/dual-boot-install/)
   needs full decryption, even if BitLocker protection is suspended. If you
   decide to decrypt, recognize that Windows data loses encryption at rest.
   Wait for decryption to finish and run the check again. This tool never
   decrypts a drive, changes firmware settings or asks for a recovery key.
4. Confirm your UEFI can start a file from a FAT32 data partition or offers
   an internal boot option for that volume. Some PCs only scan EFI System
   Partitions or removable media. If unsure, the USB option is safer.

## 2. Review the space reservation

The automatic option targets a single healthy internal GPT Windows system disk
with a standard EFI partition, an NTFS C: volume, and optional Microsoft reserved
and recovery partitions. It requires at least 16 GiB installed RAM and enough
Windows shrink capacity. The installer checks for 12 GiB **available** at startup.
These are conservative limits of this fork.

```text
Before    EFI | MSR | Windows C:                              | Recovery
Prepared  EFI | MSR | Windows C: | OMASTAGE | unallocated     | Recovery
After     EFI | MSR | Windows C: | OMASTAGE | boot | Linux    | Recovery
```

- The wizard proposes the first supported reservation in this table. Both
  allow less than 1 MiB extra for alignment and require 64 GiB free on Windows
  after shrinking. If the proposal changes after review, setup stops.

  | Shrink C: by | FAT32 installer volume | Unallocated for Omarchy including boot |
  | --- | --- | --- |
  | 1,032 GiB | 8 GiB | 1,024 GiB |
  | 904 GiB | 8 GiB | 896 GiB |

- If you already prepared the layout, the helper can use an **empty** 8 to 16 GiB
  FAT32 basic data partition named **OMASTAGE** with a drive letter immediately
  after Windows. It requires exactly one large gap, directly after OMASTAGE.
  The Linux installer consumes the entire aligned gap. The minimum of 64 GiB
  does not account for personal files. Do not create another NTFS volume there.
- Windows can limit shrinking because of immovable files. Do not remove recovery
  partitions or force a larger shrink. [Microsoft's Disk Management guide](https://learn.microsoft.com/en-us/windows-server/storage/disk-management/shrink-a-basic-volume)
  explains the limits.

## 3. Prepare only after verifying a backup

1. Connect power. Save work, finish pending Windows updates and remove
   external drives. Open **Prepare.cmd** on the destination. Read the displayed
   PC name, disk model, capacity and planned layout. Decline if anything differs.
2. If `omarchy-4.6.3-x86.iso` is beside the extracted repository folder on C:,
   the wizard uses that copy and checks its hash. Otherwise select **Yes**
   to download [the official 4.6.3 x86 ISO](https://iso.omarchy.org/omarchy-4.6.3-x86.iso),
   or **No** to choose an existing local ISO. The wizard needs 18 GiB of free
   temporary space on Windows. Keep the window open. The ISO and extracted files
   are checked against pinned SHA-256 values before the partition prompt.
3. **Apply these partition changes NOW?** is the disk-write decision for automatic
   preparation. Choose **No** to stop before resizing. **Yes** requests the Windows shrink,
   new partition and format. There is no automatic rollback. The disk API can
   refuse a step after earlier ones succeeded. If that happens, **stop** and
   inspect Disk Management. Do not repeat the shrink or format a volume by guess.
4. Approve copying verified files only to the new empty **OMASTAGE**. The wizard
   leaves the machine in Windows. If copying is interrupted, do not boot partial
   media. Keep Windows Boot Manager as the default.

### If setup stopped before formatting

Do not shrink Windows again. A new partition can report 8 GiB while the
unformatted volume on it reports zero bytes. The reservation check verifies
the physical size, unique volume path, reverse mapping and unmounted state.
It refuses an existing filesystem, a drive letter or ambiguous ownership.

The separate `Resume-Stage.ps1` is for a verified interruption immediately
after this wizard created the new partition. It requires independent evidence
of the original Windows size, the exact newly created partition, its identity
hash and the verified extracted media. It checks only by default. Review
mode requires local confirmation before formatting the identified 8 GiB
partition and copying the installer. There is no resize or partition creation
in the resume path. Never use this on an unfamiliar or damaged volume.

## 4. Try first

1. Back up and verify Windows recovery access. Temporarily turn Secure Boot off
   for the installer and leave TPM 2.0 and all firmware keys intact.
2. Use the one-time UEFI boot menu to select OMASTAGE. On firmware that offers
   **Boot from EFI file**, choose **OMASTAGE → EFI → BOOT → BOOTx64.EFI**.
   If neither is available, stop. Do not replace Windows boot files. A USB stick
   is still a fallback.
3. Choose **Omarchy 4.6.3 – load into RAM**. After the RAM check and copy,
   press **Space at the Omarchy welcome screen** to try the desktop.
   Verify display, Wi-Fi, audio and keyboard. To return to Windows after a trial,
   power off, restore the original Secure Boot setting, then select Windows Boot Manager.
4. Only when ready, boot the staged entry again and choose the interactive install.
   Check disk and free-space size before confirming. **Stop if you see a full-disk
   offer.** This path should never offer it. Keep both Windows and Omarchy
   bootable until you have checked your files and applications. Linux may share
   the Windows EFI partition. Do not delete it, the existing recovery partitions
   or the new boot partition. See [Omarchy security](https://omarchy.org/manual/security/)
   before re-enabling Secure Boot with Linux installed.

## Implementation and limits

The pinned [release build record](https://iso.omarchy.org/omarchy-4.6.3-x86.iso.buildinfo)
identifies upstream commit `4c10588eddce7e448e05a25988c6182927294b12`.
The Windows builder reuses the image's EFI program, kernel and initramfs, the
volume discovery marker, and the runtime layers. It adds a separate newc archive
to the GRUB boot entry. The modified boot chain is **not signed by Omarchy**.
The hashes check the release payload and detect corruption. They do not
authenticate changes by someone able to modify the staging volume. Keep the PC
and files trusted and physically secure.

A hook copies the installer payload to tmpfs, detaches its physical source,
verifies the RAM copy and mounts it read-only. A second hook replaces only the
live wizard and guards, then enables startup. The default boot-disk exclusion is
preserved. Staged installation checks the original partition GUID, Windows EFI
loader, idle disk, GPT entries, kernel views and free-space boundaries. It
blocks full-disk, unattended, deferred provisioning and editor paths. Before
formatting, the installer compares the new partition devices with the intended
ranges and verifies the original partition entries. Errors can leave newly
created partitions in place for inspection.

Tests are in `Test-Inspect.ps1`, `Test-Reserve.ps1`, `Test-Stage.ps1` and
`test/unit/test_staged.py`. The first two use synthetic Windows storage
fixtures. The archive test works entirely under a temporary directory. The
Linux guard tests use simulated device and mount information.

An additional offline QEMU test used the release kernel and mounted the
two release filesystem images read-only. On a disposable NVMe image with
an EFI partition, a Microsoft reserved partition, NTFS, two NTFS recovery
partitions and OMASTAGE, the installer identified the gap and created two
partitions with the release's partitioning tools. The pre-format guard
verified both new ranges and all six original GPT entries. This test used
a placeholder Windows loader and stopped before formatting the Linux partitions.
It did not test a Windows resize, copying the full image into RAM, firmware
discovery on physical hardware, a complete installation or recovery.
