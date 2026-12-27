; ============================================================================
; PCI4G.ASM - 16-bit DOS Real/Unreal-Mode Utility (NASM -> PCI4G.COM)
; Author: Stavros957 (2026)
; Locates eligible 64-bit PCI Memory BAR0 entries mapped above 4 GiB and
; relocates them to aligned 32-bit addresses below 4 GiB.
;
; ============================================================================

BITS 16
ORG 0x0100

%define PCI_INDEX   0x0CF8
%define PCI_VALUE   0x0CFC
%define POOL_CAP    224
%define SKIP_CAP    16

entry_point:
    cld
    push cs
    pop  ds
    push cs
    pop  es

    call decode_options
    cmp  byte [opt_help], 1
    jne  .execute
    mov  si, text_usage
    call write_str
    jmp  .terminate

.execute:
    cmp  byte [opt_mode], 0
    je   .scan
    mov  si, text_title
    call write_str

.scan:
    call enter_unreal_fs
    call locate_ecam_base
    call index_active_mmio
    call sweep_pci_devices

.terminate:
    mov  ax, 0x4C00
    int  0x21

; ----------------------------------------------------------------------------
; Command tail parser (/A, /U, /S, /N, /Q, /M, /V, /X:VVVV:DDDD, /?, /H)
; opt_mode: 0 = quiet (/Q), 1 = minimal (/M, default), 2 = verbose (/V)
; ----------------------------------------------------------------------------
decode_options:
    mov  byte [opt_apply], 0
    mov  byte [opt_no_usb], 0
    mov  byte [opt_no_stor], 0
    mov  byte [opt_no_wifi], 0
    mov  byte [opt_mode], 1
    mov  byte [opt_help], 0
    mov  byte [skip_count], 0

    movzx cx, byte [0x0080]
    test cx, cx
    jz   .done
    mov  si, 0x0081
.loop:
    test cx, cx
    jz   .done
    lodsb
    dec  cx
    cmp  al, '/'
    je   .flag
    cmp  al, '-'
    je   .flag
    jmp  .loop
.flag:
    test cx, cx
    jz   .done
    lodsb
    dec  cx
    cmp  al, '?'
    je   .help
    or   al, 0x20
    cmp  al, 'h'
    je   .help
    cmp  al, 'a'
    je   .apply
    cmp  al, 'u'
    je   .nousb
    cmp  al, 's'
    je   .nostor
    cmp  al, 'n'
    je   .nowifi
    cmp  al, 'q'
    je   .quiet
    cmp  al, 'm'
    je   .minimal
    cmp  al, 'v'
    je   .verbose
    cmp  al, 'x'
    je   .exclude
    jmp  .loop
.help:
    mov  byte [opt_help], 1
    jmp  .loop
.apply:
    mov  byte [opt_apply], 1
    jmp  .loop
.nousb:
    mov  byte [opt_no_usb], 1
    jmp  .loop
.nostor:
    mov  byte [opt_no_stor], 1
    jmp  .loop
.nowifi:
    mov  byte [opt_no_wifi], 1
    jmp  .loop
.quiet:
    mov  byte [opt_mode], 0
    jmp  .loop
.minimal:
    mov  byte [opt_mode], 1
    jmp  .loop
.verbose:
    mov  byte [opt_mode], 2
    jmp  .loop
.exclude:
    call read_skip_pair
    jmp  .loop
.done:
    ret

read_skip_pair:
    cmp  byte [skip_count], SKIP_CAP
    jae  .abort
    cmp  cx, 10
    jb   .abort
    mov  al, [si]
    cmp  al, ':'
    je   .sep_ok
    cmp  al, '='
    jne  .abort
.sep_ok:
    inc  si
    dec  cx
    call parse_hex16
    jnc  .abort
    mov  bx, ax
    test cx, cx
    jz   .abort
    mov  al, [si]
    cmp  al, ':'
    jne  .abort
    inc  si
    dec  cx
    call parse_hex16
    jnc  .abort
    movzx di, byte [skip_count]
    shl  di, 2
    add  di, skip_table
    mov  [di], bx
    mov  [di + 2], ax
    inc  byte [skip_count]
.abort:
    ret

parse_hex16:
    cmp  cx, 4
    jb   .err
    push bx
    push dx
    xor  dx, dx
    mov  bx, 4
.step:
    lodsb
    dec  cx
    cmp  al, '0'
    jb   .err_pop
    cmp  al, '9'
    jbe  .dig
    or   al, 0x20
    cmp  al, 'a'
    jb   .err_pop
    cmp  al, 'f'
    ja   .err_pop
    sub  al, 'a' - 10
    jmp  .push_nib
.dig:
    sub  al, '0'
.push_nib:
    shl  dx, 4
    or   dl, al
    dec  bx
    jnz  .step
    mov  ax, dx
    pop  dx
    pop  bx
    stc
    ret
.err_pop:
    pop  dx
    pop  bx
