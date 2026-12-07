# Anvil-Core: A Highly Configurable RISC-V Softcore Processor
## Overview
Anvil-Pro is a RISC-V RV32I[M][A][F]C + Zicsr + Zifencei + Zicntr softcore optimized for FPGA platforms. The core supports M-mode execution, a customizable ISA, a newlib-nano software stack, and verification under the RISCOF framework.

The design is optimized for high frequency implementations, competitive performance, and integration into complex FPGA systems. The core is provided as synthesizable SystemVerilog and is suitable for FPGA compute, architectural reaserch, and custom SoC system integration.

## Feature List
- Scalar or Superscalar Architecture
- RISCOF Verified vs Spike
- In-Order Global Lockstep Backend
- M-Mode RV32IMAFC + Zicsr + Zifencei + Zicntr 
- Optional GShare Branch Predictor
- BTB + RAS with Early Correction
- Vendor Agnostic FPGA RTL
- Newlib-nano Software Compatability
- Single Arbitrated External Memory Bus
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
│  │  │  ├─ IntegerLane.sv               # Unrolled Integer Lane With Forwarding Points
│  │  │  └─ Multiplier.sv                # Pipelined Carry-Save Partial Wallace Multiplier
│  │  ├─ Memory/                         # Memory Lanes
│  │  │  ├─ LoadStoreUnit.sv             # In-Order Request Queue Onto The Data Bus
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
│  │  ├─ Top.sv                          # Fetch Top Level
│  │  └─ program.hex                     # Default RAM Image
│  └─ Top.sv                             # Frontend Top Level, Registered Backend Inputs
├─ Package/                              # SystemVerilog Package Folder
│  ├─ Definitions.sv                     # Structure And Helper Function Definitions
│  ├─ DerivedParameters.sv               # Constants Derived From Parameters
│  ├─ Enumerations.sv                    # Enumeration Definitions
│  ├─ Parameters.sv                      # Configurable Parameters
│  └─  packages.f                         # Package Compile Order
├─ Peripherals/                          # System Peripheral Folder
│  ├─ CLINT.sv                           # Timer And Software Interrupts (ACLINT)
│  ├─ Crossbar.sv                        # Routes Data And Fetch To RAM And Devices
│  ├─ RAM.sv                             # Banked Dual-Port Instruction/Data RAM
│  └─ UART.sv                            # 8N1 UART With Programmable Baud
├─ SystemTop.sv                          # Core Plus RAM, CLINT And UART
└─ Top.sv                                # Core Top Level (Frontend + Backend)
```

## Performance
Anvil-Core currently closes ~195MHz on Artix-7 -3 in dual-issue configurations. The following table details logical performance across a several useful configurations. Benchmarks use the compiler string GCC `-O3 -funroll-all-loops -finline-functions -finline-limit=1000 -fno-common -falign-functions=4 -falign-jumps=4 -falign-loops=4` and 10 iterations to facilitate speculation training.

| Configuration | CoreMark/MHz | IPC | MHz | CoreMark | LUTs | BRAMs |
|---|---:|---:|---:|---:|---:|---:|
| Dual-Issue Cached | 4.275 | 1.105 | 192 | 821 | 18,583 | 13 |
| Scalar 4K/8K Cached | 2.600 | 0.673 | 200 | 521 | 9,487 | 7 |
| Scalar Cacheless 8K PHT | 2.942 | 0.762 | 200 | 589 | 11,227 | 17.5 |
| Dual-Issue Cacheless 1 Int Lane | 3.664 | 0.949 | 196 | 719 | 14,495 | 19 |
| Dual-Issue Cacheless 4K PHT | 4.005 | 1.038 | 200 | 801 | 16,109 | 19 |
| Dual-Issue Disabled RAS | 4.225 | 1.093 | 200 | 846 | 17,666 | 13 |
| Dual-Issue 32K PHT | 4.377 | 1.132 | 196 | 858 | 18,579 | 15 |
| Dual-Issue Cacheless 128K PHT | 4.523 | 1.171 | 199 | 900 | 16,336 | 36 |

All listed configurations pass RISCOF and Vivado implementation flow.

## Reference
See ``ARCHITECTURE.md`` for technical reference, design philosophy, and performance microarchitecture rationale. For a detailed log of architecture progression and changes, see ``Docs/ARCHITECTURE_HISTORY.md``.

## To-Do
- F and A backend configurations are currently unsupported. The frontend will decode them but fail at issue time. 
