# DOS PCI Above-4G BAR Relocation Tools (`PCI4G.COM` & `PCIBEL4.SYS`)

Two lightweight real-mode DOS utilities (by **Stavros957**) that relocate selected 64-bit PCI/PCIe memory regions (BARs) mapped above 4 GiB down below the 4 GiB boundary, making them accessible in DOS without disabling Above 4G Decoding or ReBAR for the GPU.

---

## 1. `PCI4G.COM` (Command-Line Utility)

A 16-bit DOS `.COM` utility (NASM, no DPMI required) that detects devices with a 64-bit Memory BAR0 above 4 GiB (256 B to 1 MiB) and safely relocates it below 4 GiB while avoiding active MMIO ranges and the MCFG ECAM region (via ACPI/XSDT). In pure real mode it briefly enters Unreal Mode; under EMM386 or another V86 monitor it only reads memory below 1 MiB.

### Usage

```bat
PCI4G.COM [/A] [/U] [/Q] [/X:VVVV:DDDD] [/? | /H]
```

Switches accept either `/` or `-` prefixes and are case-insensitive.

* *(no arguments)*: Dry-run mode; prints the relocation plan (`[DRY]`) without modifying hardware.
* `/A`: Applies eligible BAR0 relocations to hardware (`[OK]`).
* `/U`: Skips USB controllers (`0C:03`).
* `/Q`: Quiet mode; suppresses all console output.
* `/X:VVVV:DDDD`: Excludes a specific Vendor:Device ID (repeatable up to 16 times, e.g., `/X:8086:A36D`).
* `/?` or `/H`: Prints usage help and exits immediately.

### Supported PCI Classes (`Class:Subclass`)

* **Audio:** `04:03` (HDA), `04:01` (MMAUD)
* **USB:** `0C:03` (xHCI/USB; USB4/Thunderbolt NHI with `prog-if 0x40` is always skipped)
* **Network & Storage:** `02:00` (ETH), `08:05` (SDHC)
* **Ports & Buses:** `07:00` (SER), `07:01` (LPT), `0C:05` (SMBUS), `0C:80` (I2C/GPIO)

### Examples

```bat
PCI4G.COM
PCI4G.COM /A /U /Q
PCI4G.COM /A /X:8086:A36D /X:10EC:8168
```

---

## 2. `PCIBEL4.SYS` (`CONFIG.SYS` Driver)

A real-mode DOS driver targeting the MSI MAG B460 (Intel B460 / Comet Lake) motherboard that relocates both standalone 64-bit target BARs and full prefetchable PCIe bridge windows below 4 GB. It computes a safe MMIO window (based on TOLUD, floored at `0xB0000000` with ceiling `0xDFFFFFFF`), preserves the PCIEXBAR ECAM region, and leaves only its 18-byte driver header resident after initialization.

### Installation (`CONFIG.SYS`)

Load it as the first line, before XMS/EMM managers (`HIMEM.SYS`, `XMGR.SYS`, `HIMEMX.EXE`, `EMM386.EXE`, `JEMM386.EXE`, `QEMM386.SYS`):

```ini
DEVICE=C:\DOS\PCIBEL4.SYS
```

### Options (`/` or `-` prefix, case-insensitive)

* *(no arguments)*: Full on-screen logging.
* `/S`: Summary only (banner, relocated count, and `ERR` lines).
* `/Q`: Quiet mode (`ERR` lines only; overrides `/S`).

### Targeted Classes & GPU Protection

* **USB:** `0C:03` (e.g., PCH xHCI, ASMedia ASM3241)
* **Audio:** `04:01`, `04:03`, `04:80` (AC'97, HD Audio, Intel DSP)
* **Storage:** `01:01`, `01:04`, `01:06`, `01:08` (IDE, RAID, SATA, NVMe)
* **GPU / ReBAR protection:** Any PCIe bridge hosting a display controller (`03`), a BAR `>= 16 MB`, or an unsized BAR `>= 4 GB` is skipped (`SKIP`).

