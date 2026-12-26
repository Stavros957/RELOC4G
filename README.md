# DOS PCI Above-4G BAR Relocation Tools (`PCI4G.COM` & `PCIBEL4.SYS`)

Two real-mode DOS utilities by **Stavros957** that detect eligible 64-bit PCI/PCIe memory regions (BARs) mapped above 4 GiB and relocate them below the 4 GiB boundary. This allows 32-bit and real-mode DOS software or drivers (where addresses above `0xFFFFFFFF` are not directly reachable) to access selected devices without disabling Above 4G Decoding or ReBAR for the GPU.

---

## 1. `PCI4G.COM` (16-Bit DOS Utility)

Built in NASM as a flat `.COM` binary with no DPMI requirement, `PCI4G` targets eligible PCI/PCIe devices whose 64-bit Memory BAR0 (`(BAR0 & 0x06) == 0x04`) has a non-zero upper dword and moves it to a 32-bit address with the high dword cleared to `0`.

### How It Works

* **CPU mode handling:** Briefly enables Big Real / Unreal Mode (4 GiB limit on `FS`) when running in pure real mode (`CR0.PE = 0`). Under EMM386 or another V86 monitor, it skips Unreal Mode and reads only memory below 1 MiB.
* **ACPI & MCFG discovery:** Checks physical address `0x000F05B0`, the EBDA (from BDA `0040:000E` up to `0xA000:0000`), BIOS ROM `0xE0000..0xFFFFF` (`0x2000` paragraphs / 128 KiB), fallback region `0x80000..0x9FFFF`, and the `INT 15h AX=E820h` memory map (type 3 ACPI Reclaimable and type 4 ACPI NVS). It validates the `"RSD PTR "` signature and 20-byte checksum, walks the XSDT, and reserves the MCFG ECAM base (256 MiB) when located below 4 GiB.
* **32-bit MMIO indexing:** Indexes active 32-bit PCI Memory BARs using probed sizes, clamping abnormal values above 256 MiB.
* **BAR0 probing & sizing:** Scans PCI configuration space via ports `0xCF8` / `0xCFC`. For each matching device, it briefly clears Command register bit 1 (Memory Space Decode), probes BAR0 size, and restores both BAR0 and Command immediately. Only sizes from 256 B (`0x100`) to 1 MiB (`0x100000`) are accepted, with at least 4 KiB (`0x1000`) natural alignment.
* **Address selection & programming:** Resolves the parent bridge 32-bit window (non-prefetchable registers `0x20`/`0x22`, or 32-bit prefetchable registers `0x24`/`0x26` when upper base/limit registers `0x28`/`0x2C` are `0`). On bus 0, it searches `0x80000000..0xFEBFFFFF`, preferring `0xD0000000..0xFEBFFFFF` first. When applying changes, it preserves the lower 4 flag bits of BAR0, zeros register `0x14`, reserves the chosen range to prevent collisions, and re-enables Memory Space Decode.

### Supported PCI Classes (`Class:Subclass`)

* `04:03` (`HDA`) — HD Audio Controllers
* `04:01` (`MMAUD`) — Multimedia Audio (legacy PCIe sound cards)
* `0C:03` (`xHCI/USB`) — USB Controllers (`prog-if 0x30` reported as `xHCI`; USB4/Thunderbolt NHI with `prog-if 0x40` is always skipped)
* `02:00` (`ETH`) — Ethernet Network Controllers
* `08:05` (`SDHC`) — SD Host Controllers / Card Readers
* `07:00` (`SER`) — Serial Controllers
* `07:01` (`LPT`) — Parallel Controllers
* `0C:05` (`SMBUS`) — SMBus Controllers
* `0C:80` (`I2C/GPIO`) — Other Serial Bus (I2C / GPIO / Serial Bus)

---

## 2. `PCIBEL4.SYS` (`CONFIG.SYS` Real-Mode Driver)

A real-mode DOS device driver targeting the MSI MAG B460 (Intel B460 / Comet Lake) motherboard. It relocates both PCIe bridge 64-bit prefetchable windows and standalone 64-bit target BARs below 4 GB, and loads before XMS/EMM managers such as `HIMEM.SYS`, `XMGR.SYS`, `HIMEMX.EXE`, `EMM386.EXE`, `JEMM386.EXE`, or `QEMM386.SYS`.

### How It Works

* **Safe MMIO bounds:** Reads the TOLUD register (`00:00.0`, offset `0xBC`), falling back to `0x80000000` if out of range, and enforces a floor of `max(TOLUD, 0xB0000000)` (`MMIO_FLOOR_MIN`) with a ceiling of `0xDFFFFFFF` (`MMIO_CEILING`).
* **Existing region reservation:** Records the PCIEXBAR ECAM region (`00:00.0`, offset `0x60`/`0x64`, sized 64/128/256 MB when mapped below 4 GB) in `used_ranges`, along with existing `<4GB` BARs and bridge windows.
* **Recursive PCI scan:** Scans recursively from bus 0 via ports `0xCF8`/`0xCFC` (up to `MAX_NODES = 96` nodes) and sizes BARs by temporarily writing `0xFFFFFFFF` while I/O, Memory Space, and Bus Master (bits `0..2` of Command register `0x04`) are disabled.
* **Bridge subtree layout:** Identifies the highest ancestor bridge with a 64-bit prefetchable window above 4 GB serving target devices without blockers, rounds the required size to 1 MB, and allocates new ranges largest-first.
* **Programming, verification & footprint:** Disables the Command register while updating `<4GB` bridge limits (`0x24`, `0x28 = 0`, `0x2C = 0`) and BARs (zeroing the upper 32-bit DWORD), restores Command, verifies bits `0..2` against mismatches (`ERR: PCI Command reg mismatch`), and prints readback (`RB HI:LO`). A follow-up pass relocates any remaining standalone 64-bit target BARs above 4 GB. After initialization, only the 18-byte driver header (`HEADER_SIZE = 0x0012`) stays resident in memory.

### Targeted Classes & GPU Protection

* **USB:** `0x0C / 0x03` (e.g., PCH xHCI and ASMedia ASM3241)
* **Audio:** `0x04 / 0x01, 0x03, 0x80` (HD Audio, AC'97, and Intel DSP)
* **Storage:** `0x01 / 0x01, 0x04, 0x06, 0x08` (IDE, SATA, RAID, and NVMe)
* **GPU / ReBAR protection (`subtree_has_blocker`):** Skips and logs (`SKIP`) any PCIe bridge hosting a non-target device with a large 64-bit BAR above 4 GB — specifically a display controller (class `0x03`), a BAR `>= 16 MB`, or an unsized `>= 4 GB` BAR.

---

For more information, see the `.txt` documentation files included with the tools.
