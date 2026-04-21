#!/bin/bash
set -e

SUPDRV="/usr/share/virtualbox/src/vboxhost/vboxdrv/linux/SUPDrv-linux.c"
MEMOBJ="/usr/share/virtualbox/src/vboxhost/vboxdrv/r0drv/linux/memobj-r0drv-linux.c"

echo "[1/3] Usuwam MODULE_IMPORT_NS z SUPDrv-linux.c..."
sed -i '/MODULE_IMPORT_NS("module:kvm,kvm-amd,kvm-intel");/d' "$SUPDRV"

echo "[2/3] Patchuję supdrvOSChangeCR4 w SUPDrv-linux.c..."
python3 - "$SUPDRV" <<'PYEOF'
import sys, re

path = sys.argv[1]
with open(path, 'r') as f:
    src = f.read()

old = '''# if RTLNX_VER_MIN(5,8,0)
    unsigned long fSavedFlags;
    local_irq_save(fSavedFlags);
    RTCCUINTREG const uOld = cr4_read_shadow();
    cr4_update_irqsoff(fOrMask, ~fAndMask); /* Same as this function, only it is not returning the old value. */
    AssertMsg(cr4_read_shadow() == ((uOld & fAndMask) | fOrMask),
              ("fOrMask=%#RTreg fAndMask=%#RTreg uOld=%#RTreg; new cr4=%#llx\\n", fOrMask, fAndMask, uOld, cr4_read_shadow()));
    local_irq_restore(fSavedFlags);
# else'''

new = '''# if RTLNX_VER_MIN(6,19,0)
    /* kernel 6.19 restricted cr4_read_shadow/cr4_update_irqsoff to KVM namespace */
    unsigned long fSavedFlags;
    local_irq_save(fSavedFlags);
    RTCCUINTREG const uOld = ASMGetCR4();
    RTCCUINTREG const uNew = (uOld & fAndMask) | fOrMask;
    if (uNew != uOld)
        ASMSetCR4(uNew);
    local_irq_restore(fSavedFlags);
# elif RTLNX_VER_MIN(5,8,0)
    unsigned long fSavedFlags;
    local_irq_save(fSavedFlags);
    RTCCUINTREG const uOld = cr4_read_shadow();
    cr4_update_irqsoff(fOrMask, ~fAndMask); /* Same as this function, only it is not returning the old value. */
    AssertMsg(cr4_read_shadow() == ((uOld & fAndMask) | fOrMask),
              ("fOrMask=%#RTreg fAndMask=%#RTreg uOld=%#RTreg; new cr4=%#llx\\n", fOrMask, fAndMask, uOld, cr4_read_shadow()));
    local_irq_restore(fSavedFlags);
# else'''

if old in src:
    src = src.replace(old, new, 1)
    with open(path, 'w') as f:
        f.write(src)
    print("  OK: supdrvOSChangeCR4 spatchowany")
else:
    print("  BLAD: nie znaleziono fragmentu do zastąpienia w SUPDrv-linux.c")
    sys.exit(1)
PYEOF

echo "[3/3] Patchuję __flush_tlb_all w memobj-r0drv-linux.c..."
python3 - "$MEMOBJ" <<'PYEOF'
import sys

path = sys.argv[1]
with open(path, 'r') as f:
    src = f.read()

# Patch both occurrences of __flush_tlb_all()
# Replace standalone __flush_tlb_all() calls with inline CR3 reload
flush_asm = '__asm__ volatile("mov %%cr3,%%rax; mov %%rax,%%cr3":::\"rax\",\"memory\") /* flush_tlb_all */'

old1 = '''        preempt_disable();
        __flush_tlb_all();
        preempt_enable();
        return VINF_SUCCESS;
    }

# elif defined(IPRT_USE_APPLY_TO_PAGE_RANGE_FOR_EXEC)'''

new1 = '''        preempt_disable();
        __asm__ volatile("mov %%cr3,%%rax; mov %%rax,%%cr3":::"rax","memory"); /* flush_tlb_all */
        preempt_enable();
        return VINF_SUCCESS;
    }

# elif defined(IPRT_USE_APPLY_TO_PAGE_RANGE_FOR_EXEC)'''

old2 = '''#  if defined(RT_ARCH_AMD64) || defined(RT_ARCH_X86) /* flush_tlb_kernel_range is not exported, but __flush_tlb_all is. */
        preempt_disable();
        __flush_tlb_all();
        preempt_enable();'''

new2 = '''#  if defined(RT_ARCH_AMD64) || defined(RT_ARCH_X86) /* flush_tlb_kernel_range is not exported, but __flush_tlb_all is. */
        preempt_disable();
        __asm__ volatile("mov %%cr3,%%rax; mov %%rax,%%cr3":::"rax","memory"); /* flush_tlb_all */
        preempt_enable();'''

count = 0
if old1 in src:
    src = src.replace(old1, new1, 1)
    count += 1
if old2 in src:
    src = src.replace(old2, new2, 1)
    count += 1

if count == 2:
    with open(path, 'w') as f:
        f.write(src)
    print(f"  OK: {count} wystąpienia __flush_tlb_all spatchowane")
else:
    print(f"  BLAD: znaleziono tylko {count}/2 fragmentów do zastąpienia w memobj-r0drv-linux.c")
    sys.exit(1)
PYEOF

echo ""
echo "Patch zakończony. Uruchamiam vboxconfig..."
/sbin/vboxconfig
echo ""
echo "Status:"
systemctl is-active vboxdrv && echo "vboxdrv: DZIAŁA" || echo "vboxdrv: BLAD"
lsmod | grep vbox
