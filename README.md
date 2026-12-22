# Anvil-Core: A Highly Configurable RISC-V Softcore Processor
## Overview
Anvil-Core is a RISC-V RV32I[M]C + Zicsr + Zifencei + Zicntr softcore optimized for FPGA platforms. The core supports M-mode execution, a customizable ISA, a newlib-nano software stack, and verification under the RISCOF framework.

The design is optimized for high frequency implementations, competitive performance, and integration into complex FPGA systems. The core is provided as synthesizable SystemVerilog and is suitable for FPGA compute, architectural research, and custom SoC system integration.

## Feature List
- Scalar or Superscalar Architecture
- RISCOF Verified vs Spike
- In-Order Global Lockstep Backend
- M-Mode RV32IMC + Zicsr + Zifencei + Zicntr
- Optional Tagged Geometric-History (TAGE-Style) Or GShare Branch Predictor
- BTB + RAS with Early Correction
- Vendor Agnostic FPGA RTL
- Newlib-nano Software Compatibility
- I$/D$ With Single Pipelined External Memory Bus
- 9-18 Stage Configurable Pipeline
- Configurable Execution Resources and Lanes
- Producer CAM Live Operand Tracking
- Memory Mapped UART and CLINT

## Repository Graph
```
Core/                                    # Main RTL Folder
├─ Backend/                              # Execution Pipeline Folder
│  ├─ Execute/                           # Execution Lane Folder
│  │  ├─ Floating/                       # Floating Point Lanes
│  │  │  └─ FloatingLane.sv              # FP Lane Interface Stub (Not Yet Implemented)
│  │  ├─ Integer/                        # Integer Lanes
│  │  │  ├─ ArithmaticUnit.sv            # ALU With Optional Same-Cycle Bypass Copies
│  │  │  ├─ BranchUnit.sv                # Resolves Branches And Jumps, Raises Redirects
│  │  │  ├─ Divider.sv                   # Auto-Pipelined Radix-2^N Divider
│  │  │  ├─ DividerIterative.sv          # One Divide Step Reused, Skips Leading Zeros (Default)
│  │  │  ├─ IntegerLane.sv               # Unrolled Integer Lane With Forwarding Points
│  │  │  └─ Multiplier.sv                # Pipelined Carry-Save Partial Wallace Multiplier
│  │  ├─ Memory/                         # Memory Lanes
│  │  │  ├─ LoadStoreUnit.sv             # In-Order Request Queue Onto The Data Bus
│  │  │  ├─ LoadStoreUnitSplit.sv        # Same, With A Separate Store Port (Default)
│  │  │  └─ MemoryLane.sv                # AGU Lane That Catches LSU Results In Flight
│  │  └─ Serial/                         # Serial Lane
│  │     └─ SerialLane.sv                # CSRs, Traps, Interrupts, MRET And Fences
│  ├─ Support/                           # Backend Support Folder
│  │  └─ IntegerFile.sv                  # Multi-Ported Integer Register File
│  └─ Top.sv                             # Lane Instantiation, Writeback And Redirect Select
├─ Frontend/                             # Fetch And Dispatch Folder
│  ├─ Dispatch/                          # Decode And Issue Folder
│  │  ├─ Decode.sv                       # Decode FIFO With Precomputed Issue Outcomes
│  │  ├─ DecoderSlice.sv                 # Formats One Instruction Into A Lane Packet
│  │  ├─ Issue.sv                        # Lane Allocation And Forwarding Source Select
│  │  ├─ IssueContract.sv                # Oldest-First Issue Prefix Enforcer
│  │  ├─ ProducerTable.sv                # Shift-Register CAM Of In-Flight Producers
│  │  ├─ RegisterSlice.sv                # Extracts Source Register Numbers
│  │  └─ Top.sv                          # Dispatch Top Level
│  ├─ Fetch/                             # Fetch And Prediction Folder
│  │  ├─ BTB.sv                          # Fetch-Window Branch Target Buffer
│  │  ├─ BranchOperationPredecode.sv     # Classifies Branch And Jump Operations
│  │  ├─ BranchTarget.sv                 # Direct Branch And Jump Target Adder
│  │  ├─ GShare.sv                       # Global History Direction Predictor
│  │  ├─ ImmediateLowPredecode.sv        # Low Immediate Bit Select Predecode
│  │  ├─ ImmediateUpperPredecode.sv      # Compressed Upper Immediate Select Predecode
│  │  ├─ InstructionLegality.sv          # Encoding Legality Checks
│  │  ├─ Predictor.sv                    # Static BTFNT Predictor (GShare Disabled)
│  │  ├─ Queue.sv                        # Fetch Staging, Prediction And Instruction FIFO
│  │  ├─ RAS.sv                          # Return Address Stack With Snapshot Repair
│  │  ├─ SystemTrapPredecode.sv          # SYSTEM Encodings And CSR Whitelist
│  │  ├─ Tage.sv                         # Tagged Geometric-History Direction Predictor
│  │  ├─ TageFast.sv                     # Same Predictor, Shorter Lookup (Default)
│  │  ├─ Top.sv                          # Fetch Top Level
│  │  └─ program.hex                     # Default RAM Image
│  └─ Top.sv                             # Frontend Top Level, Registered Backend Inputs
├─ Package/                              # SystemVerilog Package Folder
│  ├─ Definitions.sv                     # Structure And Helper Function Definitions
│  ├─ DerivedParameters.sv               # Constants Derived From Parameters
│  ├─ Enumerations.sv                    # Enumeration Definitions
│  ├─ Parameters.sv                      # Configurable Parameters
│  └─ packages.f                         # Package Compile Order
├─ Peripherals/                          # System Peripheral Folder
│  ├─ CachedCrossbar.sv                  # Arbitrates I$/D$ Onto The External Bus, Routes Devices
│  ├─ CLINT.sv                           # Timer And Software Interrupts (ACLINT)
│  ├─ Crossbar.sv                        # Routes Data And Fetch To RAM And Devices
│  ├─ DCache.sv                          # Write-Through Data Cache With Store FIFO
│  ├─ DCacheStream.sv                    # Two-Way, Critical Word First, Hits Under Refill (Default)
│  ├─ ICache.sv                          # Read-Only Instruction Cache
│  ├─ ICacheStream.sv                    # Next-Line Prefetch, Hits Under Prefetch (Default)
│  ├─ PipelinedCrossbar.sv               # CachedCrossbar With Several Transactions In Flight (Default)
│  ├─ RAM.sv                             # Banked Dual-Port Instruction/Data RAM
│  └─ UART.sv                            # 8N1 UART With Programmable Baud
├─ SystemTop.sv                          # System Top: Core, RAM Or Caches, CLINT And UART
└─ Top.sv                                # Core Top Level (Frontend + Backend)
```

