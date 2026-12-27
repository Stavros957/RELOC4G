; ============================================================================
; PCIBEL4.SYS - Real-mode DOS CONFIG.SYS driver (.386) [v1.1 + /S and /Q]
; Author: Stavros957 (2026)
; Target: MSI MAG B460 (Intel B460 / Comet Lake)
;
; Relocates >4GB 64-bit PCI/PCIe BARs and bridge prefetchable windows below
; 4GB (largest allocation first) for USB (incl. PCH xHCI & ASMedia ASM3241),
; Audio (HD Audio, AC'97, Intel DSP), and Storage (IDE, SATA, RAID, NVMe),
; skipping bridges that host non-target large 64-bit BARs (e.g. GPU ReBAR),
; with on-screen hex + Vendor:Device ID logging of every target/relocated/
; skipped node.
;
; v1.1 changes:
;   1. Log TGT lines only for BARs actually mapped >4GB (B_ORIG_HI != 0).
;   2. Force BH=0, BL=7 and preserve BX/BP inside putc (INT 10h / AH=0Eh).
;   3. Preserve max_fn across recursive scan_bus calls.
;   4. Track visited PCI buses (256-bit bitmap) and deduplicate BDF entries
;      in scan_bus so a bus or BDF is never scanned twice.
;
; Assemble:
;   nasm -f bin pcibel4.asm -o PCIBEL4.SYS
; Install (first line of CONFIG.SYS):
;   DEVICE=C:\DOS\PCIBEL4.SYS
;   DEVICE=C:\DOS\PCIBEL4.SYS /S
;   DEVICE=C:\DOS\PCIBEL4.SYS /Q
; ============================================================================
bits 16
cpu  386
org  0x0000

section .text

; ---------- DOS Device Driver Header (18 bytes = 0x0012) ----------
dd 0xFFFFFFFF               ; next driver link
dw 0x8000                   ; attribute: character device
dw strategy                 ; strategy routine offset
dw interrupt                ; interrupt routine offset
db 'PCIBEL4$'               ; 8-byte device name
HEADER_SIZE     equ 0x0012

; ---------- Constants ----------
PCI_ADDR        equ 0x0CF8
PCI_DATA        equ 0x0CFC
MMIO_FLOOR_MIN  equ 0xB0000000
MMIO_CEILING    equ 0xDFFFFFFF
MAX_NODES       equ 96
MAX_BARS        equ 6
MAX_RANGES      equ 64
MAX_ITEMS       equ 64

; Node struct layout (stride = NODE_SIZE bytes)
N_BUS           equ 0       ; db
N_DEV           equ 1       ; db
N_FN            equ 2       ; db
N_HDR           equ 3       ; db (0 = endpoint, 1 = bridge)
N_BCLASS        equ 4       ; db
N_SCLASS        equ 5       ; db
N_CMD           equ 6       ; dw original Command reg
N_PARENT        equ 8       ; dw parent index (0xFFFF = none)
N_SECBUS        equ 10      ; db
N_PREF64        equ 11      ; db (1 if 64-bit pref window)
N_REL_TREE      equ 12      ; db (1 if root of subtree to relocate)
N_SKIP_LOGGED   equ 13      ; db (1 if SKIP line already printed for bridge)
N_PBASE_LO      equ 14      ; dd orig pref base low
N_PBASE_HI      equ 18      ; dd orig pref base high
N_PLIM_LO       equ 22      ; dd orig pref limit low
N_PLIM_HI       equ 26      ; dd orig pref limit high
N_NEW_PBASE     equ 30      ; dd new <4GB pref base
N_NEW_PLIM      equ 34      ; dd new <4GB pref limit
N_VENDOR        equ 38      ; dw PCI Vendor ID
N_DEVICE        equ 40      ; dw PCI Device ID
N_BARS          equ 42      ; 6 * BAR_SIZE bytes
BAR_SIZE        equ 20

; Bar entry layout (offset within BAR_SIZE)
B_PRESENT       equ 0       ; db
B_IS64          equ 1       ; db
B_ISPREF        equ 2       ; db
B_REG           equ 3       ; db config register offset
B_ORIG_LO       equ 4       ; dd
B_ORIG_HI       equ 8       ; dd
B_SIZE          equ 12      ; dd (0 if >=4GB or invalid)
B_NEW_BASE      equ 16      ; dd
NODE_SIZE       equ (N_BARS + MAX_BARS * BAR_SIZE)  ; 162 bytes

; Used range struct (8 bytes)
R_START         equ 0       ; dd
R_END           equ 4       ; dd
RANGE_SIZE      equ 8

; Alloc item struct (12 bytes)
I_NODE          equ 0       ; dw node index
I_BAR           equ 2       ; dw bar index (0xFFFF = child bridge window)
I_SIZE          equ 4       ; dd
I_ALIGN         equ 8       ; dd
ITEM_SIZE       equ 12

; Per-call stack frame layout inside layout_subtree (relative to BP, even size)
F_ITEMS         equ 0
F_CURSOR        equ (MAX_ITEMS * ITEM_SIZE)         ; dd
F_PARENT        equ (F_CURSOR + 4)                  ; dw
F_CHILD         equ (F_PARENT + 2)                  ; dw
F_APPLY         equ (F_CHILD + 2)                   ; db
F_PAD           equ (F_APPLY + 1)                   ; db
FRAME_SIZE      equ ((F_PAD + 2) & ~1)

; ---------- Request Packet Pointers ----------
req_off         dw 0
req_seg         dw 0

strategy:
    mov [cs:req_off], bx
    mov [cs:req_seg], es
    retf

interrupt:
    pushad
    push ds
    push es
    mov ax, cs
    mov ds, ax
    les bx, [req_off]
    cmp byte [es:bx + 2], 0     ; Command 0 = INIT
    jne .done_ok
    call parse_cmd_switches
    call main_init
    ; Keep only the 18-byte device header resident after INIT
    les bx, [req_off]
    mov word [es:bx + 14], HEADER_SIZE
    mov [es:bx + 16], cs
.done_ok:
    mov word [es:bx + 3], 0x0100 ; Status: DONE
    pop es
    pop ds
    popad
    retf

; ============================================================================
; Parse CONFIG.SYS command line from INIT Request Header (ES:BX + 0x12)
; quiet_mode: 0 = full, 1 = /S (summary + ERR), 2 = /Q (ERR only)
; ============================================================================
parse_cmd_switches:
    push ax
    push si
    push ds
    mov byte [cs:quiet_mode], 0
    lds si, [es:bx + 18]        ; 0x12 = DWORD far ptr to CONFIG.SYS args
.scan:
    lodsb
    cmp al, 0x0D                ; CR
    je .done
    cmp al, 0x0A                ; LF
    je .done
    test al, al                 ; NUL
    jz .done
    cmp al, '/'
    je .opt
    cmp al, '-'
    jne .scan
.opt:
    lodsb
    cmp al, 0x0D
    je .done
    cmp al, 0x0A
    je .done
    test al, al
    jz .done
    or al, 0x20                 ; lowercase
    cmp al, 'q'
    jne .chk_s
    mov byte [cs:quiet_mode], 2
    jmp .scan
.chk_s:
    cmp al, 's'
    jne .scan
    cmp byte [cs:quiet_mode], 2 ; /Q overrides /S if both are given
    je .scan
    mov byte [cs:quiet_mode], 1
    jmp .scan
.done:
    pop ds
    pop si
    pop ax
    ret

; ============================================================================
; Main Initialization Flow
; ============================================================================
main_init:
    ; Zero BSS tables explicitly (flat .SYS binary omits nobits section)
    push es
    mov ax, ds
    mov es, ax
    cld
    xor ax, ax
    mov di, nodes
    mov cx, (MAX_NODES * NODE_SIZE) / 2
    rep stosw
    mov di, used_ranges
    mov cx, (MAX_RANGES * RANGE_SIZE) / 2
    rep stosw
    mov di, bus_visited
    mov cx, 16                  ; 32 bytes (256 bits)
    rep stosw
    pop es

    cmp byte [cs:quiet_mode], 2
    jae .skip_banner
    mov si, msg_banner
    call print_always
.skip_banner:

    ; 1. Read Comet Lake TOLUD (00:00.0, offset 0xBC, bits 31:20)
    xor eax, eax
    mov al, 0xBC
    call pci_read32
    push eax                    ; save raw 0xBC DWORD
    mov si, msg_tolud_raw
    call print_str
    call print_hex32
    call print_crlf
    pop eax

    and eax, 0xFFF00000
    cmp eax, 0x40000000
    jb .tolud_fallback
    cmp eax, MMIO_CEILING
    jbe .tolud_ok
.tolud_fallback:
    mov eax, 0x80000000         ; safe fallback if unexpected value
.tolud_ok:
    cmp eax, MMIO_FLOOR_MIN
    jae .floor_ok
    mov eax, MMIO_FLOOR_MIN
.floor_ok:
    mov [mmio_floor], eax
    mov si, msg_floor
    call print_str
    call print_hex32
    call print_crlf

    ; 2. Reserve Host Bridge PCIEXBAR ECAM region (00:00.0, offset 0x60/0x64)
    call reserve_pciexbar

    ; 3. Scan PCI hierarchy starting at bus 0, parent = 0xFFFF
    xor ax, ax
    mov bx, 0xFFFF
    call scan_bus

    ; 4. Record existing <4GB BARs and bridge windows into used_ranges
    call collect_existing_used
    call sort_used

    ; 5. Mark highest ancestor bridge with >4GB pref window for target devices
    call mark_relocation_roots

    ; 6. Relocate each marked bridge subtree (largest allocations first)
    xor cx, cx
.br_loop:
    cmp cx, [node_count]
    jae .standalone
    push cx
    mov bx, cx
    call node_ptr               ; SI = &nodes[bx]
    cmp byte [si + N_REL_TREE], 1
    jne .br_next

    ; Pass 1: measure total required size (dl = 0)
    xor eax, eax
    xor dl, dl
    call layout_subtree
    add eax, 0x000FFFFF
    and eax, 0xFFF00000
    test eax, eax
    jz .br_next

    mov ecx, eax                ; size
    mov edx, 0x00100000         ; 1 MB bridge alignment
    call find_free_mmio
    jc .br_fail

    mov [si + N_NEW_PBASE], eax
    lea edx, [eax + ecx - 1]
    mov [si + N_NEW_PLIM], edx
    push eax
    call add_used_range
    call sort_used
    pop eax
    call log_bridge_move

    ; Pass 2: assign addresses descending by size (dl = 1)
    mov dl, 1
    call layout_subtree

    ; Program hardware registers for modified nodes in subtree
    call program_relocated
    inc word [moved_count]
    jmp .br_next
.br_fail:
    mov si, msg_nospace
    call print_always
.br_next:
    pop cx
    inc cx
    jmp .br_loop

    ; 7. Relocate standalone target devices (e.g. PCH xHCI, HD Audio/DSP, SATA,
    ;    non-prefetchable 64-bit BARs, or downstream target BARs not already
    ;    assigned via a relocated bridge)
.standalone:
    xor cx, cx
.st_loop:
    cmp cx, [node_count]
    jae .finish
    push cx
    mov bx, cx
    call node_ptr               ; SI = &nodes[bx]
    call is_target_device
    jc .st_next
    xor di, di
.st_bar:
    cmp di, MAX_BARS
    jae .st_next
    call bar_ptr                ; BP = &nodes[bx].bars[di] (offset in DS)
    cmp byte [ds:bp + B_PRESENT], 1
    jne .st_bar_next
    cmp byte [ds:bp + B_IS64], 1
    jne .st_bar_next
    cmp dword [ds:bp + B_ORIG_HI], 0
    je .st_bar_next
    call log_target_bar
    cmp dword [ds:bp + B_NEW_BASE], 0
    jne .st_bar_next
    mov ecx, [ds:bp + B_SIZE]
    test ecx, ecx
    jz .st_bar_next
    mov edx, ecx                ; natural alignment == size
    call find_free_mmio
    jc .st_nospace
    mov [ds:bp + B_NEW_BASE], eax
    lea edx, [eax + ecx - 1]
    call add_used_range
    call sort_used
    call log_bar_move
    ; Disable I/O, Memory Space & Bus Master while updating 64-bit BAR, then restore
    mov ch, [si + N_BUS]
    mov cl, [si + N_DEV]
    mov dh, [si + N_FN]
    mov dl, 0x04
    call make_bdf
    movzx ebx, word [si + N_CMD]
    and bx, 0xFFF8
    call pci_write32
    call program_single_bar
    mov dl, 0x04
    call make_bdf
    movzx ebx, word [si + N_CMD]
    call pci_write32
    call log_bar_readback
    inc word [moved_count]
    jmp .st_bar_next
.st_nospace:
    push si
    mov si, msg_nospace
    call print_always
    pop si
.st_bar_next:
    inc di
    jmp .st_bar
.st_next:
    pop cx
    inc cx
    jmp .st_loop

.finish:
    cmp byte [cs:quiet_mode], 2
    jae .finish_done
    mov byte [cs:force_print], 1
    mov si, msg_done
    call print_str
    movzx eax, word [moved_count]
    call print_hex16
    call print_crlf
    mov byte [cs:force_print], 0
.finish_done:
    ret

; ============================================================================
; Reserve Host Bridge PCIEXBAR ECAM region (00:00.0 offset 0x60 / 0x64)
; ============================================================================
reserve_pciexbar:
    pushad
    xor eax, eax
    mov al, 0x60                ; PCIEXBAR low DWORD
    call pci_read32
    test al, 1                  ; bit 0 = PCIEXBAREN
    jz .done
    mov ebx, eax
    xor eax, eax
    mov al, 0x64                ; PCIEXBAR high DWORD
    call pci_read32
    test eax, eax               ; ignore if mapped above 4GB
    jnz .done
    mov cl, bl
    shr cl, 1
    and cl, 0x07                ; bits [3:1] Length
    mov edx, 0x10000000         ; 000 = 256 MB (buses 0-255)
    cmp cl, 1
    jne .chk64
    mov edx, 0x08000000         ; 001 = 128 MB (buses 0-127)
    jmp .mask
.chk64:
    cmp cl, 2
    jne .mask
    mov edx, 0x04000000         ; 010 = 64 MB (buses 0-63)
.mask:
    mov eax, ebx
    mov ecx, edx
    dec ecx
    not ecx
    and eax, ecx                ; aligned ECAM base
    lea edx, [eax + edx - 1]    ; inclusive end
    call add_used_range
.done:
    popad
    ret

; ============================================================================
; PCI Config Space Access (0xCF8 / 0xCFC)
; ============================================================================
pci_read32:
    push edx
    and eax, 0x00FFFFFC
    or  eax, 0x80000000
    mov dx, PCI_ADDR
    out dx, eax
    mov dx, PCI_DATA
    in  eax, dx
    pop edx
    ret

pci_write32:
    ; Input: EAX = addr, EBX = value
    push edx
    and eax, 0x00FFFFFC
    or  eax, 0x80000000
    mov dx, PCI_ADDR
    out dx, eax
    mov eax, ebx
    mov dx, PCI_DATA
    out dx, eax
    pop edx
    ret

make_bdf:
    ; Input: CH=bus, CL=dev, DH=fn, DL=reg -> EAX = 0x00BBDFRR (preserves EBX)
    push ebx
    xor eax, eax
    mov al, ch
    shl eax, 16
    movzx ebx, cl
    and bl, 0x1F
    shl ebx, 11
    or  eax, ebx
    movzx ebx, dh
    and bl, 0x07
    shl ebx, 8
    or  eax, ebx
    movzx ebx, dl
    or  eax, ebx
    pop ebx
    ret

; ============================================================================
; Check if BDF (CH=bus, CL=dev, DH=fn) already exists in nodes[]
; Returns CF=1 if duplicate, CF=0 if new
; ============================================================================
bdf_exists:
    push ax
    push bx
    push si
    xor bx, bx
.loop:
    cmp bx, [node_count]
    jae .not_found
    call node_ptr
    cmp [si + N_BUS], ch
    jne .next
    cmp [si + N_DEV], cl
    jne .next
    cmp [si + N_FN], dh
    je .found
.next:
    inc bx
    jmp .loop
.found:
    stc
    jmp .ret
.not_found:
    clc
.ret:
    pop si
    pop bx
    pop ax
    ret

; ============================================================================
; Recursive Bus Scanner (with visited-bus bitmap and BDF deduplication)
; Input: AL = bus, BX = parent node index
; ============================================================================
scan_bus:
    pushad
    movzx edi, al
    bts [bus_visited], edi
    jc .ret                     ; bus already scanned

    mov ch, al                  ; CH = bus
    mov [cur_parent], bx
    xor cl, cl                  ; CL = dev (0..31)
.dev_loop:
    cmp cl, 32
    jae .ret
    xor dh, dh
    xor dl, dl
    call make_bdf
    call pci_read32
    cmp ax, 0xFFFF
    je .next_dev
    mov dl, 0x0C
    call make_bdf
    call pci_read32
    shr eax, 16
    mov byte [max_fn], 1
    test al, 0x80
    jz .fn_loop
    mov byte [max_fn], 8
.fn_loop:
    cmp dh, [max_fn]
    jae .next_dev
    xor dl, dl
    call make_bdf
    call pci_read32
    cmp ax, 0xFFFF
    je .next_fn
    call bdf_exists
    jc .next_fn
    mov bx, [node_count]
    cmp bx, MAX_NODES
    jae .next_fn
    inc word [node_count]
    call node_ptr               ; SI = &nodes[bx] (preserves AX, DX)
    mov [si + N_VENDOR], ax
    shr eax, 16
    mov [si + N_DEVICE], ax
    mov [si + N_BUS], ch
    mov [si + N_DEV], cl
    mov [si + N_FN], dh
    mov ax, [cur_parent]
    mov [si + N_PARENT], ax
    mov byte [si + N_REL_TREE], 0
    mov byte [si + N_SKIP_LOGGED], 0
    mov dl, 0x04
    call make_bdf
    call pci_read32
    mov [si + N_CMD], ax
    mov dl, 0x08
    call make_bdf
    call pci_read32
    shr eax, 16
    mov [si + N_SCLASS], al
    mov [si + N_BCLASS], ah
    mov dl, 0x0C
    call make_bdf
    call pci_read32
    shr eax, 16
    and al, 0x7F
    mov [si + N_HDR], al
    push cx
    push dx
    push bx
    call probe_node_bars
    pop bx
    pop dx
    pop cx
    cmp byte [si + N_HDR], 1
    jne .next_fn
    mov dl, 0x18
    call make_bdf
    call pci_read32
    mov [si + N_SECBUS], ah
    mov dl, 0x24
    call make_bdf
    call pci_read32
    push bx                     ; preserve bridge node index BX
    mov bl, al
    and bl, 0x0F
    cmp bl, 1
    pop bx
    jne .skip_pref
    mov byte [si + N_PREF64], 1
    push eax
    and ax, 0xFFF0
    movzx eax, ax
    shl eax, 16
    mov [si + N_PBASE_LO], eax
    pop eax
    shr eax, 16
    and ax, 0xFFF0
    movzx eax, ax
    shl eax, 16
    or  eax, 0x000FFFFF
    mov [si + N_PLIM_LO], eax
    mov dl, 0x28
    call make_bdf
    call pci_read32
    mov [si + N_PBASE_HI], eax
    mov dl, 0x2C
    call make_bdf
    call pci_read32
    mov [si + N_PLIM_HI], eax
.skip_pref:
    mov al, [si + N_SECBUS]
    cmp al, ch
    jbe .next_fn
    push word [cur_parent]
    mov al, [max_fn]
    push ax
    mov al, [si + N_SECBUS]
    call scan_bus
    pop ax
    mov [max_fn], al
    pop word [cur_parent]
.next_fn:
    inc dh
    jmp .fn_loop
.next_dev:
    inc cl
    jmp .dev_loop
.ret:
    popad
    ret

; ============================================================================
; Probe BAR sizes for node SI (CH=bus, CL=dev, DH=fn)
; Preserves DI (BAR slot index 0..5) and DX across all 32-bit config reads.
; ============================================================================
probe_node_bars:
    mov dl, 0x04
    call make_bdf
    movzx ebx, word [si + N_CMD]
    and bx, 0xFFF8              ; disable I/O, Memory, Bus Master during sizing
    call pci_write32
    mov byte [tmp_maxbar], MAX_BARS
    cmp byte [si + N_HDR], 1
    jne .start
    mov byte [tmp_maxbar], 2
.start:
    xor di, di
.loop:
    mov ax, di
    cmp al, [tmp_maxbar]
    jae .restore
    mov dl, al
    shl dl, 2
    add dl, 0x10
    call make_bdf
    call pci_read32
    test eax, eax
    jz .next
    test al, 1                  ; skip I/O BARs
    jnz .next
    call bar_ptr                ; BP = &si->bars[di] (preserves AX, DX)
    mov byte [ds:bp + B_PRESENT], 1
    mov [ds:bp + B_REG], dl
    mov bl, al
    shr bl, 3
    and bl, 1
    mov [ds:bp + B_ISPREF], bl
    mov bl, al
    shr bl, 1
    and bl, 3
    cmp bl, 2
    sete byte [ds:bp + B_IS64]
    mov [ds:bp + B_ORIG_LO], eax
    push eax                    ; save original low BAR DWORD
    call make_bdf
    mov ebx, 0xFFFFFFFF
    call pci_write32
    call make_bdf
    call pci_read32
    mov [ds:bp + B_SIZE], eax   ; stash low size mask without touching DI
    pop ebx
    call make_bdf
    call pci_write32
    cmp byte [ds:bp + B_IS64], 1
    jne .sz32
    add dl, 4
    call make_bdf
    call pci_read32
    mov [ds:bp + B_ORIG_HI], eax
    push eax                    ; save original high BAR DWORD
    call make_bdf
    mov ebx, 0xFFFFFFFF
    call pci_write32
    call make_bdf
    call pci_read32
    test eax, eax
    jz .hi_ok
    test al, 1
    jnz .hi_ok
    mov dword [ds:bp + B_SIZE], 0 ; BAR >= 4GB in size -> cannot fit below 4GB
    jmp .hi_restore
.hi_ok:
    mov eax, [ds:bp + B_SIZE]
    and eax, 0xFFFFFFF0
    test eax, eax
    jz .hi_zero
    not eax
    inc eax
    mov [ds:bp + B_SIZE], eax
    jmp .hi_restore
.hi_zero:
    mov dword [ds:bp + B_SIZE], 0
.hi_restore:
    pop ebx
    call make_bdf
    call pci_write32
    inc di                      ; skip high DWORD slot
    jmp .next
.sz32:
    mov dword [ds:bp + B_ORIG_HI], 0
    mov eax, [ds:bp + B_SIZE]
    and eax, 0xFFFFFFF0
    test eax, eax
    jz .sz32_zero
    not eax
    inc eax
    mov [ds:bp + B_SIZE], eax
    jmp .next
.sz32_zero:
    mov dword [ds:bp + B_SIZE], 0
.next:
    inc di
    jmp .loop
.restore:
    mov dl, 0x04
    call make_bdf
    movzx ebx, word [si + N_CMD]
    call pci_write32
    ret

; ============================================================================
; Target class filter: USB (0C/03), Audio (04/01,03,80), Storage (01/01,04,06,08)
; ============================================================================
is_target_device:
    mov al, [si + N_BCLASS]
    mov ah, [si + N_SCLASS]
    cmp al, 0x0C
    jne .chk_audio
    cmp ah, 0x03
    je .match
    stc
    ret
.chk_audio:
    cmp al, 0x04
    jne .chk_stor
    cmp ah, 0x01
    je .match
    cmp ah, 0x03
    je .match
    cmp ah, 0x80
    je .match
    stc
    ret
.chk_stor:
    cmp al, 0x01
    jne .no
    cmp ah, 0x01
    je .match
    cmp ah, 0x04
    je .match
    cmp ah, 0x06
    je .match
    cmp ah, 0x08
    je .match
.no:
    stc
    ret
.match:
    clc
    ret

; ============================================================================
; Check if subtree rooted at bridge node BX contains a non-target large 64-bit
; BAR (e.g. GPU display controller base class 0x03 or any >4GB BAR >= 16MB /
; unsized >=4GB BAR on a non-target device). Returns CF=1 if blocked.
; ============================================================================
subtree_has_blocker:
    push ax
    push bx
    push cx
    push dx
    push si
    push di
    push bp
    mov dx, bx                  ; DX = root bridge index
    xor cx, cx
.scan:
    cmp cx, [node_count]
    jae .ok
    mov bx, cx
    call node_ptr               ; SI = &nodes[cx]
    mov ax, [si + N_PARENT]
.anc:
    cmp ax, 0xFFFF
    je .next
    cmp ax, dx
    je .is_desc
    push si
    mov bx, ax
    call node_ptr
    mov ax, [si + N_PARENT]
    pop si
    jmp .anc
.is_desc:
    cmp byte [si + N_HDR], 0
    jne .next
    call is_target_device
    jnc .next
    xor di, di
.bchk:
    cmp di, MAX_BARS
    jae .next
    call bar_ptr
    cmp byte [ds:bp + B_PRESENT], 1
    jne .bnext
    cmp byte [ds:bp + B_IS64], 1
    jne .bnext
    cmp dword [ds:bp + B_ORIG_HI], 0
    je .bnext
    cmp byte [si + N_BCLASS], 0x03
    je .blocked
    mov eax, [ds:bp + B_SIZE]
    test eax, eax
    jz .blocked
    cmp eax, 0x01000000
    jae .blocked
.bnext:
    inc di
    jmp .bchk
.next:
    inc cx
    jmp .scan
.blocked:
    stc
    jmp .ret
.ok:
    clc
.ret:
    pop bp
    pop di
    pop si
    pop dx
    pop cx
    pop bx
    pop ax
    ret

; ============================================================================
; Mark top-most ancestor bridge with >4GB prefetchable window
; Only considers prefetchable 64-bit BARs (B_ISPREF == 1).
; ============================================================================
mark_relocation_roots:
    xor cx, cx
.loop:
    cmp cx, [node_count]
    jae .done
    mov bx, cx
    call node_ptr
    call is_target_device
    jc .next
    xor di, di
    xor al, al
.bchk:
    cmp di, MAX_BARS
    jae .bchk_done
    call bar_ptr
    cmp byte [ds:bp + B_PRESENT], 1
    jne .bnext
    cmp byte [ds:bp + B_IS64], 1
    jne .bnext
    cmp byte [ds:bp + B_ISPREF], 1
    jne .bnext
    cmp dword [ds:bp + B_ORIG_HI], 0
    je .bnext
    cmp dword [ds:bp + B_SIZE], 0
    je .bnext
    mov al, 1
.bnext:
    inc di
    jmp .bchk
.bchk_done:
    test al, al
    jz .next
    mov dx, 0xFFFF
    mov bx, [si + N_PARENT]
.up:
    cmp bx, 0xFFFF
    je .up_done
    push si
    call node_ptr
    cmp byte [si + N_HDR], 1
    jne .up_next
    cmp byte [si + N_PREF64], 1
    jne .up_next
    mov eax, [si + N_PBASE_HI]
    or  eax, [si + N_PLIM_HI]
    jz .up_next
    call subtree_has_blocker
    jnc .up_ok
    cmp byte [si + N_SKIP_LOGGED], 1
    je .up_next
    mov byte [si + N_SKIP_LOGGED], 1
    call log_bridge_skip
    jmp .up_next
.up_ok:
    mov dx, bx
.up_next:
    mov bx, [si + N_PARENT]
    pop si
    jmp .up
.up_done:
    cmp dx, 0xFFFF
    je .next
    push si
    mov bx, dx
    call node_ptr
    mov byte [si + N_REL_TREE], 1
    pop si
.next:
    inc cx
    jmp .loop
.done:
    ret

; ============================================================================
; Recursive subtree layout, sorted descending by size (largest first)
; Input:  BX = bridge node index, EAX = window start, DL = 0 (measure) / 1 (apply)
; Output: EAX = aligned end offset
; ============================================================================
layout_subtree:
    push bp
    sub sp, FRAME_SIZE
    mov bp, sp
    push bx
    push cx
    push si
    push di

    mov [ss:bp + F_APPLY], dl
    mov [ss:bp + F_CURSOR], eax
    mov [ss:bp + F_PARENT], bx
    xor cx, cx
    xor di, di
.scan:
    cmp di, [node_count]
    jae .sort_items
    mov bx, di
    call node_ptr               ; SI = &nodes[di]
    mov ax, [ss:bp + F_PARENT]
    cmp [si + N_PARENT], ax
    jne .scan_next
    mov [ss:bp + F_CHILD], di
    push di
    xor di, di
.cbar:
    cmp di, MAX_BARS
    jae .cbar_done
    push bp
    call bar_ptr                ; BP = &si->bars[di] (offset in DS)
    mov eax, [ds:bp + B_SIZE]
    mov bl, [ds:bp + B_PRESENT]
    and bl, [ds:bp + B_IS64]
    mov bh, [ds:bp + B_ISPREF]  ; respect hardware prefetchable bit strictly
    pop bp
    cmp bl, 1
    jne .cbar_next
    cmp bh, 1
    jne .cbar_next
    test eax, eax
    jz .cbar_next
    cmp cx, MAX_ITEMS
    jae .cbar_next
    push si
    mov si, cx
    imul si, ITEM_SIZE
    add si, bp
    push ax
    mov ax, [ss:bp + F_CHILD]
    mov [ss:si + I_NODE], ax
    pop ax
    mov [ss:si + I_BAR], di
    mov [ss:si + I_SIZE], eax
    mov [ss:si + I_ALIGN], eax
    pop si
    inc cx
.cbar_next:
    inc di
    jmp .cbar
.cbar_done:
    pop di
    cmp byte [si + N_HDR], 1
    jne .scan_next
    push cx
    mov bx, di
    xor eax, eax
    xor dl, dl
    call layout_subtree
    pop cx
    add eax, 0x000FFFFF
    and eax, 0xFFF00000
    test eax, eax
    jz .scan_next
    cmp cx, MAX_ITEMS
    jae .scan_next
    push si
    mov si, cx
    imul si, ITEM_SIZE
    add si, bp
    mov [ss:si + I_NODE], di
    mov word [ss:si + I_BAR], 0xFFFF
    mov [ss:si + I_SIZE], eax
    mov dword [ss:si + I_ALIGN], 0x00100000
    pop si
    inc cx
.scan_next:
    inc di
    jmp .scan

.sort_items:
    cmp cx, 2
    jb .assign
    xor di, di
.o_loop:
    mov ax, di
    inc ax
    cmp ax, cx
    jae .assign
    mov si, ax
.i_loop:
    cmp si, cx
    jae .o_next
    push di
    push si
    imul di, ITEM_SIZE
    add di, bp
    imul si, ITEM_SIZE
    add si, bp
    mov eax, [ss:di + I_SIZE]
    cmp eax, [ss:si + I_SIZE]
    jae .no_swap
    push cx
    mov cx, 3
.swp:
    mov eax, [ss:di]
    xchg eax, [ss:si]
    mov [ss:di], eax
    add di, 4
    add si, 4
    loop .swp
    pop cx
.no_swap:
    pop si
    pop di
    inc si
    jmp .i_loop
.o_next:
    inc di
    jmp .o_loop

.assign:
    xor di, di
.a_loop:
    cmp di, cx
    jae .done
    mov si, di
    imul si, ITEM_SIZE
    add si, bp
    mov eax, [ss:bp + F_CURSOR]
    mov edx, [ss:si + I_ALIGN]
    dec edx
    add eax, edx
    not edx
    and eax, edx
    mov bx, [ss:si + I_NODE]
    mov dx, [ss:si + I_BAR]
    cmp dx, 0xFFFF
    je .assign_bridge
    cmp byte [ss:bp + F_APPLY], 1
    jne .advance
    push si
    push bp
    push di
    call node_ptr               ; SI = &nodes[bx]
    mov di, dx
    call bar_ptr                ; BP = &si->bars[dx] (offset in DS)
    mov [ds:bp + B_NEW_BASE], eax
    call log_bar_move
    pop di
    pop bp
    pop si
    jmp .advance
.assign_bridge:
    cmp byte [ss:bp + F_APPLY], 1
    jne .advance
    mov edx, [ss:si + I_SIZE]
    push si
    call node_ptr               ; SI = &nodes[bx]
    mov [si + N_NEW_PBASE], eax
    lea edx, [eax + edx - 1]
    mov [si + N_NEW_PLIM], edx
    call log_bridge_move
    pop si
    push eax
    push cx
    push di
    mov dl, 1
    call layout_subtree
    pop di
    pop cx
    pop eax
.advance:
    add eax, [ss:si + I_SIZE]
    mov [ss:bp + F_CURSOR], eax
    inc di
    jmp .a_loop

.done:
    mov eax, [ss:bp + F_CURSOR]
    add eax, 0x000FFFFF
    and eax, 0xFFF00000
    pop di
    pop si
    pop cx
    pop bx
    add sp, FRAME_SIZE
    pop bp
    ret

; ============================================================================
; Hardware Programming Routines (only touches relocated bridges & BARs)
; ============================================================================
program_relocated:
    pushad
    ; Pass 1: disable I/O, Memory Space & Bus Master on all nodes being modified
    xor cx, cx
.dis_loop:
    cmp cx, [node_count]
    jae .wr_pass
    push cx
    mov bx, cx
    call node_ptr
    call node_needs_program
    test al, al
    jz .dis_next
    mov ch, [si + N_BUS]
    mov cl, [si + N_DEV]
    mov dh, [si + N_FN]
    mov dl, 0x04
    call make_bdf
    movzx ebx, word [si + N_CMD]
    and bx, 0xFFF8
    call pci_write32
.dis_next:
    pop cx
    inc cx
    jmp .dis_loop

    ; Pass 2: program relocated bridge windows and 64-bit BARs
.wr_pass:
    xor cx, cx
.loop:
    cmp cx, [node_count]
    jae .en_pass
    push cx
    mov bx, cx
    call node_ptr               ; SI = &nodes[bx]
    call node_needs_program
    test al, al
    jz .next_node
    mov ch, [si + N_BUS]
    mov cl, [si + N_DEV]
    mov dh, [si + N_FN]
    cmp byte [si + N_HDR], 1
    jne .bars
    mov edx, [si + N_NEW_PBASE]
    test edx, 0x000FFFFF
    jnz .br_align_err
    mov eax, [si + N_NEW_PLIM]
    cmp eax, edx
    jbe .bars
    mov ebx, edx
    shr ebx, 16
    and bx, 0xFFF0
    or  bx, 1
    shr eax, 16
    and ax, 0xFFF0
    or  ax, 1
    shl eax, 16
    mov ax, bx
    mov ebx, eax
    mov dl, 0x24
    call make_bdf
    call pci_write32
    xor ebx, ebx
    mov dl, 0x28
    call make_bdf
    call pci_write32
    mov dl, 0x2C
    call make_bdf
    call pci_write32
    jmp .bars
.br_align_err:
    push si
    mov si, msg_br_align
    call print_always
    pop si
.bars:
    xor di, di
.bloop:
    cmp di, MAX_BARS
    jae .next_node
    call bar_ptr
    cmp dword [ds:bp + B_NEW_BASE], 0
    je .bnext
    call program_single_bar
.bnext:
    inc di
    jmp .bloop
.next_node:
    pop cx
    inc cx
    jmp .loop

    ; Pass 3: restore original Command register on modified nodes & verify
.en_pass:
    xor cx, cx
.en_loop:
    cmp cx, [node_count]
    jae .done
    push cx
    mov bx, cx
    call node_ptr
    call node_needs_program
    test al, al
    jz .en_next
    mov ch, [si + N_BUS]
    mov cl, [si + N_DEV]
    mov dh, [si + N_FN]
    mov dl, 0x04
    call make_bdf
    movzx ebx, word [si + N_CMD]
    call pci_write32
    call make_bdf
    call pci_read32
    xor ax, [si + N_CMD]
    and ax, 0x0007
    jz .rb_bars
    push si
    mov si, msg_cmd_err
    call print_always
    pop si
.rb_bars:
    xor di, di
.rb_loop:
    cmp di, MAX_BARS
    jae .en_next
    call bar_ptr
    cmp dword [ds:bp + B_NEW_BASE], 0
    je .rb_next
    call log_bar_readback
.rb_next:
    inc di
    jmp .rb_loop
.en_next:
    pop cx
    inc cx
    jmp .en_loop
.done:
    popad
    ret

node_needs_program:
    xor al, al
    cmp byte [si + N_HDR], 1
    jne .chk_bars
    mov edx, [si + N_NEW_PLIM]
    cmp edx, [si + N_NEW_PBASE]
    jbe .chk_bars
    mov al, 1
    ret
.chk_bars:
    xor di, di
.cb:
    cmp di, MAX_BARS
    jae .done
    call bar_ptr
    cmp dword [ds:bp + B_NEW_BASE], 0
    je .cb_next
    mov al, 1
    ret
.cb_next:
    inc di
    jmp .cb
.done:
    ret

program_single_bar:
    pushad
    mov ch, [si + N_BUS]
    mov cl, [si + N_DEV]
    mov dh, [si + N_FN]
    mov dl, [ds:bp + B_REG]
    call make_bdf
    call pci_read32
    and eax, 0x0000000F
    or  eax, [ds:bp + B_NEW_BASE]
    mov ebx, eax
    call make_bdf
    call pci_write32
    mov [ds:bp + B_ORIG_LO], ebx ; keep cached low BAR in sync
    cmp byte [ds:bp + B_IS64], 1
    jne .done
    add dl, 4
    xor ebx, ebx
    call make_bdf
    call pci_write32
    mov dword [ds:bp + B_ORIG_HI], 0 ; keep cached high BAR in sync (<4GB)
.done:
    popad
    ret

; ============================================================================
; Free 32-bit MMIO Allocator
; ============================================================================
collect_existing_used:
    xor cx, cx
.loop:
    cmp cx, [node_count]
    jae .done
    mov bx, cx
    call node_ptr
    xor di, di
.bloop:
    cmp di, MAX_BARS
    jae .br
    call bar_ptr
    cmp byte [ds:bp + B_PRESENT], 1
    jne .bnext
    cmp dword [ds:bp + B_ORIG_HI], 0
    jne .bnext
    mov eax, [ds:bp + B_ORIG_LO]
    and eax, 0xFFFFFFF0
    test eax, eax
    jz .bnext
    mov edx, [ds:bp + B_SIZE]
    test edx, edx
    jz .bnext
    lea edx, [eax + edx - 1]
    call add_used_range
.bnext:
    inc di
    jmp .bloop
.br:
    cmp byte [si + N_HDR], 1
    jne .next
    push ax
    push bx
    push cx
    push dx
    mov ch, [si + N_BUS]
    mov cl, [si + N_DEV]
    mov dh, [si + N_FN]
    mov dl, 0x20
    call make_bdf
    call pci_read32
    mov ebx, eax
    and ax, 0xFFF0
    movzx eax, ax
    shl eax, 16
    shr ebx, 16
    and bx, 0xFFF0
    movzx edx, bx
    shl edx, 16
    or  edx, 0x000FFFFF
    cmp edx, eax
    jbe .skip_np
    call add_used_range
.skip_np:
    pop dx
    pop cx
    pop bx
    pop ax
    cmp dword [si + N_PBASE_HI], 0
    jne .next
    mov eax, [si + N_PBASE_LO]
    mov edx, [si + N_PLIM_LO]
    cmp edx, eax
    jbe .next
    call add_used_range
.next:
    inc cx
    jmp .loop
.done:
    ret

add_used_range:
    push bx
    mov bx, [used_count]
    cmp bx, MAX_RANGES
    jae .full
    shl bx, 3
    mov [used_ranges + bx + R_START], eax
    mov [used_ranges + bx + R_END], edx
    inc word [used_count]
.full:
    pop bx
    ret

sort_used:
    pushad
    mov cx, [used_count]
    cmp cx, 2
    jb .done
    xor si, si
.outer:
    mov di, si
    inc di
    cmp di, cx
    jae .done
.inner:
    cmp di, cx
    jae .next_o
    mov bx, si
    shl bx, 3
    mov bp, di
    shl bp, 3
    mov eax, [used_ranges + bx + R_START]
    cmp eax, [ds:used_ranges + bp + R_START]
    jbe .no_swp
    xchg eax, [ds:used_ranges + bp + R_START]
    mov [used_ranges + bx + R_START], eax
    mov eax, [used_ranges + bx + R_END]
    xchg eax, [ds:used_ranges + bp + R_END]
    mov [used_ranges + bx + R_END], eax
.no_swp:
    inc di
    jmp .inner
.next_o:
    inc si
    jmp .outer
.done:
    popad
    ret

find_free_mmio:
    ; Input:  ECX = size, EDX = power-of-2 alignment
    ; Output: CF=0 and EAX = aligned base, or CF=1 if none fits below MMIO_CEILING
    push ebx
    push esi
    push edi
    mov eax, [mmio_floor]
    dec edx
    add eax, edx
    jc .fail
    mov edi, edx
    not edi
    and eax, edi
    xor si, si
.loop:
    cmp si, [used_count]
    jae .check_top
    push di
    mov di, si
    shl di, 3
    lea ebx, [eax + ecx - 1]
    cmp ebx, eax
    jb .fail_pop
    cmp ebx, [used_ranges + di + R_START]
    jb .check_top_pop
    cmp eax, [used_ranges + di + R_END]
    ja .next_pop
    mov eax, [used_ranges + di + R_END]
    pop di
    cmp eax, 0xFFFFFFFF
    je .fail
    inc eax
    add eax, edx
    jc .fail
    and eax, edi
    xor si, si
    jmp .loop
.next_pop:
    pop di
    inc si
    jmp .loop
.check_top_pop:
    pop di
.check_top:
    lea ebx, [eax + ecx - 1]
    cmp ebx, eax
    jb .fail
    cmp ebx, MMIO_CEILING
    ja .fail
    clc
    jmp .ret
.fail_pop:
    pop di
.fail:
    stc
.ret:
    pop edi
    pop esi
    pop ebx
    ret

; ============================================================================
; Pointer & Hex VGA Logging Helpers
; ============================================================================
node_ptr:
    ; Input: BX = node index -> Output: SI = &nodes[bx] (preserves AX, DX)
    imul si, bx, NODE_SIZE
    add  si, nodes
    ret

bar_ptr:
    ; Input: SI = node ptr, DI = bar index -> Output: BP = &si->bars[di] (preserves AX, DX)
    imul bp, di, BAR_SIZE
    add  bp, si
    add  bp, N_BARS
    ret

log_target_bar:
    pushad
    push si
    mov si, msg_tgt
    call print_str
    pop si
    call print_bdf_id
    mov al, '['
    call putc
    mov al, [ds:bp + B_REG]
    call print_hex8
    mov al, ']'
    call putc
    mov al, ' '
    call putc
    mov eax, [ds:bp + B_ORIG_HI]
    call print_hex32
    mov eax, [ds:bp + B_ORIG_LO]
    and eax, 0xFFFFFFF0
    call print_hex32
    push si
    mov si, msg_sz
    call print_str
    pop si
    mov eax, [ds:bp + B_SIZE]
    call print_hex32
    call print_crlf
    popad
    ret

log_bridge_skip:
    pushad
    push si
    mov si, msg_skip
    call print_str
    pop si
    call print_bdf_id
    call print_crlf
    popad
    ret

log_bridge_move:
    pushad
    push si
    mov si, msg_brdg
    call print_str
    pop si
    call print_bdf_id
    mov al, ' '
    call putc
    mov eax, [si + N_NEW_PBASE]
    call print_hex32
    mov al, '-'
    call putc
    mov eax, [si + N_NEW_PLIM]
    call print_hex32
    call print_crlf
    popad
    ret

log_bar_move:
    pushad
    push si
    mov si, msg_bar
    call print_str
    pop si
    call print_bdf_id
    mov al, '['
    call putc
    mov al, [ds:bp + B_REG]
    call print_hex8
    mov al, ']'
    call putc
    mov al, ' '
    call putc
    mov eax, [ds:bp + B_ORIG_HI]
    call print_hex32
    mov eax, [ds:bp + B_ORIG_LO]
    and eax, 0xFFFFFFF0
    call print_hex32
    push si
    mov si, msg_arrow
    call print_str
    pop si
    mov eax, [ds:bp + B_NEW_BASE]
    call print_hex32
    call print_crlf
    popad
    ret

log_bar_readback:
    pushad
    push si
    mov si, msg_rb
    call print_str
    pop si
    call print_bdf_id
    mov al, '['
    call putc
    mov al, [ds:bp + B_REG]
    call print_hex8
    mov al, ']'
    call putc
    mov al, ' '
    call putc
    mov ch, [si + N_BUS]
    mov cl, [si + N_DEV]
    mov dh, [si + N_FN]
    mov dl, [ds:bp + B_REG]
    cmp byte [ds:bp + B_IS64], 1
    jne .rb_lo
    add dl, 4
    call make_bdf
    call pci_read32
    call print_hex32
    mov al, ':'
    call putc
    mov dl, [ds:bp + B_REG]
.rb_lo:
    call make_bdf
    call pci_read32
    call print_hex32
    call print_crlf
    popad
    ret

print_bdf_id:
    mov al, [si + N_BUS]
    call print_hex8
    mov al, ':'
    call putc
    mov al, [si + N_DEV]
    call print_hex8
    mov al, '.'
    call putc
    mov al, [si + N_FN]
    add al, '0'
    call putc
    mov al, ' '
    call putc
    mov ax, [si + N_VENDOR]
    call print_hex16
    mov al, ':'
    call putc
    mov ax, [si + N_DEVICE]
    call print_hex16
    ret

print_hex32:
    push eax
    shr eax, 16
    call print_hex16
    pop eax
    call print_hex16
    ret

print_hex16:
    push ax
    mov al, ah
    call print_hex8
    pop ax
    call print_hex8
    ret

print_hex8:
    push ax
    shr al, 4
    call .nib
    pop ax
    and al, 0x0F
.nib:
    cmp al, 10
    jb .dig
    add al, 'A' - 10
    jmp putc
.dig:
    add al, '0'
putc:
    cmp byte [cs:force_print], 1
    je .emit
    cmp byte [cs:quiet_mode], 0
    jne .skip
.emit:
    push ax
    push bx
    push bp
    mov ah, 0x0E
    mov bx, 0x0007
    int 0x10
    pop bp
    pop bx
    pop ax
.skip:
    ret

print_crlf:
    mov al, 13
    call putc
    mov al, 10
    jmp putc

print_str:
    push ax
.loop:
    lodsb
    test al, al
    jz .done
    call putc
    jmp .loop
.done:
    pop ax
    ret

print_always:
    mov byte [cs:force_print], 1
    call print_str
    mov byte [cs:force_print], 0
    ret

; ============================================================================
; Data & BSS
; ============================================================================
author_sig    db 'PCIBEL4.SYS - Author: Stavros957 (2026)', 0
msg_banner    db 'PCIBEL4.SYS [MSI MAG B460] by Stavros957 (2026): Relocating >4GB PCIe resources', 13, 10, 0
msg_tolud_raw db '  TOLUD raw = ', 0
msg_floor     db '  FLOOR     = ', 0
msg_tgt       db '  TGT   ', 0
msg_sz        db ' sz=', 0
msg_skip      db '  SKIP  ', 0
msg_brdg      db '  BRDG  ', 0
msg_bar       db '  BAR   ', 0
msg_rb        db '  RB    ', 0
msg_arrow     db ' -> ', 0
msg_nospace   db '  ERR: No free <4GB MMIO window', 13, 10, 0
msg_br_align  db '  ERR: Bridge pref window unaligned', 13, 10, 0
msg_cmd_err   db '  ERR: PCI Command reg mismatch', 13, 10, 0
msg_done      db 'PCIBEL4.SYS: Relocated count = 0x', 0
mmio_floor    dd MMIO_FLOOR_MIN
node_count    dw 0
used_count    dw 0
moved_count   dw 0
cur_parent    dw 0xFFFF
max_fn        db 1
tmp_maxbar    db 6
quiet_mode    db 0
force_print   db 0

section .bss align=2 follows=.text nobits
nodes         resb MAX_NODES * NODE_SIZE
used_ranges   resb MAX_RANGES * RANGE_SIZE
bus_visited   resb 32
