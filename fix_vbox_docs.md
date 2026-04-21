# fix_vbox.sh — Dokumentacja

## Cel

Skrypt naprawia kompilację modułu jądra VirtualBox (`vboxdrv`) na systemach
z jądrem Linux **6.19+** (np. Fedora 43). VirtualBox 7.2.6 korzysta z trzech
funkcji jądra, które w wersji 6.19 zostały przeniesione do przestrzeni nazw
zarezerwowanej wyłącznie dla modułów KVM. Moduły zewnętrzne — w tym VirtualBox
— nie mogą ich używać ani importować.

---

## Problem źródłowy

Podczas budowania `vboxdrv` przez `vboxconfig` pojawia się błąd:

```
ERROR: modpost: module vboxdrv uses symbol cr4_update_irqsoff
       from namespace module:kvm,kvm-amd,kvm-intel, but does not import it.
ERROR: modpost: module vboxdrv uses symbol cr4_read_shadow
       from namespace module:kvm,kvm-amd,kvm-intel, but does not import it.
ERROR: modpost: module vboxdrv uses symbol __flush_tlb_all
       from namespace module:kvm,kvm-amd,kvm-intel, but does not import it.
```

Naiwna próba dodania `MODULE_IMPORT_NS("module:kvm,kvm-amd,kvm-intel")` skutkuje
kolejnym błędem — jądro 6.19 zabrania zewnętrznym modułom jawnego importowania
przestrzeni nazw `module:*`.

---

## Pliki modyfikowane

| Plik | Lokalizacja |
|------|-------------|
| `SUPDrv-linux.c` | `/usr/share/virtualbox/src/vboxhost/vboxdrv/linux/` |
| `memobj-r0drv-linux.c` | `/usr/share/virtualbox/src/vboxhost/vboxdrv/r0drv/linux/` |

---

## Kroki skryptu

### Krok 1 — Usunięcie MODULE_IMPORT_NS (linia 8)

```bash
sed -i '/MODULE_IMPORT_NS("module:kvm,kvm-amd,kvm-intel");/d' "$SUPDRV"
```

Usuwa linię dodaną wcześniej (nieudana próba naprawy), która sama w sobie
powoduje błąd kompilacji na jądrze 6.19.

---

### Krok 2 — Patch funkcji `supdrvOSChangeCR4` (linie 11–55)

**Plik:** `SUPDrv-linux.c`

Funkcja `supdrvOSChangeCR4` odpowiada za tymczasową modyfikację rejestru CR4
procesora (Control Register 4), który steruje funkcjami takimi jak PAE, SMEP,
SMAP, PKE. VirtualBox modyfikuje CR4 podczas wchodzenia i wychodzenia z trybu
VMX (wirtualizacja sprzętowa).

**Problem:** Oryginalna ścieżka dla jądra ≥ 5.8 używa:
- `cr4_read_shadow()` — odczyt per-CPU cache wartości CR4
- `cr4_update_irqsoff()` — atomowa zmiana CR4 z aktualizacją cache

Obie funkcje są niedostępne dla modułów zewnętrznych w jądrze 6.19.

**Rozwiązanie:** Dodanie nowej gałęzi `#if RTLNX_VER_MIN(6,19,0)` przed
istniejącą gałęzią `5,8,0`, która używa własnych funkcji VirtualBoxa:
- `ASMGetCR4()` — odczyt CR4 przez inline assembly (`mov %cr4, reg`)
- `ASMSetCR4()` — zapis CR4 przez inline assembly (`mov reg, %cr4`)

```c
# if RTLNX_VER_MIN(6,19,0)
    unsigned long fSavedFlags;
    local_irq_save(fSavedFlags);
    RTCCUINTREG const uOld = ASMGetCR4();
    RTCCUINTREG const uNew = (uOld & fAndMask) | fOrMask;
    if (uNew != uOld)
        ASMSetCR4(uNew);
    local_irq_restore(fSavedFlags);
# elif RTLNX_VER_MIN(5,8,0)
    ...  /* oryginalna ścieżka z cr4_read_shadow / cr4_update_irqsoff */
```

`local_irq_save`/`local_irq_restore` gwarantują, że modyfikacja CR4 jest
atomowa z punktu widzenia wątków na danym CPU.

> **Uwaga:** `ASMGetCR4`/`ASMSetCR4` nie aktualizują per-CPU shadow jądra
> (`cpu_tlbstate.cr4`). Jest to akceptowalne, ponieważ VirtualBox natychmiast
> przywraca oryginalną wartość CR4 po zakończeniu operacji VMX.

---

### Krok 3 — Patch wywołań `__flush_tlb_all` (linie 57–110)

**Plik:** `memobj-r0drv-linux.c`

`__flush_tlb_all()` unieważnia wszystkie wpisy TLB (Translation Lookaside
Buffer) na bieżącym CPU. VirtualBox wywołuje ją po remapowaniu stron pamięci
na potrzeby kodu wykonywalnego w ring-0.

**Problem:** `__flush_tlb_all` jest również w przestrzeni nazw KVM, niedostępna
dla modułów zewnętrznych w jądrze 6.19.

**Rozwiązanie:** Zastąpienie obu wywołań (2 miejsca w pliku) równoważną
operacją inline assembly — przepisaniem rejestru CR3:

```c
__asm__ volatile("mov %%cr3,%%rax; mov %%rax,%%cr3":::"rax","memory");
```

Zapis CR3 powoduje pełne unieważnienie TLB na x86/AMD64 — jest to standardowa
technika używana w jądrze Linuksa i hypervisorach. `"memory"` clobber zapobiega
reorder'owaniu dostępów do pamięci przez kompilator.

---

## Wymagania

- Fedora 43 (lub inna dystrybucja z jądrem ≥ 6.19)
- VirtualBox 7.2.6
- Zainstalowane nagłówki jądra: `kernel-devel`
- Python 3 (standardowo dostępny)
- Uprawnienia root (`sudo`)

## Użycie

```bash
sudo bash /home/cyber/fix_vbox.sh
```

Po pomyślnym uruchomieniu skrypt wyświetla załadowane moduły VirtualBox:

```
vboxnetadp             28672  0
vboxnetflt             32768  0
vboxdrv               671744  2 vboxnetadp,vboxnetflt
```

## Trwałość

Patch modyfikuje pliki źródłowe w `/usr/share/virtualbox/src/`. Zostaną one
nadpisane przy aktualizacji pakietu `VirtualBox`. Po aktualizacji VirtualBoxa
należy uruchomić skrypt ponownie (chyba że nowa wersja oficjalnie obsługuje
jądro 6.19+).