## Performance
Current Anvil-Core builds score 5.003 CoreMark/MHz and 1.642 Embench/MHz at 195 MHz. The following table details an older performance sweep across several useful configurations. Benchmarks use the compiler string GCC `-O3 -funroll-all-loops -finline-functions -finline-limit=1000 -fno-common -falign-functions=4 -falign-jumps=4 -falign-loops=4` and 10 iterations to facilitate speculation training.

| Configuration | Width | Cache (I/D) | PHT Size | CoreMark/MHz | IPC | MHz | CoreMark | LUTs | BRAMs |
|---|---:|---|---:|---:|---:|---:|---:|---:|---:|
| Minimum Area | 1 | 4K/8K | 32K | 2.600 | 0.673 | 200.20 | 520.5 | 9,487 | 7 |
| Minimum BRAM | 1 | 4K/8K | 4K | 2.797 | 0.724 | 198.81 | 556.1 | 10,994 | 4.5 |
| Single Issue | 1 | 4K/8K | 256K | 3.064 | 0.793 | 200.04 | 612.9 | 13,590 | 27 |
| Compact Dual Issue | 2 | 4K/8K | 128K | 3.384 | 0.876 | 194.25 | 657.3 | 15,151 | 23 |
| Small Caches | 2 | 4K/4K | 16K | 4.030 | 1.043 | 195.24 | 786.8 | 17,148 | 8 |
| Bare BRAM, Small PHT | 2 | None | 4K | 4.005 | 1.038 | 200.04 | 801.2 | 16,109 | 19 |
| Small D-Cache | 2 | 16K/4K | 16K | 4.284 | 1.108 | 197.32 | 845.3 | 17,358 | 11 |
| Disabled RAS | 2 | 16K/16K | 16K | 4.225 | 1.093 | 200.16 | 845.7 | 17,666 | 13 |
| Best Cached | 2 | 16K/16K | 32K | 4.377 | 1.132 | 196.12 | 858.4 | 18,579 | 15 |
| Best Overall | 2 | None | 128K | 4.523 | 1.171 | 198.89 | 899.6 | 16,336 | 36 |

All listed configurations pass RISCOF and complete the Vivado implementation flow. MHz is a post-route estimate from a single run targeting 5 ns on xc7a100t-3. Configurations without caches include the on-chip RAM in their critical path.

## Reference
See ``ARCHITECTURE.md`` for technical reference, design philosophy, and performance microarchitecture rationale. For a detailed log of architecture progression and changes, see ``Docs/ARCHITECTURE_HISTORY.md``.

## To-Do
- F and A backend configurations are currently unsupported. The frontend will decode them but fail at issue time.
- Integer pipeline is reaching limits, need better cache design