.err:
    clc
    ret

device_skipped:
    push bx
    push cx
    push di
    movzx cx, byte [skip_count]
    test cx, cx
    jz   .no
    mov  di, skip_table
.next:
    cmp  eax, [di]
    je   .yes
    add  di, 4
    dec  cx
    jnz  .next
.no:
    pop  di
    pop  cx
    pop  bx
    clc
    ret
.yes:
    pop  di
    pop  cx
    pop  bx
    stc
    ret

; ----------------------------------------------------------------------------
; A20 gate check (returns CF=1 if enabled, CF=0 if wrapped at 1 MiB)
; ----------------------------------------------------------------------------
test_a20_line:
    push ds
    push es
    push si
    push di
    xor  ax, ax
    mov  ds, ax
    not  ax
    mov  es, ax
    mov  si, 0x0500
    mov  di, 0x0510
    mov  al, [ds:si]
    push ax
    mov  al, [es:di]
    push ax
    mov  byte [ds:si], 0x00
    mov  byte [es:di], 0xFF
    cmp  byte [ds:si], 0xFF
    pop  ax
    mov  [es:di], al
    pop  ax
    mov  [ds:si], al
    je   .disabled
    stc
    jmp  .exit
.disabled:
    clc
.exit:
    pop  di
    pop  si
    pop  es
    pop  ds
    ret

; ----------------------------------------------------------------------------
; Big Real / Unreal Mode (4 GiB limit on FS when CR0.PE == 0 and A20 is on)
; ----------------------------------------------------------------------------
enter_unreal_fs:
    mov  byte [unreal_active], 0
    smsw ax
    test al, 1
    jnz  .done

    call test_a20_line
    jnc  .done

    xor  eax, eax
    mov  ax, cs
    shl  eax, 4
    add  eax, desc_table
    mov  [desc_ptr + 2], eax

    cli
    push ds
    push es
    push fs
    lgdt [desc_ptr]
    mov  eax, cr0
    or   al, 1
    mov  cr0, eax
    jmp  short .pm_stage
.pm_stage:
    mov  bx, 0x0008
    mov  fs, bx
    and  al, 0xFE
    mov  cr0, eax
    jmp  short .rm_stage
.rm_stage:
    pop  fs
    pop  es
    pop  ds
    sti
    mov  byte [unreal_active], 1
.done:
    ret

read_phys32:
    push ebx
    push edx
    push es
    push di
    cmp  eax, 0x000FFFFC
    jbe  .low
    cmp  byte [unreal_active], 1
    jne  .fail
    mov  ebx, eax
    xor  ax, ax
    push fs
    mov  fs, ax
    mov  eax, [fs:ebx]
    pop  fs
    stc
    jmp  .exit
.low:
    mov  edx, eax
    shr  edx, 4
    mov  es, dx
    and  ax, 0x000F
    mov  di, ax
    mov  eax, [es:di]
    stc
    jmp  .exit
.fail:
    clc
.exit:
    pop  di
    pop  es
    pop  edx
    pop  ebx
    ret

read_phys8:
    push ebx
    push edx
    push es
    push di
    cmp  eax, 0x000FFFFF
    jbe  .low
    cmp  byte [unreal_active], 1
    jne  .fail
    mov  ebx, eax
    xor  ax, ax
    push fs
    mov  fs, ax
    mov  al, [fs:ebx]
    pop  fs
    stc
    jmp  .exit
.low:
    mov  edx, eax
    shr  edx, 4
    mov  es, dx
    and  ax, 0x000F
    mov  di, ax
    mov  al, [es:di]
    stc
    jmp  .exit
.fail:
    clc
.exit:
    pop  di
    pop  es
    pop  edx
    pop  ebx
    ret

; ----------------------------------------------------------------------------
; ACPI RSDP -> XSDT -> MCFG ECAM base and exact bus-range span discovery
; ----------------------------------------------------------------------------
locate_ecam_base:
    push es
    mov  dword [mcfg_base], 0
    mov  dword [mcfg_span], 0x10000000
    mov  dword [rsdp_base], 0

    mov  eax, 0x000F05B0
    call verify_rsdp
    jc   .parse_rsdp

    mov  ax, 0x0040
    mov  es, ax
    mov  ax, [es:0x000E]
    cmp  ax, 0x4000
    jb   .rom_area
    cmp  ax, 0xA000
    jae  .rom_area
    mov  bx, 0xA000
    sub  bx, ax
    cmp  bx, 0x0800
    jbe  .ebda_scan
    mov  bx, 0x0800
.ebda_scan:
    mov  cx, bx
    call search_seg_rsdp
    jc   .parse_rsdp

.rom_area:
    mov  ax, 0xE000
    mov  cx, 0x2000
    call search_seg_rsdp
    jc   .parse_rsdp

    mov  ax, 0x8000
    mov  cx, 0x2000
    call search_seg_rsdp
    jc   .parse_rsdp

    cmp  byte [unreal_active], 1
    jne  .done
    call search_e820_rsdp
    jnc  .done

