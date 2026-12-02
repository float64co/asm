; mandel.asm - interactive Mandelbrot explorer for the terminal
; fasm, Linux x86-64, no libc.
;
; Uses half-block characters (upper half block, fg = top pixel, bg = bottom
; pixel) with 256-colour ANSI, so every text cell shows two square-ish pixels.
; Maths is scalar SSE2 double precision.
;
; Keys: w a s d / arrows  pan        + / -  zoom in / out (re-centres on the
;                                          set's boundary each step)
;       i / k             iterations r      reset view
;       space             pause / resume auto-zoom
;       q / Ctrl-C        quit
;
; Deep zoom: the view centre is a 1280-bit fixed-point number (NL limbs).  Each
; frame one reference orbit is iterated at full precision from the centre, and
; every pixel is iterated as a small double-precision offset from that orbit
; (perturbation theory, with rebasing so no glitches).  Auto-zoom is on at
; start: every frame re-centres on the fractal's boundary and zooms in a bit;
; at ZMAX it starts over from the full view.

format ELF64 executable 3
entry start

SYS_READ    = 0
SYS_WRITE   = 1
SYS_IOCTL   = 16
SYS_EXIT    = 60
TCGETS      = 0x5401
TCSETS      = 0x5402
TIOCGWINSZ  = 0x5413

MAXCOLS     = 400
MAXROWS     = 200
ZMAX        = 2000
MAXIT       = 24000
NL          = 21                        ; bignum limbs: 1 integer + 20 fraction
FR          = 20

macro puts s, n {
    lea     rsi, [s]
    mov     ecx, n
    call    put_str
}

; 256-colour cube index from r,g,b in 0..5
macro rgb r, g, b {
    db 16 + 36*r + 6*g + b
}

segment readable executable

start:
    ; ---- raw mode -------------------------------------------------------
    mov     eax, SYS_IOCTL
    xor     edi, edi
    mov     esi, TCGETS
    lea     rdx, [term_orig]
    syscall

    lea     rsi, [term_orig]
    lea     rdi, [term_raw]
    mov     ecx, 64
    rep     movsb
    and     dword [term_raw+12], 0xFFFFFFF4     ; clear ISIG|ICANON|ECHO
    mov     byte [term_raw+22], 0               ; VTIME
    mov     byte [term_raw+23], 1               ; VMIN
    mov     eax, SYS_IOCTL
    xor     edi, edi
    mov     esi, TCSETS
    lea     rdx, [term_raw]
    syscall

    ldmxcsr [mxcsr]                     ; flush denormals: deep zoom gets tiny
    lea     r15, [outbuf]
    puts    s_enter, s_enter_n
    call    flush

    call    reset_view

; ---------------------------------------------------------------------------
main_loop:
    call    getsize
    call    render
    call    flush

    cmp     dword [auto], 0
    je      .block
    mov     eax, 7                      ; poll(stdin, 1, 30ms): paces the zoom
    lea     rdi, [pfd]
    mov     esi, 1
    mov     edx, 30
    syscall
    test    rax, rax
    jg      .block                      ; a key is waiting
    call    auto_step
    jmp     main_loop
.block:
    mov     eax, SYS_READ
    xor     edi, edi
    lea     rsi, [keybuf]
    mov     edx, 8
    syscall
    test    rax, rax
    jle     quit

    movzx   edx, byte [keybuf]
    cmp     eax, 3
    jne     .single
    cmp     dl, 27
    jne     .single
    cmp     byte [keybuf+1], '['
    jne     .single
    movzx   edx, byte [keybuf+2]
    cmp     dl, 'A'
    mov     al, 'w'
    je      .have
    cmp     dl, 'B'
    mov     al, 's'
    je      .have
    cmp     dl, 'C'
    mov     al, 'd'
    je      .have
    cmp     dl, 'D'
    mov     al, 'a'
    je      .have
    jmp     main_loop
.have:
    movzx   edx, al
.single:
    cmp     dl, 3
    je      quit
    or      dl, 0x20                    ; fold upper case
    cmp     dl, 'q'
    je      quit
    cmp     dl, 'r'
    jne     @f
    call    reset_view
    jmp     main_loop
@@:
    cmp     dl, ' '
    jne     @f
    xor     dword [auto], 1
    jmp     main_loop
@@:
    cmp     dl, 'w'
    je      key_up
    cmp     dl, 's'
    je      key_down
    cmp     dl, 'a'
    je      key_left
    cmp     dl, 'd'
    je      key_right
    cmp     dl, '+'
    je      key_zin
    cmp     dl, '='
    je      key_zin
    cmp     dl, '-'
    je      key_zout
    cmp     dl, 'i'
    je      key_iup
    cmp     dl, 'k'
    je      key_idown
    jmp     main_loop

macro pan bn, neg {
    movsd   xmm0, [step]
    mulsd   xmm0, [c_pan]
    if neg
    xorpd   xmm1, xmm1
    subsd   xmm1, xmm0
    movapd  xmm0, xmm1
    end if
    lea     rdi, [bn]
    call    bn_add_dbl
    jmp     main_loop
}
key_up:    pan bn_cy, 1
key_down:  pan bn_cy, 0
key_left:  pan bn_cx, 1
key_right: pan bn_cx, 0
key_zin:
    cmp     dword [zlev], ZMAX
    jae     main_loop
    call    recentre
    inc     dword [zlev]
    movsd   xmm0, [step]
    mulsd   xmm0, [c_zoom]
    movsd   [step], xmm0
    jmp     main_loop
key_zout:
    cmp     dword [zlev], 0
    je      main_loop
    call    recentre
    dec     dword [zlev]
    movsd   xmm0, [step]
    divsd   xmm0, [c_zoom]
    movsd   [step], xmm0
    jmp     main_loop
key_iup:
    cmp     dword [iterbase], 4000
    jae     main_loop
    add     dword [iterbase], 32
    jmp     main_loop
key_idown:
    cmp     dword [iterbase], 32
    jbe     main_loop
    sub     dword [iterbase], 32
    jmp     main_loop

; auto_step: one frame of auto-zoom.  Re-centre on the edge, then shrink the
; step by 0.75^(1/3) (three frames per zoom level).  At ZMAX, start over.
auto_step:
    call    recentre
    movsd   xmm0, [step]
    mulsd   xmm0, [c_auto]
    movsd   [step], xmm0
    inc     dword [zsub]
    cmp     dword [zsub], 3
    jb      .r
    mov     dword [zsub], 0
    inc     dword [zlev]
    cmp     dword [zlev], ZMAX
    jb      .r
    call    reset_view
.r: ret

quit:
    mov     eax, SYS_IOCTL
    xor     edi, edi
    mov     esi, TCSETS
    lea     rdx, [term_orig]
    syscall
    lea     r15, [outbuf]
    puts    s_leave, s_leave_n
    call    flush
    mov     eax, SYS_EXIT
    xor     edi, edi
    syscall

; ---------------------------------------------------------------------------
; recentre: move the view centre onto the "edge" of the fractal.
; Uses the per-pixel iteration counts saved by the last render.  Each pixel is
; scored by how sharply the counts change around it (interior/exterior jumps,
; spirals, bands).  Among pixels scoring >= 3/4 of the best, the one nearest
; the screen centre becomes the new centre, so the view glides along the
; boundary instead of leaping around.  Does nothing if the view is flat.
; The centre is moved by adding a double offset to the bignum centre.
; clobbers rax-rdx, rsi, rdi, rbp, r8-r15, xmm0-1
CAP = 32

recentre:
    mov     ebp, [cols]
    shl     ebp, 2                      ; row stride in bytes
    mov     r15, rbp
    neg     r15                         ; -stride
    mov     r12d, [cols]
    shr     r12d, 1                     ; centre px
    mov     r13d, [trows]               ; centre py
    mov     r8d, -1                     ; pass 1: nothing qualifies, find max
    call    scan
    test    r9d, r9d
    jz      .none
    lea     eax, [r9*3]
    shr     eax, 2
    mov     r8d, eax                    ; pass 2: threshold = 3/4 max
    call    scan
    cvtsi2sd xmm0, r10d
    subsd   xmm0, [halfcols]
    mulsd   xmm0, [step]
    movsd   [tmpx], xmm0
    cvtsi2sd xmm0, r11d
    cvtsi2sd xmm1, dword [trows]
    subsd   xmm0, xmm1
    mulsd   xmm0, [step]
    lea     rdi, [bn_cy]
    call    bn_add_dbl
    movsd   xmm0, [tmpx]
    lea     rdi, [bn_cx]
    call    bn_add_dbl
.none:
    ret

; scan: r8d = threshold.  Returns r9d = max score, r10d/r11d = px/py of the
; qualifying pixel nearest the centre (r12d, r13d).
scan:
    mov     dword [bestd], 0x7FFFFFFF
    xor     r9d, r9d
    lea     rsi, [iterbuf]
    add     rsi, rbp
    add     rsi, 4                      ; pixel (1,1)
    mov     ecx, 1                      ; py
.y: lea     eax, [ecx+1]
    mov     edx, [trows]
    add     edx, edx
    cmp     eax, edx
    jae     .ret
    mov     edx, 1                      ; px
.x: lea     eax, [edx+1]
    cmp     eax, [cols]
    jae     .ny
    call    rugged
    cmp     eax, r9d
    jbe     @f
    mov     r9d, eax
@@: cmp     eax, r8d
    jb      .nx
    mov     eax, edx
    sub     eax, r12d
    imul    eax, eax
    mov     edi, ecx
    sub     edi, r13d
    imul    edi, edi
    add     eax, edi
    cmp     eax, [bestd]
    jae     .nx
    mov     [bestd], eax
    mov     r10d, edx
    mov     r11d, ecx
.nx:
    add     rsi, 4
    inc     edx
    jmp     .x
.ny:
    add     rsi, 8
    inc     ecx
    jmp     .y
.ret:
    ret

; rugged: rsi -> iterbuf entry (not on the edge), rbp = stride, r15 = -stride
; -> eax = sum over 4 neighbours of min(|v - neighbour|, CAP).
; clobbers ebx, edi, r14d
macro nbr addr {
    mov     edi, addr
    sub     edi, ebx
    mov     r14d, edi
    neg     edi
    cmovs   edi, r14d                   ; |v - n|
    cmp     edi, CAP
    jbe     @f
    mov     edi, CAP
@@: add     eax, edi
}
rugged:
    mov     ebx, [rsi]
    xor     eax, eax
    nbr     [rsi-4]
    nbr     [rsi+4]
    nbr     [rsi+rbp]
    nbr     [rsi+r15]
    ret

; ---------------------------------------------------------------------------
; reset_view: centre on the whole set, fit to the current terminal size
reset_view:
    call    getsize
    movsd   xmm0, [c_3_5]
    cvtsi2sd xmm2, dword [cols]
    divsd   xmm0, xmm2                  ; 3.5 / cols
    mov     eax, [trows]
    add     eax, eax
    cvtsi2sd xmm2, eax
    movsd   xmm1, [c_2_6]
    divsd   xmm1, xmm2                  ; 2.6 / pixel rows
    maxsd   xmm0, xmm1
    movsd   [step], xmm0
    lea     rdi, [bn_cx]
    xor     eax, eax
    mov     ecx, 2*NL
    rep     stosq
    movsd   xmm0, [c_m0_5]
    lea     rdi, [bn_cx]
    call    bn_add_dbl
    mov     dword [zsub], 0
    mov     dword [zlev], 0
    mov     dword [iterbase], 96
    ret

; getsize: fills [cols] (<= MAXCOLS) and [trows] = text rows - 1 (status line)
getsize:
    mov     eax, SYS_IOCTL
    mov     edi, 1
    mov     esi, TIOCGWINSZ
    lea     rdx, [winsz]
    syscall
    movzx   eax, word [winsz]           ; rows
    movzx   ecx, word [winsz+2]         ; cols
    test    eax, eax
    jnz     @f
    mov     eax, 24
@@: test    ecx, ecx
    jnz     @f
    mov     ecx, 80
@@: cmp     ecx, MAXCOLS
    jbe     @f
    mov     ecx, MAXCOLS
@@: cmp     eax, MAXROWS
    jbe     @f
    mov     eax, MAXROWS
@@: mov     [cols], ecx
    dec     eax
    jnz     @f
    mov     eax, 1
@@: mov     [trows], eax
    ret

; flush: write outbuf .. r15 to stdout
flush:
    lea     rsi, [outbuf]
    mov     rdx, r15
    sub     rdx, rsi
.w: test    rdx, rdx
    jle     .d
    mov     eax, SYS_WRITE
    mov     edi, 1
    syscall
    test    rax, rax
    jle     .d
    add     rsi, rax
    sub     rdx, rax
    jmp     .w
.d: lea     r15, [outbuf]
    ret

; ---------------------------------------------------------------------------
; fixed-point bignums (see data section).  All clobber rax, rcx, rsi, rdi, plus
; whatever is noted.

; bn_add / bn_sub: rdi = rsi +/- rdx (any may alias)
bn_add:
    repeat NL
        mov     rax, [rsi+(%-1)*8]
        if % = 1
            add     rax, [rdx+(%-1)*8]
        else
            adc     rax, [rdx+(%-1)*8]
        end if
        mov     [rdi+(%-1)*8], rax
    end repeat
    ret
bn_sub:
    repeat NL
        mov     rax, [rsi+(%-1)*8]
        if % = 1
            sub     rax, [rdx+(%-1)*8]
        else
            sbb     rax, [rdx+(%-1)*8]
        end if
        mov     [rdi+(%-1)*8], rax
    end repeat
    ret

; bn_negate: rdi = -rsi (may alias)
bn_negate:
    mov     ecx, NL
    clc
.l: mov     eax, 0                      ; mov leaves CF alone
    sbb     rax, [rsi]
    mov     [rdi], rax
    lea     rsi, [rsi+8]
    lea     rdi, [rdi+8]
    dec     ecx
    jnz     .l
    ret

; bn_abs: rdi = |rsi|  -> eax = 1 if it was negative
bn_abs:
    cmp     qword [rsi+(NL-1)*8], 0
    jl      .n
    mov     ecx, NL
    rep     movsq
    xor     eax, eax
    ret
.n: call    bn_negate
    mov     eax, 1
    ret

; bn_mul: rdi = rsi * rdx, truncated.  Sign-magnitude schoolbook multiply.
; clobbers rdx, r8-r11
bn_mul:
    push    rbx
    mov     r11, rdi
    mov     r10, rdx
    lea     rdi, [bn_ta]
    call    bn_abs
    push    rax
    mov     rsi, r10
    lea     rdi, [bn_tb]
    call    bn_abs
    pop     rdx
    xor     edx, eax
    mov     r10d, edx                   ; result sign
    lea     rdi, [bn_prod]
    xor     eax, eax
    mov     ecx, 2*NL
    rep     stosq
    xor     ebx, ebx
.i: mov     r8, [bn_ta+rbx*8]
    xor     r9d, r9d
    xor     ecx, ecx
.j: mov     rax, [bn_tb+rcx*8]
    mul     r8
    lea     rsi, [rbx+rcx]
    add     rax, [bn_prod+rsi*8]
    adc     rdx, 0
    add     rax, r9
    adc     rdx, 0
    mov     [bn_prod+rsi*8], rax
    mov     r9, rdx
    inc     ecx
    cmp     ecx, NL
    jb      .j
    mov     [bn_prod+rbx*8+NL*8], r9
    inc     ebx
    cmp     ebx, NL
    jb      .i
    lea     rsi, [bn_prod+FR*8]         ; drop FR fraction limbs
    mov     rdi, r11
    mov     ecx, NL
    rep     movsq
    test    r10d, r10d
    jz      .d
    mov     rsi, r11
    mov     rdi, r11
    call    bn_negate
.d: pop     rbx
    ret

; bn_add_dbl: bignum at rdi += double in xmm0.  Bits below the bignum's
; precision are dropped.  clobbers rax, rcx, rdx, rsi, rdi, r8-r10
bn_add_dbl:
    mov     r10, rdi
    movq    rax, xmm0
    mov     r8, rax
    shr     r8, 63                      ; sign
    mov     rcx, rax
    shr     rcx, 52
    and     ecx, 0x7FF                  ; biased exponent
    jz      .ret                        ; zero / denormal
    mov     rdx, 0x000FFFFFFFFFFFFF
    and     rax, rdx
    inc     rdx
    or      rax, rdx                    ; 53-bit mantissa
    add     ecx, 64*FR - 1075           ; bit position of its lsb in the bignum
    jns     .pos
    neg     ecx
    cmp     ecx, 64
    jae     .ret
    shr     rax, cl
    xor     ecx, ecx
.pos:
    cmp     ecx, 64*FR
    jae     .ret
    mov     r9d, ecx
    lea     rdi, [bn_tadd]
    push    rax
    xor     eax, eax
    mov     ecx, NL
    rep     stosq
    pop     rax
    mov     ecx, r9d
    shr     r9d, 6
    and     ecx, 63
    xor     edx, edx
    shld    rdx, rax, cl
    shl     rax, cl
    mov     [bn_tadd+r9*8], rax
    mov     [bn_tadd+r9*8+8], rdx
    mov     rdi, r10
    mov     rsi, r10
    lea     rdx, [bn_tadd]
    test    r8d, r8d
    jnz     bn_sub
    jmp     bn_add
.ret:
    ret

; bn_to_double: rsi = bignum -> xmm0 (full exponent range of normal doubles)
; clobbers rax, rcx, rdx, rsi, rdi, r8, r9, xmm1
bn_to_double:
    lea     rdi, [bn_ta]
    call    bn_abs
    mov     r8d, eax                    ; sign
    mov     ecx, NL-1
.f: mov     rax, [bn_ta+rcx*8]
    test    rax, rax
    jnz     .found
    dec     ecx
    jns     .f
    xorpd   xmm0, xmm0
    ret
.found:
    xor     edx, edx
    test    ecx, ecx
    jz      @f
    mov     rdx, [bn_ta+rcx*8-8]
@@: mov     esi, ecx
    shl     esi, 6
    bsr     rcx, rax                    ; top bit index
    add     esi, ecx
    sub     esi, 64*FR + 63 - 11        ; exponent of the 53-bit mantissa lsb
    neg     ecx
    add     ecx, 63
    shld    rax, rdx, cl                ; top bit to bit 63
    shr     rax, 11
    cvtsi2sd xmm0, rax
    cmp     esi, -1100
    jl      .zero
    mov     ecx, esi
    sar     ecx, 1
    mov     edx, esi
    sub     edx, ecx
    add     ecx, 1023
    shl     rcx, 52
    movq    xmm1, rcx
    mulsd   xmm0, xmm1                  ; * 2^(e/2)
    add     edx, 1023
    shl     rdx, 52
    movq    xmm1, rdx
    mulsd   xmm0, xmm1                  ; * 2^(e - e/2)
    test    r8d, r8d
    jz      .r
    movq    rax, xmm0
    btc     rax, 63
    movq    xmm0, rax
.r: ret
.zero:
    xorpd   xmm0, xmm0
    ret

; compute_ref: iterate z -> z^2 + c from z = 0 at c = (bn_cx, bn_cy) in full
; precision, storing each Z_n as doubles in zref until it escapes or maxit.
; Sets [refmax] = index of the last stored Z.
compute_ref:
    push    rbx
    push    rbp
    push    r12
    push    r13
    push    r14
    push    r15
    lea     rdi, [bn_zr]
    xor     eax, eax
    mov     ecx, 2*NL
    rep     stosq
    lea     r12, [zref]
    xor     r13d, r13d
.it:
    lea     rsi, [bn_zr]
    call    bn_to_double
    movsd   [r12], xmm0
    movapd  xmm10, xmm0
    lea     rsi, [bn_zi]
    call    bn_to_double
    movsd   [r12+8], xmm0
    movapd  xmm11, xmm0
    add     r12, 16
    mulsd   xmm10, xmm10
    mulsd   xmm11, xmm11
    addsd   xmm10, xmm11
    ucomisd xmm10, [c_4]
    ja      .done
    cmp     r13d, [maxit]
    jae     .done
    lea     rdi, [bn_t1]
    lea     rsi, [bn_zr]
    mov     rdx, rsi
    call    bn_mul
    lea     rdi, [bn_t2]
    lea     rsi, [bn_zi]
    mov     rdx, rsi
    call    bn_mul
    lea     rdi, [bn_t3]
    lea     rsi, [bn_zr]
    lea     rdx, [bn_zi]
    call    bn_mul
    lea     rdi, [bn_zr]                ; zr = t1 - t2 + cx
    lea     rsi, [bn_t1]
    lea     rdx, [bn_t2]
    call    bn_sub
    lea     rdi, [bn_zr]
    lea     rsi, [bn_zr]
    lea     rdx, [bn_cx]
    call    bn_add
    lea     rdi, [bn_zi]                ; zi = 2 t3 + cy
    lea     rsi, [bn_t3]
    lea     rdx, [bn_t3]
    call    bn_add
    lea     rdi, [bn_zi]
    lea     rsi, [bn_zi]
    lea     rdx, [bn_cy]
    call    bn_add
    inc     r13d
    jmp     .it
.done:
    mov     [refmax], r13d
    pop     r15
    pop     r14
    pop     r13
    pop     r12
    pop     rbp
    pop     rbx
    ret

; ---------------------------------------------------------------------------
; output helpers; r15 is the output pointer
; put_str: append rcx bytes from rsi.  clobbers rsi, rdi, rcx
put_str:
    mov     rdi, r15
    rep     movsb
    mov     r15, rdi
    ret

; put_num: append eax in decimal.  clobbers rax, rcx, rdx, r8
put_num:
    mov     r8d, 10
    xor     ecx, ecx
.d: xor     edx, edx
    div     r8d
    push    rdx
    inc     ecx
    test    eax, eax
    jnz     .d
.w: pop     rax
    add     al, '0'
    mov     [r15], al
    inc     r15
    dec     ecx
    jnz     .w
    ret

; put_fixed: append xmm0 as [-]I.FFFFFFFFFFFF (12 decimals).
; clobbers rax, rcx, rdx, r8, r9, xmm0
put_fixed:
    movq    rax, xmm0
    bt      rax, 63
    jnc     @f
    btr     rax, 63
    movq    xmm0, rax
    mov     byte [r15], '-'
    inc     r15
@@: mulsd   xmm0, [c_1e12]
    cvtsd2si rax, xmm0
    xor     edx, edx
    mov     r8, 1000000000000
    div     r8
    mov     r9, rdx                     ; fraction
    call    put_num                     ; integer part (eax)
    mov     byte [r15], '.'
    inc     r15
    mov     rax, r9
    mov     r8d, 10
    mov     ecx, 12
.p: xor     edx, edx
    div     r8
    push    rdx
    dec     ecx
    jnz     .p
    mov     ecx, 12
.w: pop     rax
    add     al, '0'
    mov     [r15], al
    inc     r15
    dec     ecx
    jnz     .w
    ret

; ---------------------------------------------------------------------------
; mandel: xmm0 = dcr, xmm1 = dci (pixel offset from the centre, doubles)
;   -> eax = iterations (== [maxit] if inside).  Uses the reference orbit in
; zref (Z_0 .. Z_refmax).  Iterates the offset dz = z - Z_n:
;     dz' = dz * (2 Z_n + dz) + dc
; and rebases (dz := full z, n := 0) when the full z gets smaller than dz, or
; the reference orbit runs out.  Preserves xmm0, xmm1.
; clobbers ecx, edx, rsi, r8, r9, xmm2-xmm9
mandel:
    xorpd   xmm2, xmm2                  ; dzr
    xorpd   xmm3, xmm3                  ; dzi
    lea     rsi, [zref]
    xor     r8d, r8d                    ; n
    mov     r9d, [refmax]
    xor     ecx, ecx
    mov     edx, [maxit]
.l: movsd   xmm4, [rsi]                 ; Z_n
    movsd   xmm5, [rsi+8]
    movapd  xmm6, xmm4
    addsd   xmm6, xmm6
    addsd   xmm6, xmm2                  ; Wr = 2 Zr + dzr
    movapd  xmm7, xmm5
    addsd   xmm7, xmm7
    addsd   xmm7, xmm3                  ; Wi
    movapd  xmm8, xmm2
    mulsd   xmm8, xmm6
    movapd  xmm9, xmm3
    mulsd   xmm9, xmm7
    subsd   xmm8, xmm9
    addsd   xmm8, xmm0                  ; new dzr
    mulsd   xmm2, xmm7
    mulsd   xmm3, xmm6
    addsd   xmm2, xmm3
    addsd   xmm2, xmm1                  ; new dzi (in xmm2 for now)
    movapd  xmm3, xmm2
    movapd  xmm2, xmm8
    add     rsi, 16
    inc     r8d
    inc     ecx
    movsd   xmm4, [rsi]                 ; Z_{n+1} + dz = full z
    movsd   xmm5, [rsi+8]
    addsd   xmm4, xmm2
    addsd   xmm5, xmm3
    movapd  xmm6, xmm4
    mulsd   xmm6, xmm6
    movapd  xmm7, xmm5
    mulsd   xmm7, xmm7
    addsd   xmm6, xmm7                  ; |z|^2
    ucomisd xmm6, [c_4]
    ja      .esc
    cmp     r8d, r9d
    jae     .rebase
    movapd  xmm8, xmm2
    mulsd   xmm8, xmm8
    movapd  xmm9, xmm3
    mulsd   xmm9, xmm9
    addsd   xmm8, xmm9                  ; |dz|^2
    ucomisd xmm8, xmm6
    jbe     .next
.rebase:
    movapd  xmm2, xmm4
    movapd  xmm3, xmm5
    lea     rsi, [zref]
    xor     r8d, r8d
.next:
    cmp     ecx, edx
    jb      .l
    mov     eax, ecx
    ret
.esc:
    lea     eax, [rcx-1]
    ret

; colour: eax = iterations -> eax = 256-colour index.  clobbers ecx, edx
colour:
    cmp     eax, [maxit]
    jae     .in
    xor     edx, edx
    mov     ecx, PALN
    div     ecx
    movzx   eax, byte [pal+rdx]
    ret
.in:
    mov     eax, 16
    ret

; ---------------------------------------------------------------------------
; render: draw a full frame into outbuf (r15 left at end)
render:
    lea     r15, [outbuf]
    puts    s_home, s_home_n

    mov     eax, [zlev]
    imul    eax, eax, 10
    add     eax, [iterbase]
    mov     [maxit], eax

    cmp     eax, MAXIT
    jbe     @f
    mov     eax, MAXIT
    mov     [maxit], eax
@@:
    ; pixel offsets from the centre: dx = (px - cols/2)*step,
    ; dy = (pixel row - trows)*step
    cvtsi2sd xmm0, dword [cols]
    mulsd   xmm0, [c_half]
    movsd   [halfcols], xmm0
    call    compute_ref

    mov     dword [prevt], -1
    mov     dword [prevb], -1
    xor     r12d, r12d                  ; text row
.row:
    cmp     r12d, [trows]
    jae     .status
    lea     eax, [r12*2]
    sub     eax, [trows]
    cvtsi2sd xmm0, eax
    mulsd   xmm0, [step]
    movsd   [citop], xmm0
    addsd   xmm0, [step]
    movsd   [cibot], xmm0
    xor     r13d, r13d                  ; column
.col:
    cmp     r13d, [cols]
    jae     .endrow
    cvtsi2sd xmm0, r13d
    subsd   xmm0, [halfcols]
    mulsd   xmm0, [step]
    movsd   [curcr], xmm0
    movsd   xmm1, [citop]
    call    mandel
    mov     edi, eax
    mov     eax, [cols]
    lea     esi, [r12*2]
    imul    esi, eax
    add     esi, r13d
    mov     [iterbuf+rsi*4], edi        ; remember count for recentre
    mov     eax, edi
    call    colour
    mov     r14d, eax                   ; top colour
    movsd   xmm0, [curcr]
    movsd   xmm1, [cibot]
    call    mandel
    mov     edi, eax
    mov     eax, [cols]
    lea     esi, [r12*2+1]
    imul    esi, eax
    add     esi, r13d
    mov     [iterbuf+rsi*4], edi
    mov     eax, edi
    call    colour
    mov     ebx, eax                    ; bottom colour

    cmp     r14d, [prevt]
    jne     .emit
    cmp     ebx, [prevb]
    je      .block
.emit:
    mov     [prevt], r14d
    mov     [prevb], ebx
    puts    s_fg, s_fg_n
    mov     eax, r14d
    call    put_num
    puts    s_bg, s_bg_n
    mov     eax, ebx
    call    put_num
    puts    s_m, 1
.block:
    puts    s_block, 3
    inc     r13d
    jmp     .col
.endrow:
    puts    s_eol, s_eol_n
    mov     dword [prevt], -1
    mov     dword [prevb], -1
    inc     r12d
    jmp     .row

.status:
    puts    s_st1, s_st1_n
    lea     rsi, [bn_cx]
    call    bn_to_double
    call    put_fixed
    puts    s_st2, s_st2_n
    lea     rsi, [bn_cy]
    call    bn_to_double
    call    put_fixed
    puts    s_st3, s_st3_n
    mov     eax, [zlev]
    call    put_num
    puts    s_st4, s_st4_n
    mov     eax, [maxit]
    call    put_num
    puts    s_st5, s_st5_n
    ret

; ---------------------------------------------------------------------------
segment readable writeable

s_enter:  db 27,'[?1049h',27,'[?25l',27,'[?7l',27,'[2J'
s_enter_n = $ - s_enter
s_leave:  db 27,'[0m',27,'[?7h',27,'[?25h',27,'[?1049l'
s_leave_n = $ - s_leave
s_home:   db 27,'[H'
s_home_n = $ - s_home
s_fg:     db 27,'[38;5;'
s_fg_n = $ - s_fg
s_bg:     db ';48;5;'
s_bg_n = $ - s_bg
s_m:      db 'm'
s_block:  db 0xE2,0x96,0x80                 ; U+2580 upper half block
s_eol:    db 27,'[0m',13,10
s_eol_n = $ - s_eol
s_st1:    db 27,'[0m',27,'[7m',' re '
s_st1_n = $ - s_st1
s_st2:    db '  im '
s_st2_n = $ - s_st2
s_st3:    db '  zoom '
s_st3_n = $ - s_st3
s_st4:    db '  iter '
s_st4_n = $ - s_st4
s_st5:    db '  | wasd move  +/- zoom  space auto  i/k iter  r reset  q quit ',27,'[K',27,'[0m'
s_st5_n = $ - s_st5

; blue -> cyan -> green -> yellow -> red -> magenta -> blue
pal:
    rgb 0,0,1
    rgb 0,0,2
    rgb 0,0,3
    rgb 0,0,4
    rgb 0,0,5
    rgb 0,1,5
    rgb 0,2,5
    rgb 0,3,5
    rgb 0,4,5
    rgb 0,5,5
    rgb 0,5,4
    rgb 0,5,3
    rgb 0,5,2
    rgb 0,5,1
    rgb 0,5,0
    rgb 1,5,0
    rgb 2,5,0
    rgb 3,5,0
    rgb 4,5,0
    rgb 5,5,0
    rgb 5,4,0
    rgb 5,3,0
    rgb 5,2,0
    rgb 5,1,0
    rgb 5,0,0
    rgb 5,0,1
    rgb 5,0,2
    rgb 5,0,3
    rgb 5,0,4
    rgb 5,0,5
    rgb 4,0,5
    rgb 3,0,5
    rgb 2,0,5
    rgb 1,0,5
PALN = $ - pal

align 8
c_4:      dq 4.0
c_half:   dq 0.5
c_pan:    dq 6.0
c_zoom:   dq 0.75
c_3_5:    dq 3.5
c_2_6:    dq 2.6
c_m0_5:   dq -0.5
c_1e12:   dq 1.0e12
c_auto:   dq 0.9085603              ; 0.75^(1/3)

step:     dq 0.04
halfcols: dq 0.0
tmpx:     dq 0.0
citop:    dq 0.0
cibot:    dq 0.0
curcr:    dq 0.0

mxcsr:    dd 0x9FC0                 ; default | FTZ | DAZ
pfd:      dd 0                      ; struct pollfd for stdin
          dw 1, 0
auto:     dd 1
zsub:     dd 0
refmax:   dd 0
zlev:     dd 0
iterbase: dd 96
maxit:    dd 96
cols:     dd 80
trows:    dd 23
prevt:    dd -1
prevb:    dd -1
bestd:    dd 0

winsz:    rw 4
keybuf:   rb 16
term_orig: rb 64
term_raw:  rb 64
; bignums: NL qwords each, little endian, value = sum limb[i] * 2^(64*(i-FR)),
; top limb is the signed integer part.
bn_cx:    rq NL                     ; view centre (kept adjacent: bn_cx, bn_cy)
bn_cy:    rq NL
bn_zr:    rq NL                     ; reference orbit (adjacent: zr, zi)
bn_zi:    rq NL
bn_t1:    rq NL
bn_t2:    rq NL
bn_t3:    rq NL
bn_ta:    rq NL
bn_tb:    rq NL
bn_tadd:  rq NL
bn_prod:  rq 2*NL
zref:     rq 2*(MAXIT+2)            ; Z_n as (re, im) doubles
iterbuf:  rd MAXCOLS*MAXROWS*2
outbuf:   rb 2200000
