> This is a document of the original project, [gpucc](https://github.com/kklemon/gpucc) by kklemon. It describes
> gpucc, not gpu2exe: the commands and measurements here do not apply to gpu2exe.

# Booting Linux 6.12.6 Compiled on GPU

`gpucc` compiles **100% of the C translation units** in both a minimal uniprocessor (695 C files) and an expanded SMP (1,648 C files, 1.46M LOC) Linux 6.12.6 `x86_64` kernel, links `vmlinux`, and boots cleanly in QEMU.

---

## Kernel Features Implemented on GPU

- **Kernel ABI & Code Model**: `-mcmodel=kernel` (`R_X86_64_32S`), `-mno-sse` / `-mno-mmx` / `-mno-red-zone`, `-funsigned-char`, `-nostdinc`, `-include`, and `%gs:` / `%fs:` per-CPU segment addressing.
- **ELF Sections & Linkage**: `__attribute__((section("...")))` (including concatenated string literals like `".initcall" "6" ".init"`), custom section flags, `__attribute__((weak))`, `__attribute__((alias("...")))`, and native GPU `EXPORT_SYMBOL` emission.
- **C11 & GNU Extensions**: `_Generic`, `__auto_type`, `__int128` / `cmpxchg16b`, `#pragma pack`, `__builtin_constant_p`, `__builtin_types_compatible_p`, `__builtin_choose_expr`, `__builtin_expect`, bit-manipulation builtins, compile-time dead-branch elimination, `__attribute__((cleanup(fn)))` (for Linux 6.12 `guard()` / `scoped_guard()`), and flexible-array-member initializers.
- **GNU Extended Inline Assembly**: `asm`, `asm volatile`, `asm goto` (with `%l[label]` targets), full constraint/modifier support (`+`, `=@cc*`, tied operands, `%b0`/`%w0`/`%k0`/`%q0`/`%c0`/`%P0`), local explicit register variables, and GPU-side constant-propagating inlining for macros like `static_cpu_has`, `get_user`/`put_user`, `alternative`, and `BUILD_BUG_ON`.

---

## Exact Accounting

- **C translation units**: **100%** (`1,648 / 1,648` for SMP; `695 / 695` for UP) are compiled by `gpucc` with **0 GCC C objects**.
- **Hand-written `.S` assembly**: The kernel's hand-written `.S` assembly files and the outer 16-bit real-mode `bzImage` setup/decompressor wrapper are assembled/built by Kbuild around the `gpucc`-compiled `vmlinux`.
- **Inline-asm hybrid merge**: ~92% of kernel functions emit x86-64 machine code and ELF64 directly on the GPU. The remaining ~8% containing complex directive/label inline `asm` (e.g., `.altinstructions`, `__ex_table`, `.static_call.text`) are compacted on GPU into tiny slices, assembled in-process on the host via `src/host_mini_x86_asm.hpp` (zero `/usr/bin/as` forks across all 8,440 inline-asm functions), and merged into the GPU ELF64 `.o` in memory (`src/host_elf_merge.hpp`).

---

## Live QEMU `-smp 2` Boot Log (Expanded Linux 6.12.6 SMP)

Kernel features enabled: **SMP, PCI, ACPI/ACPICA, VirtIO (Net/Blk/Console/RNG), TCP/IPv4/IPv6, ext4/ext2/overlayfs/tmpfs/vfat/iso9660/squashfs/fuse, 40 crypto drivers, cgroups, io_uring**.

```text
[    9.093405] Freeing unused kernel image (rodata/data gap) memory: 1284K
[    9.095022] Run /init as init process
==========================================
=== BOOTED EXPANDED LINUX 6.12.6 IN QEMU ===
Linux (none) 6.12.6 #2 SMP x86_64 GNU/Linux
--- SMP ---
nproc: 2 | online: 0-1
--- PCI / VirtIO ---
PCI devices: 8 | VirtIO devices: 2
--- NETWORKING (loopback + interfaces) ---
1: lo: <LOOPBACK,UP,LOWER_UP> mtu 65536 qdisc noqueue qlen 1000
2: dummy0: <BROADCAST,NOARP> mtu 1500 qdisc noop qlen 1000
3: eth0: <BROADCAST,MULTICAST> mtu 1500 qdisc noop qlen 1000
4: eth1: <BROADCAST,MULTICAST> mtu 1500 qdisc noop qlen 1000
5: sit0@NONE: <NOARP> mtu 1480 qdisc noop qlen 1000
PING 127.0.0.1 (127.0.0.1): 56 data bytes
64 bytes from 127.0.0.1: seq=0 ttl=64 time=49.730 ms
64 bytes from 127.0.0.1: seq=1 ttl=64 time=5.120 ms
2 packets transmitted, 2 packets received, 0% packet loss
NET_PING_OK
--- FILESYSTEMS & TMPFS ---
tmpfs sha256: ba6c65c832a0c1499e99564080fd9cf3432d1691f23b1e16760880640afd21fe  /tmp/test.txt
fs supported: nodev tmpfs nodev devtmpfs ext4 ext2 vfat iso9660 nodev overlay
--- CRYPTO & CGROUPS ---
crypto drivers: 40
cgroups: cpu cpuacct blkio devices freezer pids
GPUCC_VM_BOOT_OK
==========================================
[   13.094587] ACPI: PM: Preparing to enter system sleep state S5
[   13.100734] reboot: Restarting system
```

---

## Example Kernel Invocation

```bash
./build/gpucc --profile --batch-size 600 --outdir /tmp/gpu_objs \
  -mcmodel=kernel -mno-sse -mno-red-zone -funsigned-char -nostdinc \
  -I$K/arch/x86/include -I$K/arch/x86/include/generated -I$K/include \
  -I$K/arch/x86/include/uapi -I$K/arch/x86/include/generated/uapi \
  -I$K/include/uapi -I$K/include/generated/uapi \
  -include $K/include/linux/compiler-version.h \
  -include $K/include/linux/kconfig.h \
  -include $K/include/linux/compiler_types.h \
  -include $K/include/generated/utsversion.h \
  -D__KERNEL__ -D__GNUC__=13 -D__GNUC_MINOR__=3 -D__GNUC_PATCHLEVEL__=0 \
  '-DKBUILD_MODFILE="linux/vmlinux"' '-DKBUILD_BASENAME="vmlinux"' '-DKBUILD_MODNAME="vmlinux"' \
  @linux_cfiles.txt
```

See [demo/README.md](../../demo/README.md) for the side-by-side `gcc` vs. `gpucc` + QEMU race scripts.