.parse_rsdp:
    mov  eax, [rsdp_base]
    add  eax, 15
    call read_phys8
    jnc  .done
    cmp  al, 2
    jb   .done

    mov  eax, [rsdp_base]
    add  eax, 24
    call read_phys32
    jnc  .done
    mov  [xsdt_base], eax

    mov  eax, [rsdp_base]
    add  eax, 28
    call read_phys32
    jnc  .done
    test eax, eax
    jnz  .done

    mov  eax, [xsdt_base]
    call read_phys32
    jnc  .done
    cmp  eax, 0x54445358
    jne  .done

    mov  eax, [xsdt_base]
    add  eax, 4
    call read_phys32
    jnc  .done
    cmp  eax, 44
    jb   .done
    sub  eax, 36
    shr  eax, 3
    mov  [xsdt_items], eax
    mov  eax, [xsdt_base]
    add  eax, 36
    mov  [xsdt_pos], eax

.next_table:
    cmp  dword [xsdt_items], 0
    je   .done
    dec  dword [xsdt_items]

    mov  eax, [xsdt_pos]
    call read_phys32
    jnc  .done
    mov  [tbl_lo], eax
    mov  eax, [xsdt_pos]
    add  eax, 4
    call read_phys32
    jnc  .done
    mov  [tbl_hi], eax
    add  dword [xsdt_pos], 8

    cmp  dword [tbl_hi], 0
    jne  .next_table
    cmp  dword [tbl_lo], 0
    je   .next_table

    mov  eax, [tbl_lo]
    call read_phys32
    jnc  .next_table
    cmp  eax, 0x4746434D
    jne  .next_table

    mov  eax, [tbl_lo]
    add  eax, 48
    call read_phys32
    jnc  .next_table
    test eax, eax
    jnz  .next_table

    mov  eax, [tbl_lo]
    add  eax, 44
    call read_phys32
    jnc  .next_table
    mov  [mcfg_base], eax

    mov  eax, [tbl_lo]
    add  eax, 54
    call read_phys8
    jnc  .next_table
    movzx edx, al
    mov  eax, [tbl_lo]
    add  eax, 55
    call read_phys8
    jnc  .next_table
    movzx eax, al
    cmp  eax, edx
    jb   .next_table
    sub  eax, edx
    add  eax, 1
    shl  eax, 20
    mov  [mcfg_span], eax
    jmp  .next_table

.done:
    pop  es
    ret

verify_rsdp:
    push eax
    push ebx
    push ecx
    push edx
    mov  ebx, eax

    call read_phys32
    jnc  .invalid
    cmp  eax, 0x20445352
    jne  .invalid
    mov  eax, ebx
    add  eax, 4
    call read_phys32
    jnc  .invalid
    cmp  eax, 0x20525450
    jne  .invalid

    xor  dl, dl
    xor  ecx, ecx
.sum:
    mov  eax, ebx
    add  eax, ecx
    call read_phys8
    jnc  .invalid
    add  dl, al
    inc  ecx
    cmp  ecx, 20
    jb   .sum
    test dl, dl
    jnz  .invalid

    mov  [rsdp_base], ebx
    pop  edx
    pop  ecx
    pop  ebx
    pop  eax
    stc
    ret
.invalid:
    pop  edx
    pop  ecx
    pop  ebx
    pop  eax
    clc
    ret

search_seg_rsdp:
    movzx eax, ax
    shl  eax, 4
.step:
    call verify_rsdp
    jc   .hit
    add  eax, 16
    dec  cx
    jnz  .step
    clc
    ret
.hit:
    stc
    ret

search_e820_rsdp:
    xor  ebx, ebx
.iter:
    mov  di, e820_slot
    mov  eax, 0x0000E820
    mov  ecx, 24
    mov  edx, 0x534D4150
    int  0x15
    jc   .miss
    cmp  eax, 0x534D4150
    jne  .miss
    cmp  ecx, 20
    jb   .cont
    mov  eax, [e820_slot + 16]
    cmp  eax, 3
    je   .walk
    cmp  eax, 4
    jne  .cont
.walk:
    cmp  dword [e820_slot + 4], 0
    jne  .cont
    mov  eax, [e820_slot]
    add  eax, 15
    and  eax, 0xFFFFFFF0
    mov  edx, [e820_slot + 8]
    cmp  dword [e820_slot + 12], 0
    je   .cap
    mov  edx, 0x00400000
.cap:
    cmp  edx, 0x00400000
    jbe  .len_ok
    mov  edx, 0x00400000
.len_ok:
    cmp  edx, 36
    jb   .cont
    sub  edx, 36
    add  edx, eax
.probe:
    cmp  eax, edx
    ja   .cont
    call verify_rsdp
    jc   .hit
    add  eax, 16
    jmp  .probe
.cont:
    test ebx, ebx
    jnz  .iter
