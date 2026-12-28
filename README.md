# riscv-pipelined

[![CI](https://github.com/drewbabel/riscv-pipelined/actions/workflows/ci.yml/badge.svg)](https://github.com/drewbabel/riscv-pipelined/actions/workflows/ci.yml)

A 5-stage pipelined RV32IM processor running CoreMark on a Digilent Nexys Video, with:

- Operands forwarded from MEM and WB, with a 1-cycle interlock on the load-use hazard.
- A gshare predictor and branch target buffer redirecting fetch ahead of resolution in EX.
- Multiply on a DSP block and divide on an iterative shift-subtract unit.
- A direct-mapped instruction cache and a 4-way set-associative write-back data cache with tree pseudo-LRU replacement, both built on 4-word lines.
- An arbiter serializing both caches and the bootloader onto the DDR3 controller, proved to allow at most one outstanding transaction and to complete every accepted request.
- Machine-mode traps, timer and UART interrupts, and the Zicsr instructions.
- A UART bootloader streaming programs into main memory, and memory-mapped peripherals for the UART, GPIO, and cache counters.

![Pipelined core block diagram](docs/pipeline_block.svg)

## Performance

CoreMark is compiled at `-O2` and measured on hardware at each configuration's highest clock with valid CRCs.

| Configuration | Core clock | CoreMark/sec | CoreMark/MHz |
|---|---|---|---|
| Pipelined RV32IM, gshare, caches | 50.0 MHz | 76.69 | 1.53 |
| Pipelined RV32IM, gshare, uncached | 50.0 MHz | 7.91 | 0.16 |
| Pipelined RV32IM, uncached, no branch predictor | 50.0 MHz | 7.35 | 0.15 |
| Pipelined RV32I, soft multiply and divide, uncached | 50.0 MHz | 3.28 | 0.07 |
| [Single-cycle RV32I, uncached](https://github.com/drewbabel/riscv-single-cycle) | 20.0 MHz | 3.98 | 0.20 |

Every configuration runs from the same DDR3 main memory. The 2 caches give a 9.7x CoreMark speedup and serve 99.95% of instruction fetches and 99.9997% of loads and stores. Without caches, each fetch flushed on a mispredicted branch wastes a full DDR3 access. As a result, the uncached pipelined RV32I core scores below the single-cycle baseline.

All 19 Embench benchmarks also run on hardware, with [cycle counts for every configuration](sw/embench/RESULTS.md).

## Verification

| Method | Scope |
|--------|-------|
| riscv-formal under SymbiYosys | Every retired instruction against RV32I + M divides, machine-mode traps, Zicsr, misaligned access |
| SymbiYosys unit proofs | `muldiv` products, `csr` interrupts, `hazard_unit` forwarding and stalls, `mem_arb` transactions |
| Spike lockstep co-simulation | Every retired instruction of a directed RV32IM program + a randomized regression |
| Reference-model testbenches | Every module, plus directed pipeline programs and FreeRTOS and CoreMark boots |
| FPGA | CoreMark with valid CRCs, all 19 Embench benchmarks, and a FreeRTOS boot |

Multiply instructions are excluded from riscv-formal because a 32-bit multiplier is too large for bounded model checking inside the core. A separate SymbiYosys proof covers `muldiv` products for every operand pair. Interrupts are also excluded and are proved separately on the `csr` module.

## Implementation

Post-route utilization per instance from AMD Vivado 2026.1 on the Xilinx Artix-7 XC7A200T, reproducible with `vivado/impl_nexys_video.tcl`.

| Instance | Logic LUTs | LUTRAM | Flip-flops | Block RAMs (18 Kb each) | DSPs |
|----------|------------|--------|------------|-------------------------|------|
| `uart_ctrl` | 3 | 0 | 11 | 0 | 0 |
| `gpio` | 4 | 0 | 8 | 0 | 0 |
| `tick_gen` | 8 | 0 | 1 | 0 | 0 |
| `mem_arb` | 19 | 0 | 452 | 0 | 0 |
| `gshare` | 20 | 64 | 10 | 0 | 0 |
| `uart_rx` | 28 | 0 | 30 | 0 | 0 |
| `uart_tx` | 30 | 0 | 27 | 0 | 0 |
| `pmu` | 32 | 0 | 0 | 0 | 0 |
| `boot_loader` | 40 | 0 | 93 | 0 | 0 |
| `clint` | 64 | 0 | 128 | 0 | 0 |
| `btb` | 100 | 76 | 64 | 0 | 0 |
| `icache` | 178 | 0 | 255 | 19 | 0 |
| `csr` | 225 | 0 | 382 | 0 | 0 |
| `regfile` | 645 | 0 | 992 | 0 | 0 |
| `muldiv` | 1856 | 0 | 239 | 0 | 15 |
| `dcache` | 2019 | 1792 | 1156 | 0 | 0 |
| `riscv_pipelined` | 3245 | 140 | 2366 | 0 | 15 |
| `board_top` (total) | 9875 | 2382 | 8557 | 19 | 15 |

The total also includes the generated Xilinx MIG controller, which adds 4207 logic LUTs and 4026 flip-flops.

### Timing

A clock enable steps the core at 50 MHz from the 100 MHz memory controller clock. The routed design meets every timing constraint with 0.630 ns of worst setup slack and 0.049 ns of worst hold slack.

## Building and running

```
make MOD=alu                                # run a module's testbench
make vsim MOD=coremark_boot                 # fast two-state Verilator run of a long testbench
make wave MOD=board_top                     # run the testbench and open the waveform in Surfer
make formal MOD=hazard_unit                 # run a module's SymbiYosys proof
make formal wave MOD=hazard_unit            # run the proof and open the waveform if it fails
make formal view MOD=hazard_unit            # open a past formal waveform in Surfer
make trace MOD=hazard_unit                  # print a formal counterexample as text
bash formal/rvfi/run.sh                     # run the full riscv-formal proof of the core
make cosim PROG=cosim_m                     # lockstep-compare an rv32im program against Spike
python3 tests/send_prog.py PORT prog.hex    # stream a program to the board over UART
vivado -mode batch -source vivado/impl_nexys_video.tcl -tclargs 2   # build the bitstream
openFPGALoader -b nexysVideo vivado/build/nv/board_top.bit          # flash the bitstream
```

### Tool versions

Icarus Verilog 13.0, Verilator 5.050, Yosys 0.66, SymbiYosys 0.66 driving btormc and Yices 2, sv2v 0.0.13, AMD Vivado 2026.1, openFPGALoader 1.1.1, the RISC-V GNU toolchain (`riscv64-elf-gcc` 16.1.0), Python 3.11, and Surfer.
