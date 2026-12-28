# RELOC4.COM & PCIBEL4.SYS — >4 GiB PCI/PCIe MMIO Relocation Utilities for DOS

This repository provides two 16-bit x86 DOS utilities—**`RELOC4.COM`** and **`PCIBEL4.SYS`**—engineered for bare-metal real-mode DOS environments running on modern UEFI and 64-bit x86/x64 systems. Both utilities solve the **"Above 4G Decoding"** hardware initialization barrier by dynamically reassigning 64-bit PCI/PCIe Base Address Registers (BARs) and bridge apertures from above the 4 GiB boundary (`0x100000000+`) down into collision-free, naturally aligned 32-bit physical address space below 4 GiB.

---

## Target Use Case & Audio Emulation Compatibility

Modern UEFI firmware routinely maps 64-bit Memory-Mapped I/O (MMIO) resources above 4 GiB during POST to maximize contiguous address space for 64-bit operating systems. However, legacy 16-bit real-mode DOS, 32-bit protected-mode DOS extenders (such as `HDPMI32i` or `DOS/4GW`), and real-mode drivers cannot natively reach physical addresses above `0xFFFFFFFF` without complex PAE/long-mode paging layers. As a result, integrated peripherals mapped above 4 GiB appear invisible or non-functional under DOS.

These utilities are specifically designed to restore full hardware accessibility for modern DOS legacy audio emulators—most notably **SBEMU** and **VSBHDA**—as well as DOS USB, storage, and networking stacks:

* **Audio Controllers (SBEMU / VSBHDA):** Relocates High Definition Audio (HDA), AC'97, and Intel Smart Sound / DSP MMIO registers below 4 GiB so sound emulation TSRs can initialize codecs, ring buffers, and DMA engines.
* **USB Host Controllers:** Moves xHCI, EHCI, UHCI, and OHCI MMIO spaces below 4 GiB so DOS USB drivers (such as `USBUHCI` / `USBXHCI`) can enumerate HID keyboards, mice, and mass storage devices.
* **Storage & Peripheral Buses:** Brings AHCI/SATA, NVMe, SDHC, Serial/Parallel, SMBus, and I2C/GPIO controllers into the 32-bit physical address window.

---

## Shared Low-Level PCI Hardware Mechanics

Both programs communicate directly with PCI Configuration Space through standard Configuration Mechanism #1 I/O ports (`0x0CF8` for `CONFIG_ADDRESS` and `0x0CFC` for `CONFIG_DATA`) and enforce strict hardware safety protocols:

1. **Non-Destructive BAR Aperture Probing:**
   * Before measuring any BAR, the utilities save the original 16-bit PCI Command register (`0x04`) and temporarily clear bits `0` (I/O Space), `1` (Memory Space), and `2` (Bus Master) to prevent hardware bus contention or spurious memory cycles while probing.
   * `0xFFFFFFFF` is written to the target BAR (and its upper 32-bit DWORD at `BAR + 4` for 64-bit memory descriptors). Reading the register back reveals the hardware-hardwired address mask, which is bitwise-inverted and incremented (`~mask + 1`) to calculate the exact power-of-two aperture size.
   * Original BAR values and the Command register are immediately restored after sizing.
2. **Collision-Free Address Pool & Natural Alignment:**
   * All active `<4 GiB` 32-bit BARs, `<4 GiB` 64-bit BARs, and existing PCI-to-PCI bridge memory windows are cataloged into a sorted/indexed reservation pool prior to relocation.
   * Every candidate allocation enforces strict PCI-compliant **natural alignment** (e.g., a 64 KiB BAR is aligned to a `0x10000` boundary; a 1 MiB bridge window is aligned to a `0x100000` boundary) and verifies that the end address never wraps or exceeds the upper MMIO ceiling.
3. **Atomic 64-Bit BAR Reprogramming:**
   * When committing changes to hardware, I/O, Memory, and Bus Master decoding are disabled on the target device.
   * The newly computed 32-bit physical base address is merged with the original lower 4 attribute/type flag bits (`BAR & 0x0F`) and written to the low BAR register, while `0x00000000` is written to the upper 32-bit BAR register (`BAR + 4`).
   * Finally, the original PCI Command register bits are restored (ensuring Memory Space Enable bit `1` is active).

---

## Detailed Breakdown of `RELOC4.COM`

`RELOC4.COM` is a standalone 16-bit DOS `.COM` executable designed to be invoked interactively or from `AUTOEXEC.BAT` prior to loading protected-mode extenders and audio TSRs.

* **Unreal Mode (Big Real Mode) & A20 Gate Handling:**
  * Verifies CPU mode (`SMSW` / `CR0.PE == 0`) and tests the A20 address line (`0000:0500` vs `FFFF:0510`) to ensure physical memory does not wrap at 1 MiB.
  * Loads a temporary flat 4 GiB Global Descriptor Table (`GDT`), toggles Protected Mode briefly to load selector `0x0008` into segment register `FS`, and returns to Real Mode—granting `FS` full 32-bit physical read access across the entire 4 GiB address space.
* **ACPI Table Discovery (`RSDP` $\rightarrow$ `XSDT` $\rightarrow$ `MCFG`):**
  * Scans legacy BIOS/EBDA regions (`0xF05B0`, EBDA segment, `0xE0000`, `0x80000`) and falls back to `INT 15h / E820h` ACPI Reclaimable/NVS memory regions using Unreal Mode to locate the ACPI Root System Description Pointer (`RSDP`).
  * Traverses the Extended System Description Table (`XSDT`) to find the `MCFG` table, extracting the exact base address and bus-range span (`(EndBus - StartBus + 1) << 20`) of the PCIe Enhanced Configuration Access Mechanism (ECAM) window and reserving it in the MMIO pool.