.miss:
    clc
    ret
.hit:
    stc
    ret

; ----------------------------------------------------------------------------
; PCI Configuration Mechanism #1 (ports 0xCF8 / 0xCFC)
; ----------------------------------------------------------------------------
build_cfg_addr:
    mov  eax, 0x80000000
    movzx edx, byte [iter_bus]
    shl  edx, 16
    or   eax, edx
    movzx edx, byte [iter_dev]
    shl  edx, 11
    or   eax, edx
    movzx edx, byte [iter_fn]
    shl  edx, 8
    or   eax, edx
    movzx edx, bl
    and  dl, 0xFC
    or   eax, edx
    ret

cfg_get32:
    call build_cfg_addr
    mov  dx, PCI_INDEX
    out  dx, eax
    mov  dx, PCI_VALUE
    in   eax, dx
    ret

cfg_put32:
    push ecx
    mov  ecx, eax
    call build_cfg_addr
    mov  dx, PCI_INDEX
    out  dx, eax
    mov  eax, ecx
    mov  dx, PCI_VALUE
    out  dx, eax
    pop  ecx
    ret

; ----------------------------------------------------------------------------
; Track active 32-bit MMIO spans so relocated BAR0 entries never collide
; ----------------------------------------------------------------------------
reserve_span:
    cmp  word [pool_len], POOL_CAP
    jae  .full
    cmp  eax, 0x00100000
    jb   .full
    cmp  edx, 0x10000000
    jbe  .min
    mov  edx, 0x00100000
.min:
    cmp  edx, 0x00001000
    jae  .store
    mov  edx, 0x00001000
.store:
    movzx edi, word [pool_len]
    shl  edi, 3
    add  edi, mmio_pool
    mov  [edi], eax
    sub  edx, 1
    add  eax, edx
    jnc  .ok
    mov  eax, 0xFFFFFFFF
.ok:
    mov  [edi + 4], eax
    inc  word [pool_len]
.full:
    ret

query_bar_span:
    push eax
    push ebx
    push ecx
    push esi
    mov  ecx, eax
    mov  bh, bl
    xor  esi, esi

    mov  al, cl
    and  al, 0x06
    cmp  al, 0x04
    jne  .save_cmd
    mov  bl, bh
    add  bl, 4
    call cfg_get32
    mov  esi, eax

.save_cmd:
    mov  bl, 0x04
    call cfg_get32
    push eax
    and  eax, 0xFFFFFFF9
    mov  bl, 0x04
    call cfg_put32

    mov  eax, 0xFFFFFFFF
    mov  bl, bh
    call cfg_put32
    mov  bl, bh
    call cfg_get32
    and  eax, 0xFFFFFFF0
    test eax, eax
    jz   .def
    cmp  eax, 0xFFFFFFF0
    je   .def
    not  eax
    add  eax, 1
    jc   .def
    cmp  eax, 0x10000000
    ja   .def
    mov  edx, eax
    jmp  .restore
.def:
    mov  edx, 0x00010000
.restore:
    mov  eax, ecx
    mov  bl, bh
    call cfg_put32

    mov  al, cl
    and  al, 0x06
    cmp  al, 0x04
    jne  .restore_cmd
    mov  eax, esi
    mov  bl, bh
    add  bl, 4
    call cfg_put32

.restore_cmd:
    pop  eax
    mov  bl, 0x04
    call cfg_put32

    pop  esi
    pop  ecx
    pop  ebx
    pop  eax
    ret

index_active_mmio:
    mov  word [pool_len], 0
    mov  eax, [mcfg_base]
    test eax, eax
    jz   .pci
    mov  edx, [mcfg_span]
    call reserve_span

.pci:
    mov  byte [iter_bus], 0
.b:
    mov  byte [iter_dev], 0
.d:
    mov  byte [iter_fn], 0
.f:
    mov  bl, 0x00
    call cfg_get32
    cmp  eax, 0xFFFFFFFF
    jne  .present
    cmp  byte [iter_fn], 0
    je   .nd
    jmp  .nf
.present:
    mov  bl, 0x0C
    call cfg_get32
    shr  eax, 16
    mov  [header_kind], al
    and  al, 0x7F
    mov  cl, 6
    cmp  al, 0x00
    je   .bars
    mov  cl, 2
    cmp  al, 0x01
    je   .bars
    jmp  .mf
.bars:
    xor  ch, ch
.next_bar:
    cmp  word [pool_len], POOL_CAP
    jae  .mf
    mov  bl, ch
    shl  bl, 2
    add  bl, 0x10
    call cfg_get32
    test eax, eax
    jz   .adv
    test al, 1
    jnz  .adv
    mov  edx, eax
    and  dl, 0x06
    cmp  dl, 0x04
    jne  .mem32
    push eax
    add  bl, 4
    call cfg_get32
    mov  ebp, eax
    pop  eax
    sub  bl, 4
    inc  ch
    test ebp, ebp
    jnz  .adv
