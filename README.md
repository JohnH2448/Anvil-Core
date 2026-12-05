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
Anvil-Core currently closes 175MHz on Artix-7 -3 in higher logical performance dual-issue configurations. The following table details logical performance across a wide parameter exploration using the compiler string GCC `-O3 -funroll-all-loops -finline-functions -finline-limit=1000 -fno-common -falign-functions=4 -falign-jumps=4 -falign-loops=4` and 10 CoreMark iterations to facilitate speculation training. Synthesis number sweep over each entry is pending.

Baseline Parameter Set:

- `ISSUE_WIDTH` = `2`
- `EXECUTION_UNROLL` = `3`
- `ENABLE_BYPASS` = `1`
- `ENABLE_SHIFT_BYPASS` = `1`
- `SUPPORT_MUL` = `1`
- `SUPPORT_DIV` = `1`
- `INTEGER_LANE_COUNT` = `2`
- `INTEGER_LANE_CAPABILITIES` = `'{ 4'b1111, 4'b0011 }`
- `DIVIDER_AUTO_PIPE` = `3`
- `FETCH_WORDS` = `2`
- `FETCH_FIFO_WORDS` = `8`
- `ENABLE_GSHARE` = `1`
- `GSHARE_GHR_DEPTH` = `8`
- `GSHARE_PHT_DEPTH` = `256`
- `ENABLE_SQUASHED_TRAINING` = `1`
- `ENABLE_RAS` = `1`
- `RAS_DEPTH` = `4`
- `ENABLE_RAS_REPAIR` = `1`
- `ENABLE_BTB` = `1`
- `BTB_ENTRIES` = `64`

| Configuration | Stages | CoreMark/MHz | vs Baseline | IPC |
|---|---:|---:|---:|---:|
| Standard Dual-Issue | 11 | 3.586 | — | 0.929 |
| Standard Scalar | 11 | 2.847 | -20.6% | 0.738 |
| Symmetric Dual Integer Lanes | 11 | 3.586 | 0.0% | 0.929 |
| Reduced Execution Depth (1) | 9 | 3.050 | -14.9% | 0.791 |
| Reduced Execution Depth (2) | 10 | 3.581 | -0.1% | 0.928 |
| Extended Execution Depth (6) | 14 | 3.586 | 0.0% | 0.929 |
| No ALU Bypass | 11 | 2.947 | -17.8% | 0.764 |
| RV32IC Dual-Issue | 11 | 1.012 | -71.8% | 0.704 |
| Single-Word Fetch | 11 | 3.069 | -14.4% | 0.796 |
| Static Branch Prediction | 11 | 3.161 | -11.9% | 0.819 |
| 4096-Entry GShare | 11 | 4.059 | +13.2% | 1.052 |
| No Return Address Stack | 11 | 3.562 | -0.7% | 0.923 |
| No Branch Target Buffer | 11 | 3.548 | -1.1% | 0.919 |
| Minimal Scalar | 9 | 0.669 | -81.3% | 0.466 |

All listed configurations passed benchmark verification.

## Reference
See ``ARCHITECTURE.md`` for technical reference, design philosophy, and performance microarchitecture rationale. For a detailed log of architecture progression and changes, see ``Docs/ARCHITECTURE_HISTORY.md``.

## To-Do
- F and A backend configurations are currently unsupported. The frontend will decode them but fail at issue time. 