* **Bridge Aperture Verification & Top-Down Placement:**
  * Scans PCI Buses `0–255`, Devices `0–31`, and Functions `0–7`, targeting endpoint `BAR0` (`0x10`/`0x14`) entries mapped above 4 GiB whose sizes fall within `[256 B, 1 MiB]`.
  * For devices located behind a PCI-to-PCI bridge (`Bus > 0`), `RELOC4.COM` locates the parent bridge via its Secondary Bus register (`0x19`) and reads its Non-Prefetchable (`0x20`) or 32-bit Prefetchable (`0x24`–`0x2C`) memory window. It ensures the relocated `BAR0` is placed strictly inside an active `<4 GiB` window already routed by the parent bridge.
  * Prioritizes high 32-bit MMIO gaps starting at `0xD0000000` (up to `0xFEBFFFFF` on Bus 0) before falling back to lower available bridge/MMIO apertures.

---

## Detailed Breakdown of `PCIBEL4.SYS`

`PCIBEL4.SYS` is a 16-bit Real-Mode (`.386`) installable DOS character device driver (`PCIBEL4$`) loaded during early system initialization via `CONFIG.SYS`. Once initialization completes, it shrinks its memory footprint down to its 18-byte device driver header (`0x0012` bytes), leaving virtually zero resident RAM overhead.

* **Chipset `TOLUD` & `PCIEXBAR` Detection:**
  * Queries the Host Bridge (`00:00.0`) directly in pure Real Mode without requiring Unreal Mode or ACPI parsing.
  * Reads the Top of Low Usable DRAM (`TOLUD` at offset `0xBC`, masked to `0xFFF00000` and clamped to a minimum floor of `0xB0000000` and ceiling of `0xDFFFFFFF`) to establish the lowest safe physical address above system RAM.
  * Reads the `PCIEXBAR` registers (`0x60`/`0x64`) on `00:00.0` to determine whether the 64 MB, 128 MB, or 256 MB ECAM region resides below 4 GiB, automatically marking it as reserved.
* **Recursive PCI/PCIe Topology Walk & Deduplication:**
  * Performs a recursive depth-first traversal starting from Bus `0` across all PCI-to-PCI bridges (`Header Type 0x01`), using a 256-bit `bus_visited` bitmap (`BTS` instruction) and Bus:Device:Function (`BDF`) deduplication to prevent infinite loops or duplicate entries.
  * Tracks parent-child relationships across the entire PCIe fabric and probes all 6 BAR slots (`0x10`–`0x24`) on endpoints as well as bridge prefetchable windows (`0x24`–`0x2C`).
* **Subtree Blocker Protection & Largest-First Packing:**
  * Identifies the highest ancestor PCIe bridge whose 64-bit prefetchable window (`0x24`–`0x2C`) sits above 4 GiB and hosts a target device (USB, Audio, or Storage).
  * Inspects every descendant leaf device under that bridge for **blocker BARs**—such as display controllers (`Base Class 0x03`) or any non-target `>4 GiB` BAR $\ge 16\text{ MiB}$ (e.g., discrete GPUs with Resizable BAR / Smart Access Memory enabled). If a blocker is present, that bridge subtree is safely skipped so system video and large framebuffer mappings remain undisturbed.
  * For eligible subtrees, `PCIBEL4.SYS` runs a two-pass recursive layout engine: **Pass 1** computes the exact 1 MiB-aligned total window size required; **Pass 2** sorts all child BARs and nested bridge windows in **descending order by size (largest first)** to eliminate alignment padding waste, reprograms the bridge's `<4 GiB` Prefetchable Base/Limit registers (`0x24`–`0x2C`), updates all downstream 64-bit BARs, and verifies register readback.
  * Any remaining standalone `>4 GiB` target BARs (such as integrated PCH xHCI, HD Audio/DSP, or non-prefetchable 64-bit BARs on Root Complex endpoints) are individually relocated into free `<4 GiB` MMIO gaps.

---

## Architectural Comparison

| Feature / Attribute | `RELOC4.COM` | `PCIBEL4.SYS` |
| :--- | :--- | :--- |
| **Binary Format & Stage** | DOS `.COM` executable (run at prompt or `AUTOEXEC.BAT`) | DOS `.SYS` character device driver (loaded in `CONFIG.SYS`) |
| **Resident Memory Footprint** | `0` bytes (terminates via `INT 21h / 4Ch`) | `18` bytes (`0x0012` driver header retained after `INIT`) |
| **CPU / Memory Mode** | 16-bit Real Mode + **Unreal Mode (`FS` 4 GiB flat)** | Pure 16-bit Real Mode (`.386` instructions) |
| **RAM / ECAM Boundary Source** | ACPI `RSDP` $\rightarrow$ `XSDT` $\rightarrow$ `MCFG` table parsing | Host Bridge (`00:00.0`) `TOLUD` (`0xBC`) & `PCIEXBAR` (`0x60`) |
| **PCI Scan Method** | Flat linear `Bus:Dev:Fn` sweep (`0–255`) | Recursive hierarchy walk with `256`-bit visited bitmap |
| **Target BAR Scope** | Endpoint `BAR0` only (`256 B` to `1 MiB`) | All endpoint BARs (`BAR0`–`BAR5`) + nested bridge windows |
| **PCIe Bridge Reprogramming** | Read-only (uses existing `<4 GiB` parent bridge windows) | **Active** (relocates entire `>4 GiB` bridge prefetchable windows) |
| **GPU / ReBAR Protection** | Implicit (only moves individual endpoint `BAR0` $\le 1\text{ MiB}$) | Explicit subtree blocker scan (skips bridges hosting GPUs / $\ge 16\text{ MiB}$ BARs) |

For more information, see the .txt files included in this repository.