.mem32:
    mov  ebp, eax
    and  ebp, 0xFFFFFFF0
    jz   .adv
    push ebx
    push ecx
    call query_bar_span
    mov  eax, ebp
    call reserve_span
    pop  ecx
    pop  ebx
.adv:
    inc  ch
    cmp  ch, cl
    jb   .next_bar
.mf:
    cmp  byte [iter_fn], 0
    jne  .nf
    test byte [header_kind], 0x80
    jz   .nd
.nf:
    inc  byte [iter_fn]
    cmp  byte [iter_fn], 8
    jb   .f
.nd:
    inc  byte [iter_dev]
    cmp  byte [iter_dev], 32
    jb   .d
    inc  byte [iter_bus]
    jnz  .b
    ret

; ----------------------------------------------------------------------------
; Parent bridge 32-bit aperture discovery and aligned placement
; ----------------------------------------------------------------------------
resolve_bridge_window:
    cmp  byte [cand_bus], 0
    jne  .child
    mov  dword [aperture_lo], 0x80000000
    mov  dword [aperture_hi], 0xFEBFFFFF
    stc
    ret
.child:
    mov  byte [iter_bus], 0
.b:
    mov  byte [iter_dev], 0
.d:
    mov  byte [iter_fn], 0
.f:
    mov  bl, 0x00
    call cfg_get32
    cmp  eax, 0xFFFFFFFF
    jne  .live
    cmp  byte [iter_fn], 0
    je   .nd
    jmp  .nf
.live:
    mov  bl, 0x0C
    call cfg_get32
    shr  eax, 16
    mov  [header_kind], al
    and  al, 0x7F
    cmp  al, 0x01
    jne  .mf
    mov  bl, 0x18
    call cfg_get32
    shr  eax, 8
    cmp  al, [cand_bus]
    jne  .mf

    mov  bl, 0x20
    call cfg_get32
    mov  bx, ax
    shr  eax, 16
    cmp  ax, bx
    jb   .pref
    and  ebx, 0x0000FFF0
    shl  ebx, 16
    mov  [aperture_lo], ebx
    and  eax, 0x0000FFF0
    shl  eax, 16
    or   eax, 0x000FFFFF
    mov  [aperture_hi], eax
    stc
    ret
.pref:
    mov  bl, 0x28
    call cfg_get32
    test eax, eax
    jnz  .mf
    mov  bl, 0x2C
    call cfg_get32
    test eax, eax
    jnz  .mf
    mov  bl, 0x24
    call cfg_get32
    mov  bx, ax
    shr  eax, 16
    cmp  ax, bx
    jb   .mf
    and  ebx, 0x0000FFF0
    shl  ebx, 16
    mov  [aperture_lo], ebx
    and  eax, 0x0000FFF0
    shl  eax, 16
    or   eax, 0x000FFFFF
    mov  [aperture_hi], eax
    stc
    ret
.mf:
    cmp  byte [iter_fn], 0
    jne  .nf
    test byte [header_kind], 0x80
    jz   .nd
.nf:
    inc  byte [iter_fn]
    cmp  byte [iter_fn], 8
    jb   .f
.nd:
    inc  byte [iter_dev]
    cmp  byte [iter_dev], 32
    jb   .d
    inc  byte [iter_bus]
    jnz  .b
    clc
    ret

find_gap:
    mov  ebx, [need_align]
    sub  ebx, 1
    add  eax, ebx
    jc   .none
    not  ebx
    and  eax, ebx
.try:
    mov  edx, eax
    add  edx, [need_align]
    jc   .none
    sub  edx, 1
    jc   .none
    cmp  edx, [ceiling_addr]
    ja   .none

    mov  cx, [pool_len]
    mov  si, mmio_pool
.chk:
    test cx, cx
    jz   .ok
    cmp  edx, [si]
    jb   .next
    cmp  eax, [si + 4]
    ja   .next
    mov  eax, [si + 4]
    add  eax, 1
    jc   .none
    mov  ebx, [need_align]
    sub  ebx, 1
    add  eax, ebx
    jc   .none
    not  ebx
    and  eax, ebx
    jmp  .try
.next:
    add  si, 8
    dec  cx
    jmp  .chk
.ok:
    ret
.none:
    xor  eax, eax
    ret

select_base32:
    mov  eax, [aperture_hi]
    mov  [ceiling_addr], eax
    mov  eax, [aperture_lo]
    cmp  eax, 0xD0000000
    jae  .fallback
    cmp  dword [aperture_hi], 0xD0000000
    jb   .fallback
    mov  eax, 0xD0000000
    call find_gap
    test eax, eax
    jnz  .done
.fallback:
    mov  eax, [aperture_lo]
    call find_gap
.done:
    ret

