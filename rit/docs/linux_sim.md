# Linux in the OpenPiton+Ariane simulation: findings and plan

Goal: boot the same Linux the Genesys2 board runs, inside the 2x1 VCS simulation, save the booted state to a checkpoint, then start benchmarks from that checkpoint as often as needed, with the NoC trace covering only the benchmark.

Status (2026-12-01): run tooling, testbench fixes and **working checkpoints (VCS V-2023.12, EL9 build)** are in. **Image: we build our own** (Jonathan Balkind's ariane-sdk, the Princeton OpenPiton Linux; see [Building the Linux image](#building-the-linux-image)) and swap in the board team's if theirs turns out different. Next: loading the image into the simulation (the UART model is done).

## What the simulation already provides

**Boot handoff: works as Linux expects.** In simulation the chipset selects the *bare-metal* boot ROM (`chipset_impl.v.pyv`: `ariane_boot_sel = 1` unless `ARIANE_SIM_LINUX_BOOT` is defined). That ROM (`piton/design/chipset/rv64_platform/bootrom/baremetal/bootrom.S`) does exactly the standard RISC-V handoff:
```asm
li   s0, DRAM_BASE        # 0x80000000
csrr a0, mhartid          # a0 = hart id
la   a1, _dtb             # a1 = device tree, built into the ROM
jr   s0
```
OpenSBI and BBL both expect this. So a boot payload (OpenSBI `fw_payload` or BBL with the kernel inside) linked at `0x80000000` should start in simulation exactly like a bare-metal test does.

**The device tree is generated for the model.** The DTB in the ROM comes from `piton/tools/bin/riscvlib.py`, the same generator the FPGA flow uses, run for the simulated configuration when the model is built (that's why the build needs `dtc`). It describes the cores, memory, CLINT (timer), PLIC (interrupts) and the UART at the simulated addresses and frequencies. The kernel should get its hardware description from this DTB, not one built into the FPGA image.

**Loading: the same path as test programs.** `sims` can take a precompiled RISC-V ELF instead of a C file (`-precompiled`; it's copied as `diag.exe`). `rv64_img` then turns it into `mem.image`, which is preloaded into the simulated DRAM. If the board team has the payload as an ELF, this is the loader. A raw `.bin` (what goes on the SD card) converts to an ELF with `objcopy`.

## What has to be built or changed

1. **Root file system inside the payload (initramfs).** There's no SD card in the simulation: the SD controller exists, but nothing models the card, and `ARIANE_SIM_LINUX_BOOT` would select a ROM that loads from it. The kernel has to carry its root file system (buildroot's `rootfs.cpio` built into the kernel). **The ariane-sdk image does** (`BR2_TARGET_ROOTFS_INITRAMFS=y`). Its kernel still has the OpenPiton SD driver (`root=/dev/piton_sd1` is on its command line but unused when an initramfs is present); watch whether probing the card-less SD controller stalls the boot.

2. **A real UART model: done (2026-12-02), opt-in with `nocrun start ... --uart16550`.** The original model (`piton/verif/env/manycore/fake_uart.v`) was made for bare-metal printing: every read returned `0xEF` (so the status register said "input waiting" forever), every write to offset 0 printed (so setting the baud rate printed a junk byte), and there was no input. Its interrupt line is tied to 0 (`chipset_impl.v.pyv`).

   With `+uart16550` the same module behaves like a 16550 as OpenSBI's and Linux's 8250 drivers use it: registers at byte offsets 0–7 with the divisor latch (DLAB), transmitter always ready, "data ready" only when input is waiting, register read-back, FIFOs reported. Input comes from `uart_in.txt` in the run folder (`nocrun send RUN TEXT` appends to it), read one byte at a time as software asks, and it can grow while the simulation runs. Output still goes to `fake_uart.log`. Without the option the model behaves exactly as before, so bare-metal runs are unchanged. Bus timing is identical in both modes.

   The interrupt stays unconnected. The ariane-sdk kernel uses `console=hvc0`, so console input and output go through OpenSBI, which polls. The kernel's own 8250 driver will still find the UART in the device tree and register `ttyS0`, but nothing opens it.

   Tested with Icarus (`rit/test/test_uart.sh`): real NoC packets through the same bridge, OpenSBI's exact init sequence (prints nothing), printing, register read-back, input appearing and growing during the run, and flit-for-flit identical reply timing in both modes. Still to check in VCS: a bare-metal run with `--uart16550` (should PASS, same cycles) and one without (should match earlier runs).

3. **A checkpoint at the end of boot.** `rit_ckpt` (in now) saves at a fixed cycle, but nobody knows the boot length in advance. Plan: let the UART model save a checkpoint when Linux prints a chosen string, e.g. the init script prints `RIT_READY` once booted and waits for input. Restore, append a command to `uart_in.txt`, and the benchmark runs.

4. **A trace trigger that works under Linux.** The ROI markers watch for an instruction address, but Linux programs run at virtual addresses, so that doesn't carry over. Plan: the benchmark writes a magic value to an otherwise unused UART register (the scratch register, through `/dev/mem`) at ROI begin/end. The UART model, or the trace monitor, opens and closes the window on it. That write is also a NoC packet to the UART, so the board's ILA could trigger on the same thing.

5. **Long-run hygiene (done).** `MINIMAL_MONITORING`, instruction traces to `/dev/null`, the `pc_cmp` timeout fix, `setsid` runs (`nocrun`). For Linux use `--rtl-timeout 2000000000`: idle cores sit in `wfi` and finish no instructions for long stretches.

## Building the Linux image

**Decision (2026-12-01):** build the image ourselves rather than wait for the board team's. If theirs turns out different, import it, compare, and redo the Linux runs with it (see "Swapping in another image" below).

**What it is.** Jonathan Balkind's (Princeton, OpenPiton+Ariane lead) `github.com/Jbalkind/ariane-sdk`, branch `openpiton-opensbi`, the build he recommends for OpenPiton over cva6-sdk:

| Part | Version |
|---|---|
| Build system | Buildroot 2024.05.2 (builds its own compiler: GCC 13.3, glibc) |
| Kernel | Linux 6.2, `github.com/openpiton/linux` branch `cva6platform-6.2` (OpenPiton SD driver), commit `8b59027` |
| Programs | BusyBox shell and tools, plus a few packages (OpenSSH, iperf3, tcpdump, NFS utilities, dhrystone, ramspeed) |
| Root file system | built into the kernel (initramfs) |
| Firmware | OpenSBI 1.2, `PLATFORM=fpga/openpiton`; output `fw_payload.bin`, starts at `0x80000000` |
| Console | `console=hvc0` (through OpenSBI); `/bin/sh` starts on it with no login |

Everything is pinned to commits in `rit/linux/linux_image.sh`. The one change to the SDK: the kernel source is fetched by commit instead of "current tip of the branch" (same source today; that branch hasn't moved since 2023-11-04).

**Build it (lab machine).** About 20 GB of disk and 1–2 hours the first time:
```bash
cd ~/openpiton && git pull
rit/linux/linux_image.sh check        # tools, Perl modules, disk, network; fix anything MISSING
rit/linux/linux_image.sh build --bg   # runs in the background, prints the log path
rit/linux/linux_image.sh status       # running / finished / stopped, and the current step
rit/linux/linux_image.sh list         # once done
```
- If `check` reports missing programs or Perl modules, they need installing by someone with admin rights (RHEL package names are printed), or build on a personal Linux machine/WSL with the same commands and copy the result over.
- **Stopped (reboot, error fixed):** `rit/linux/linux_image.sh build --bg` again. With no name it resumes the unfinished build, and Buildroot continues where it stopped. Start it in the morning to stay clear of the 01:00 reboots.
- The build runs with a clean environment, so `openpiton_env.sh` being loaded doesn't matter.
- Downloaded sources stay in `~/linux_build/dl/`, so a rebuild works even if a download site disappears.

**What gets stored** (`~/linux_images/<name>/`):

| File | What |
|---|---|
| `fw_payload.bin` | the image (OpenSBI + kernel + root file system) |
| `fw_payload.elf` | the same bytes as an ELF at `0x80000000`, for `sims -precompiled` (loader not tested yet) |
| `Image` | the kernel alone |
| `build_info.txt` | when, where, from which commits |
| `configs/` | Buildroot, kernel and BusyBox configurations; `sdk_changes.diff` |
| `info/` | `summary.txt` (sizes, SHA-256 of each part, versions), `kernel.config`, `initramfs.txt` (every file with its checksum), read back out of `fw_payload.bin` itself |
| `sha256sums.txt`, `build.log.gz` | checksums, full build log |

**What OpenPiton's kernel adds (checked 2026-12-02).** `openpiton/linux` branch `cva6platform-6.2` is mainline Linux 6.2-rc8 plus one commit (`8b59027`, "functioning 6.2 driver"): `drivers/block/piton_sd.c` (178 lines, the SD-card block driver, `CONFIG_PITON_SD`), its Kconfig/Makefile lines, a `dtc` build fix for newer GCC, and `EXTRAVERSION` cleared (so it reports itself as 6.2.0). Everything else Ariane and OpenPiton need (CPU, ns16550 UART, CLINT, PLIC) is mainline. With the root file system built into the kernel, Linux doesn't use the SD driver at all, so a newer mainline kernel, e.g. 6.12+ with `PREEMPT_RT` (mainline for RISC-V since 6.12), should run on OpenPiton with the same OpenSBI and device tree; `piton_sd.c` can be carried along if SD access is wanted. Not yet tried.

**Swapping in another image.** When the board team sends theirs:
```bash
rit/linux/linux_image.sh import ~/Downloads/fw_payload.bin board_<date>
rit/linux/linux_image.sh compare ariane-sdk-6.2_rit_<date> board_<date>
```
`compare` checks part by part (OpenSBI, kernel version and compiler, kernel config, every file in the root file system) and ends with one of:
- **Identical files**: nothing to do.
- **Same software, built separately**: only build stamps, file dates or compression differ. Still different bytes, so memory addresses and boot traffic can differ slightly. Either side switches so sim and board use one file.
- **Different software**: the diff shows what. Redo the Linux boot and runs with their image (new boot checkpoint, new run folders); bare-metal results are unaffected.

Since the bytes matter, the board can also simply boot our `fw_payload.bin`: then both sides run the same file without rebuilding anything.

## Cost

- Sim speed measured on the lab machine: ~2,700–4,500 cycles/s (2x1, VCS).
- Linux boot length in cycles: unknown until the first boot. Probably hundreds of millions, so roughly **1–4 days per boot** at that speed. Hence the checkpoint: boot once.
- A checkpoint is several GB.
- Possibly much faster: OpenPiton also supports Verilator, a free simulator that's often several times faster than VCS on designs like this and needs no license. Worth measuring before committing to multi-day VCS boots.

## Checkpoint findings (2026-11-17/18)

- `$save` works with VCS 2017.12: `checkpoint.vcs` + `checkpoint.vcs.FILES/`, about 59 MB for the 2x1 bare-metal run (the simulator process uses ~150 MB). The run continues normally after saving.
- **Restoring fails** with VCS 2017.12 on RHEL 9, within 3 seconds and before simulating a cycle: `Fatal error: glibc detected an invalid stdio handle`. Turning address randomization off for both runs (`setarch -R`, now automatic in `nocrun`) didn't change it. Likely cause: the checkpoint is a process image, and RHEL 9's glibc protects its internal pointers with a per-process random key (pointer mangling) and checks its file structures. A 2017 tool's restore can't satisfy that.
- **With VCS V-2023.12-SP2-1 (built for EL9; now the default) checkpoints work** (2026-11-18, model `ariane_2x1_el9`):
  - Same design, same results as VCS 2017: the blackscholes smoke test takes exactly 176,671 cycles on both, at about the same speed (~4,500 cycles/s).
  - `--save-at 50000` wrote a 95 MB checkpoint. The restored run passed, with the same ROI cycle counts, and **its NoC trace is byte-for-byte identical** to the original run's. So the C memory model's contents survive a save and restore.
  - VCS reopens files on restore (`Info: [VCS_SAVE_RESTORE_INFO] Restored .../fake_uart.log`), in the restored run's folder.
  - It also needs none of the three RHEL 9 workarounds.
- So the Linux plan keeps its checkpoint: boot once, save, restore for each benchmark. Fallback if something about Linux breaks it: one boot running all benchmarks back to back.

## Needed from the board team (Parsa, Denis)

- Their `fw_payload.bin` (or whatever they boot), and the repo/branch/commit it was built from: to `import` and `compare` with ours. Or whether they'd boot ours.
- Which OpenPiton/Ariane commit their bitstream was built from.
- How long their image takes to boot to a shell on the board (multiply by ~15,000 for the simulation).
- How they put benchmark programs on the board and start them (command lines, input sizes, thread counts).
- Their ILA setup: signals, trigger, export format.

## Order of work

1. ~~Checkpoint test on a bare-metal program~~ (done 2026-11-18).
2. Build the image (`rit/linux/linux_image.sh build`).
3. ~~UART model with status registers + input file~~ (done 2026-12-02; Icarus-tested, VCS check pending).
4. Periodic checkpoints (see "Surviving reboots").
5. Load the image, boot, watch `fake_uart.log`. Measure cycles to the shell.
6. Checkpoint when the shell prompt appears.
7. ROI trigger via the UART scratch register; benchmark runs from the checkpoint.
8. (In parallel, optional) Verilator build of the 2x1 and a speed comparison.

## Surviving reboots

The lab workstations reboot some nights around 01:00 (seen 2026-11-19 and 2026-11-23; see [runs.md](runs.md#the-lab-machines-reboot-some-nights)). A Linux boot in simulation takes days, so it will likely be cut off at least once. Plan: save a checkpoint every N cycles during the boot (e.g. every few hours of wall time), keeping the latest two, and resume from the newest after a reboot with `nocrun restore`. That needs repeated saves in `rit_ckpt` (today it saves once, at `+rit_save_at`), which is a small change to make before starting the boot run.
