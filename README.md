PCI4G & PCIBEL4.SYS

DOS utilities by Stavros957 for detecting and safely relocating 64-bit PCI/PCIe memory regions (BARs) and prefetchable bridge windows located above 4 GiB down below the 4 GiB (32-bit) boundary.

Contents

• Overview
• PCI4G (`PCI4G.COM`)
	• How It Works
	• Supported PCI Classes
• PCIBEL4.SYS
	• Motherboard Compatibility
	• Targeted Devices and GPU / ReBAR Protection
	• How It Works
• Documentation

Overview


Utility	Type	Execution	Relocation Scope
PCI4G.COM
	16-bit flat .COM binary (NASM, no DPMI)	Run from DOS	64-bit Memory BAR0 (256 B–1 MiB) on allow-listed classes
PCIBEL4.SYS
	Real-mode DOS device driver	Loaded via CONFIG.SYS	64-bit bridge prefetchable windows and standalone target BARs


PCI4G (pci4g.asm -> PCI4G.COM)

PCI4G.COM is a 16-bit DOS utility (NASM, flat .COM binary with no DPMI requirement) that detects eligible PCI/PCIe devices whose 64-bit Memory BAR0 is mapped above 4 GiB (high dword != 0) and safely relocates BAR0 below 4 GiB (32-bit, high dword = 0).

How It Works

• Briefly enables Big Real / Unreal Mode (4 GiB limit on FS) when running in pure real mode (CR0.PE = 0); under EMM386 or another V86 monitor, it skips Unreal Mode and reads only memory below 1 MiB.
• Scans ACPI tables (direct check at physical address 0x000F05B0, EBDA region, BIOS ROM 0xE0000..0xFFFFF, fallback region 0x80000..0x9FFFF, and the INT 15h AX=E820h memory map for types 3 and 4), verifies the "RSD PTR " signature and 20-byte checksum, walks the XSDT, and records the MCFG ECAM base address when located below 4 GiB.
• Indexes active 32-bit MMIO ranges (256 MiB for MCFG ECAM when below 4 GiB, plus active 32-bit PCI Memory BARs using probed sizes clamped at 256 MiB).
• Scans PCI configuration space (ports 0xCF8 / 0xCFC) for allow-listed device classes.
• For each matching device with a 64-bit Memory BAR0 ((BAR0 & 0x06) == 0x04) above 4 GiB, briefly clears the Memory Space Decode bit (Command register bit 1), probes the BAR0 size, and restores both registers immediately.
• Accepts BAR0 sizes from 256 B (0x100) to 1 MiB (0x100000), enforcing at least 4 KiB (0x1000) natural alignment.
• Resolves the parent bridge 32-bit window (registers 0x20/0x22, or 0x24/0x26 when 0x28/0x2C are 0). For bus 0, searches 0x80000000..0xFEBFFFFF, preferring 0xD0000000..0xFEBFFFFF first, and reserves a free aligned address without overlap.
• When applying changes, writes the new low dword (preserving the lower 4 flag bits), zeros the high dword (register 0x14), and re-enables Memory Space Decode.

Supported PCI Classes (Class:Subclass)


Class	Tag	Description
04:03
	HDA	HD Audio Controllers
04:01
	MMAUD	Multimedia Audio (legacy PCIe sound cards)
0C:03
	xHCI/USB	USB Controllers (prog-if 0x30 shown as xHCI; USB4/Thunderbolt NHI with prog-if 0x40 is always skipped)
02:00
	ETH	Ethernet Network Controllers
08:05
	SDHC	SD Host Controllers / Card Readers
07:00
	SER	Serial Controllers
07:01
	LPT	Parallel Controllers
0C:05
	SMBUS	SMBus Controllers
0C:80
	I2C/GPIO	Other Serial Bus (I2C / GPIO / Serial Bus)


PCIBEL4.SYS

PCIBEL4.SYS is a real-mode DOS device driver loaded from CONFIG.SYS that relocates 64-bit PCI/PCIe memory regions (BARs) and bridge prefetchable windows located above 4 GB down below the 4 GB boundary, letting 32-bit/real-mode DOS software access selected devices without disabling Above 4G Decoding / ReBAR for the GPU.

Motherboard Compatibility

Note: pcibel4.sys was created for the MSI MAB B460 Intel (Intel B460 / Comet Lake) motherboard, and compatibility with other motherboards is unknown.

Targeted Devices and GPU / ReBAR Protection

• USB (0x0C / 0x03): e.g., PCH xHCI and ASMedia ASM3241.
• Audio (0x04 / 0x01, 0x03, 0x80): HD Audio, AC'97, and Intel DSP.
• Storage (0x01 / 0x01, 0x04, 0x06, 0x08): IDE, SATA, RAID, and NVMe.
• GPU / ReBAR protection (subtree_has_blocker): if a PCIe bridge hosts a non-target device with a large 64-bit BAR above 4 GB (display controller of class 0x03, a BAR of size >= 16 MB, or an unsized >= 4 GB BAR), the bridge is skipped (SKIP).

How It Works

• Computes a safe MMIO floor by reading the TOLUD register (00:00.0, offset 0xBC), falling back to 0x80000000 if out of range, and enforcing a minimum floor of max(TOLUD, 0xB0000000) (MMIO_FLOOR_MIN) with a ceiling of 0xDFFFFFFF (MMIO_CEILING).
• Reserves the PCIEXBAR ECAM region (00:00.0, offset 0x60/0x64, 64/128/256 MB if mapped below 4 GB) in used_ranges, along with all existing <4 GB BARs and bridge windows.
• Recursively scans PCI buses starting at bus 0 via ports 0xCF8/0xCFC (up to MAX_NODES = 96 nodes) and sizes BARs by temporarily writing 0xFFFFFFFF while I/O, Memory Space, and Bus Master (bits 0..2 of Command register 0x04) are disabled.
• Finds the highest ancestor bridge with a 64-bit prefetchable window above 4 GB serving target devices without blockers, rounds the required size to 1 MB, and assigns new addresses largest allocation first.
• Programs the new <4 GB bridge limits (0x24, 0x28 = 0, 0x2C = 0) and BARs (zeroing the upper 32-bit DWORD), restores the Command register, checks bits 0..2 for mismatches, prints readback (RB HI:LO), and then relocates any standalone 64-bit target BARs still above 4 GB.
• After INIT finishes, keeps only the 18-byte device driver header (HEADER_SIZE = 0x0012) resident in memory.

Documentation

For more information, see the .txt files included in this repository.