; ----------------------------------------------------------------------------
; Eligible PCI class filter (AX = BaseClass:SubClass, DL = ProgIF)
; Ethernet (02:00) is always enabled as standard (use /X:VVVV:DDDD to exclude)
; ----------------------------------------------------------------------------
identify_class:
    cmp  ax, 0x0403
    je   .hda
    cmp  ax, 0x0401
    je   .mmaud
    cmp  ax, 0x0C03
    je   .usb
    cmp  ax, 0x0200
    je   .eth
    cmp  ax, 0x0280
    je   .wifi
    cmp  ax, 0x0106
    je   .sata
    cmp  ax, 0x0108
    je   .nvme
    cmp  ax, 0x0805
    je   .sdhc
    cmp  ax, 0x0700
    je   .ser
    cmp  ax, 0x0701
    je   .lpt
    cmp  ax, 0x0C05
    je   .smbus
    cmp  ax, 0x0C80
    je   .serbus
    cmp  ax, 0x0D11
    je   .bt
    cmp  ax, 0x1180
    je   .dasp
    clc
    ret
.hda:
    mov  si, tag_hda
    stc
    ret
.mmaud:
    mov  si, tag_mmaud
    stc
    ret
.usb:
    cmp  dl, 0x40
    je   .skip
    cmp  byte [opt_no_usb], 1
    je   .skip
    cmp  dl, 0x30
    je   .xhci
    mov  si, tag_usb
    stc
    ret
.xhci:
    mov  si, tag_xhci
    stc
    ret
.eth:
    mov  si, tag_eth
    stc
    ret
.wifi:
    cmp  byte [opt_no_wifi], 1
    je   .skip
    mov  si, tag_wifi
    stc
    ret
.sata:
    cmp  byte [opt_no_stor], 1
    je   .skip
    mov  si, tag_sata
    stc
    ret
.nvme:
    cmp  byte [opt_no_stor], 1
    je   .skip
    mov  si, tag_nvme
    stc
    ret
.sdhc:
    mov  si, tag_sdhc
    stc
    ret
.ser:
    mov  si, tag_ser
    stc
    ret
.lpt:
    mov  si, tag_lpt
    stc
    ret
.smbus:
    mov  si, tag_smbus
    stc
    ret
.serbus:
    mov  si, tag_serbus
    stc
    ret
.bt:
    mov  si, tag_bt
    stc
    ret
.dasp:
    mov  si, tag_dasp
    stc
    ret
.skip:
    clc
    ret

; ----------------------------------------------------------------------------
; Scan all PCI devices and move eligible >4 GiB BAR0 entries below 4 GiB
; ----------------------------------------------------------------------------
sweep_pci_devices:
    mov  word [seen_count], 0
    mov  byte [iter_bus], 0
.b:
    mov  byte [iter_dev], 0
.d:
    mov  byte [iter_fn], 0
.f:
    mov  bl, 0x00
    call cfg_get32
    cmp  eax, 0xFFFFFFFF
    jne  .present
    cmp  byte [iter_fn], 0
    je   .nd
    jmp  .nf
.present:
    mov  [dev_ids], eax
    mov  bl, 0x0C
    call cfg_get32
    shr  eax, 16
    mov  [header_kind], al

    mov  eax, [dev_ids]
    call device_skipped
    jc   .mf

    mov  bl, 0x08
    call cfg_get32
    mov  dl, ah
    shr  eax, 16
    call identify_class
    jnc  .mf

    mov  [cand_tag], si
    call relocate_single_bar0

.mf:
    cmp  byte [iter_fn], 0
    jne  .nf
    test byte [header_kind], 0x80
    jz   .nd
.nf:
    inc  byte [iter_fn]
    cmp  byte [iter_fn], 8
    jb   .f
.nd:
    inc  byte [iter_dev]
    cmp  byte [iter_dev], 32
    jb   .d
    inc  byte [iter_bus]
    jnz  .b

    cmp  byte [opt_mode], 0
    je   .done
    cmp  word [seen_count], 0
    jne  .done
    mov  si, text_empty
    call write_str
.done:
    ret

print_dev_prefix:
    mov  si, [cand_tag]
    call write_str
    mov  al, ' '
    call write_char
    mov  al, [iter_bus]
    call write_hex8
    mov  al, ':'
    call write_char
    mov  al, [iter_dev]
    call write_hex8
    mov  al, '.'
    call write_char
    mov  al, [iter_fn]
    call write_hex8
    ret

print_verbose_dev_info:
    mov  si, text_v_id
    call write_str
    mov  ax, [dev_ids]
    call write_hex16
    mov  al, ':'
    call write_char
    mov  ax, [dev_ids + 2]
    call write_hex16
    mov  si, text_v_bar0
    call write_str
    mov  eax, [saved_hi]
    call write_hex32
    mov  al, ':'
    call write_char
    mov  eax, [saved_lo]
    call write_hex32
    mov  si, text_crlf
    call write_str
    ret

print_verbose_move_details:
    mov  si, text_v_span
    call write_str
    mov  eax, [bar_span]
    call write_hex32
    mov  si, text_v_win
    call write_str
    mov  eax, [aperture_lo]
    call write_hex32
    mov  al, '-'
    call write_char
    mov  eax, [aperture_hi]
    call write_hex32
    mov  si, text_crlf
    call write_str
    ret

relocate_single_bar0:
    push ax
    mov  al, [iter_bus]
    mov  ah, [iter_dev]
    push ax
    mov  al, [iter_fn]
    mov  ah, [header_kind]
    push ax

    mov  dword [saved_hi], 0
    mov  bl, 0x10
    call cfg_get32
    mov  [saved_lo], eax
    test al, 1
    jnz  .done
    and  al, 0x06
    cmp  al, 0x04
    jne  .below_4g

    mov  bl, 0x14
    call cfg_get32
    mov  [saved_hi], eax
    test eax, eax
    jnz  .above_4g

.below_4g:
    cmp  byte [opt_mode], 2
    jne  .done
    call print_dev_prefix
    mov  si, text_below4g
    call write_str
    call print_verbose_dev_info
    jmp  .done

.above_4g:
    mov  bl, 0x04
    call cfg_get32
    mov  [saved_cmd], eax
    and  eax, 0xFFFFFFF9
    mov  bl, 0x04
    call cfg_put32

    mov  eax, 0xFFFFFFFF
    mov  bl, 0x10
    call cfg_put32
    mov  bl, 0x10
    call cfg_get32
    and  eax, 0xFFFFFFF0
    not  eax
    add  eax, 1
    mov  [bar_span], eax

    mov  eax, [saved_lo]
    mov  bl, 0x10
    call cfg_put32
    mov  eax, [saved_hi]
    mov  bl, 0x14
    call cfg_put32
    mov  eax, [saved_cmd]
    mov  bl, 0x04
    call cfg_put32

    ; Require non-zero power-of-two span in [256 B, 1 MiB]
    mov  eax, [bar_span]
    test eax, eax
    jz   .done
    mov  ebx, eax
    dec  ebx
    test eax, ebx
    jnz  .done
    cmp  eax, 0x00000100
    jb   .done
    cmp  eax, 0x00100000
    ja   .done
    cmp  eax, 0x00001000
    jae  .align_ok
    mov  eax, 0x00001000
.align_ok:
    mov  [need_align], eax

    mov  al, [iter_bus]
    mov  [cand_bus], al
    mov  al, [iter_dev]
    mov  [cand_dev], al
    mov  al, [iter_fn]
    mov  [cand_fn], al

    call resolve_bridge_window
    jnc  .done
    call select_base32
    test eax, eax
    jz   .done
    mov  [target_addr], eax

    mov  al, [cand_bus]
    mov  [iter_bus], al
    mov  al, [cand_dev]
    mov  [iter_dev], al
    mov  al, [cand_fn]
    mov  [iter_fn], al

    inc  word [seen_count]
    mov  eax, [target_addr]
    mov  edx, [need_align]
    call reserve_span

    cmp  byte [opt_mode], 0
    je   .commit_check

    call print_dev_prefix
    mov  si, text_arrow
    call write_str
    mov  eax, [target_addr]
    call write_hex32
    cmp  byte [opt_mode], 2
    jne  .commit_check
    mov  si, text_can_move
    call write_str

.commit_check:
    cmp  byte [opt_apply], 1
    jne  .dry_label

    mov  eax, [saved_cmd]
    and  eax, 0xFFFFFFF9
    mov  bl, 0x04
    call cfg_put32

    mov  eax, [saved_lo]
    and  eax, 0x0000000F
    or   eax, [target_addr]
    mov  bl, 0x10
    call cfg_put32

    xor  eax, eax
    mov  bl, 0x14
    call cfg_put32

    mov  eax, [saved_cmd]
    or   eax, 0x00000002
    mov  bl, 0x04
    call cfg_put32

    cmp  byte [opt_mode], 0
    je   .done
    mov  si, text_ok
    call write_str
    cmp  byte [opt_mode], 2
    jne  .done
    call print_verbose_dev_info
    call print_verbose_move_details
    jmp  .done

.dry_label:
    cmp  byte [opt_mode], 0
    je   .done
    mov  si, text_dry
    call write_str
    cmp  byte [opt_mode], 2
    jne  .done
    call print_verbose_dev_info
    call print_verbose_move_details

.done:
    pop  ax
    mov  [iter_fn], al
    mov  [header_kind], ah
    pop  ax
    mov  [iter_bus], al
    mov  [iter_dev], ah
    pop  ax
    ret

; ----------------------------------------------------------------------------
; DOS INT 21h output helpers
; ----------------------------------------------------------------------------
write_char:
    push ax
    push dx
    mov  dl, al
    mov  ah, 0x02
    int  0x21
    pop  dx
    pop  ax
    ret

write_str:
    push ax
    push dx
    mov  dx, si
    mov  ah, 0x09
    int  0x21
    pop  dx
    pop  ax
    ret

write_hex8:
    push ax
    shr  al, 4
    call .nib
    pop  ax
    and  al, 0x0F
.nib:
    add  al, '0'
    cmp  al, '9'
    jbe  .out
    add  al, 7
.out:
    jmp  write_char

write_hex16:
    push ax
    mov  al, ah
    call write_hex8
    pop  ax
    jmp  write_hex8

write_hex32:
    push eax
    shr  eax, 16
    call write_hex16
    pop  eax
    jmp  write_hex16

; ----------------------------------------------------------------------------
; Flat 4 GiB Unreal Mode descriptor table
; ----------------------------------------------------------------------------
align 8
desc_table:
    dq 0x0000000000000000
    dw 0xFFFF
    dw 0x0000
    db 0x00
    db 0x92
    db 0xCF
    db 0x00
desc_table_end:

desc_ptr:
    dw desc_table_end - desc_table - 1
    dd 0

; ----------------------------------------------------------------------------
; Strings and static data
; ----------------------------------------------------------------------------
author_sig    db "PCI4G - Author: Stavros957 (2026)", 0

tag_hda       db "HDA$"
tag_mmaud     db "MMAUD$"
tag_xhci      db "xHCI$"
tag_usb       db "USB$"
tag_eth       db "ETH$"
tag_wifi      db "WIFI$"
tag_sata      db "SATA$"
tag_nvme      db "NVME$"
tag_sdhc      db "SDHC$"
tag_ser       db "SER$"
tag_lpt       db "LPT$"
tag_smbus     db "SMBUS$"
tag_serbus    db "I2C/GPIO$"
tag_bt        db "BT$"
tag_dasp      db "DASP$"

text_title    db "PCI4G - Author: Stavros957 (2026) (/? for help)", 13, 10, "$"
text_arrow    db " -> 0x$"
text_can_move db " (can be moved below 4G)$"
text_below4g  db " below 4G (no change needed)", 13, 10, "$"
text_ok       db " [OK]", 13, 10, "$"
text_dry      db " [DRY]", 13, 10, "$"
text_empty    db "No >4G BAR0 candidates.", 13, 10, "$"
text_v_id     db "  ID: $"
text_v_bar0   db "  BAR0: 0x$"
text_v_span   db "  Size: 0x$"
text_v_win    db "  Window: 0x$"
text_crlf     db 13, 10, "$"

text_usage    db "PCI4G - Relocate safe >4 GiB 64-bit PCI BAR0s below 4 GiB", 13, 10
              db "Author: Stavros957 (2026)", 13, 10
              db "Usage: PCI4G.COM [/A] [/U] [/S] [/N] [/Q | /M | /V] [/X:VVVV:DDDD] [/? | /H]", 13, 10
              db "  (no args)     Dry-run with minimal output (same as /M)", 13, 10
              db "  /A            Apply BAR0 changes to hardware", 13, 10
              db "  /U            Skip USB controllers (0C:03)", 13, 10
              db "  /S            Skip storage controllers (01:06 SATA, 01:08 NVMe)", 13, 10
              db "  /N            Skip Wi-Fi/other net controllers (02:80; 02:00 ETH stays on)", 13, 10
              db "  /Q            Quiet mode (no output, ideal for AUTOEXEC.BAT)", 13, 10
              db "  /M            Minimal mode (default: one line per >4G candidate)", 13, 10
              db "  /V            Verbose mode (shows movable >4G and <4G no-change devs)", 13, 10
              db "  /X:VVVV:DDDD  Exclude Vendor:Device hex ID (repeatable, max 16)", 13, 10
              db "  /? or /H      Show this help", 13, 10
              db "Scans ACPI RSDP (0xF05B0, EBDA, ROM, E820) -> XSDT -> MCFG.", 13, 10, "$"

opt_apply     db 0
opt_no_usb    db 0
opt_no_stor   db 0
opt_no_wifi   db 0
opt_mode      db 1
opt_help      db 0
skip_count    db 0
unreal_active db 0
iter_bus      db 0
iter_dev      db 0
iter_fn       db 0
header_kind   db 0
cand_bus      db 0
cand_dev      db 0
cand_fn       db 0
cand_tag      dw 0
pool_len      dw 0
seen_count    dw 0
mcfg_base     dd 0
mcfg_span     dd 0x10000000
rsdp_base     dd 0
xsdt_base     dd 0
xsdt_items    dd 0
xsdt_pos      dd 0
tbl_lo        dd 0
tbl_hi        dd 0
dev_ids       dd 0
saved_lo      dd 0
saved_hi      dd 0
saved_cmd     dd 0
bar_span      dd 0
need_align    dd 0
aperture_lo   dd 0
aperture_hi   dd 0
ceiling_addr  dd 0
target_addr   dd 0

SECTION .bss
e820_slot     resb 24
skip_table    resd SKIP_CAP
mmio_pool     resd (POOL_CAP * 2)
