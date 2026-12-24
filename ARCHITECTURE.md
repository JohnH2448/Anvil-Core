# Anvil-Core Architecture

**UNDER CONSTRUCTION: NUMBERS QUICKLY GO OUT OF DATE AS DESIGN PROGRESSES**

## Introduction
Anvil-Core is a high-performance, heavily parameterizable processor provided as synthesizable SystemVerilog. Its primary aim is to serve as an FPGA softcore, with explicit optimizations and architecture that exist to address FPGA-native design constraints. However, the RTL remains generic such that it can be synthesized for arbitrary FPGA families or ASIC implementation. Anvil-Core also provides usefulness as a platform for architectural experimentation. Given its significant elaboration-time parameter set, Anvil-Core can be seen more as a processor generator than a single processor core. Synthesizing different configurations can provide useful insight into the performance knobs that drive competitive IPC and frequency, exposing differences in logical performance, utilization, frequency, and power usage.

## This Document
This document primarily serves to benefit the casual observer. That is, someone interested in the design for the microarchitectural specificities that allow it to function as a system. This is not an integration guide, Q/A section, or research paper. Many questions may very well be answerable in these categories through careful reading of this document, but that is not its primary reason to exist. Rather, it is a collection of how the processor works as a microarchitecture, giving insight into the design process, performance tradeoffs, decisions made, lessons learned, and data gathered. Authoring this allows myself as a designer to maintain a coherent blueprint of my own approach as well, which gets increasingly difficult to maintain internally as the design complexity increases. With that, the rest of the document will begin technical detail.

## Overall Architecture
Anvil-Core is an in-order processor built from parallel "lanes" that all move together. Each lane is a short, heterogeneous pipeline with capabilities selected at elaboration time. Lanes are assorted by execution class to improve locality and reduce forward routing. The whole backend advances one step or freezes as a unit, which provides a key invariant to the design; the position of every operand is known precisely at issue time. Using that guarantee, the frontend is designed specifically to extract advantage from it. It accomplishes this through the use of a "Producer Table", which maintains in-flight work and where it physically resides. 

Anvil-Core also aims to maintain highly parametrizable RTL, complementing its already modular architecture. All top-level parameters are centralized in the authoritative ``Parameters.sv`` file, which serves as the single source of truth for elaboration-time design decisions. The architecture deliberately exposes a substantial design space, allowing optimal configurations to emerge through systematic exploration rather than predetermined design choices. This flexibility also lends itself to research into architectural tradeoffs and their effects on frequency, area, IPC, and benchmark performance. To demonstrate the utility of this approach, a 365-configuration design space exploration was conducted, collecting synthesis, benchmark, correctness, and performance counter data for each tested configuration. The complete results are available in this repository as ``results.csv``.

Notable results were compiled into the following table, demonstrating a sample of the user-specific needs that may be satisfied using the same RTL with altered parameters.

| Configuration | Width | Cache (I/D) | PHT Size | CoreMark/MHz | IPC | MHz | CoreMark | LUTs | BRAMs |
|---|---:|---|---:|---:|---:|---:|---:|---:|---:|
| Minimum Area | 1 | 4K/8K | 32K | 2.600 | 0.673 | 200.20 | 520.5 | 9,487 | 7 |
| Minimal BRAM | 1 | 4K/8K | 4K | 2.797 | 0.724 | 198.81 | 556.1 | 10,994 | 4.5 |
| Single Issue | 1 | 4K/8K | 256K | 3.064 | 0.793 | 200.04 | 612.9 | 13,590 | 27 |
| Compact Dual Issue | 2 | 4K/8K | 128K | 3.384 | 0.876 | 194.25 | 657.3 | 15,151 | 23 |
| Small Caches | 2 | 4K/4K | 16K | 4.030 | 1.043 | 195.24 | 786.8 | 17,148 | 8 |
| Bare BRAM, Small PHT | 2 | None | 4K | 4.005 | 1.038 | 200.04 | 801.2 | 16,109 | 19 |
| Small D-Cache | 2 | 16K/4K | 16K | 4.284 | 1.108 | 197.32 | 845.3 | 17,358 | 11 |
| Disabled RAS | 2 | 16K/16K | 16K | 4.225 | 1.093 | 200.16 | 845.7 | 17,666 | 13 |
| Best Cached | 2 | 16K/16K | 32K | 4.377 | 1.132 | 196.12 | 858.4 | 18,579 | 15 |
| Best Overall | 2 | None | 128K | 4.523 | 1.171 | 198.89 | 899.6 | 16,336 | 36 |

## Lane Model and Behavior
As stated prior, Anvil-Core conforms to a backend model centered around heterogeneous "lanes" that handle classifications of operations according to their static type. At elaboration time, the RTL generator accepts several parameters that model the shape and capabilities of the backend. Primarily, the generator expects a count for each lane type and a capability mask for every lane, as well as a global unroll integer that applies evenly to the entire backend. These options are all found in the top-level ``Parameters.sv`` file and are modeled by the following parameters:

```sv
    parameter unsigned EXECUTION_UNROLL = 2;

    parameter unsigned INTEGER_LANE_COUNT = 2;
    // Mask [3:0] = {DIV, MUL, BRU, ALU}
    parameter logic [3:0] INTEGER_LANE_CAPABILITIES [(INTEGER_LANE_COUNT > 0 ? INTEGER_LANE_COUNT : 1)] = '{
        4'b1111,
        4'b0011
    };
    parameter unsigned MEMORY_LANE_COUNT = 1;
    // Mask [2:0] = {FLOAT, ATOMIC, MEMORY}
    parameter logic [2:0] MEMORY_LANE_CAPABILITIES [(MEMORY_LANE_COUNT > 0 ? MEMORY_LANE_COUNT : 1)] = '{
        3'b001
    };
    parameter unsigned FLOATING_LANE_COUNT = 0;
    // Mask [1:0] = {CONVERSION, FLOAT}
    parameter logic [1:0] FLOATING_LANE_CAPABILITIES [(FLOATING_LANE_COUNT > 0 ? FLOATING_LANE_COUNT : 1)] = '{
        2'b11
    };
```

In the above set, each instantiated lane requires a mask to declare its hardware capabilities. Thus, a backend that requires three integer lanes would set ``INTEGER_LANE_COUNT = 3`` and configure three mask entries. The integer lane mask entries are represented by 4-bit values of the form ``4'bxxxx``, in which any combination of asserted bits is valid. ``'{4'b1111, 4'b0011, 4'b0001}`` would be an example of a reasonable configuration that satisfies the generator's expected mask count. As specified by the comment above the mask variable, bit [3] instantiates a divider, bit [2] instantiates a multiplier, bit [1] instantiates a BRU, and bit [0] instantiates an ALU. This "lane"-oriented model is particularly useful for deriving optimal configurations given a specific workload. It may be useful to instantiate two multiplier-enabled lanes for workloads that frequently contain multiplication pairs, for example.

Once the lanes have been counted and configured, their capabilities become visible to the issuer logic. Every cycle, the issuer examines available execution units to determine legal issue pairings. Since the CPU is purely in-order, the issuer contains the next unissued sequential instructions in its post-decode buffer. It verifies that compatible execution lanes are available and dispatches the instructions accordingly. To illustrate this, if a dual-issue configuration had one integer lane with multiplication enabled and one plain ALU integer lane, the issuer would refuse to dual-issue two sequential multiplies while allowing a MUL + ALU or ALU + MUL pairing. The hardware you assign to each lane at elaboration time directly influences legal issue pairings and thus IPC.

On top of the per-lane configuration is the global ``EXECUTION_UNROLL`` parameter. Unlike lane modifications, this parameter must be applied uniformly across the entire backend pipeline. This invariant exists so that the pipeline is guaranteed to move in lockstep toward commit, which is the key assumption underlying knowledge of operand positions at issue time. Operand position knowledge is covered later in this document, but for now, it is important to establish why this invariant exists. Given this premise, ``EXECUTION_UNROLL`` dictates how many stages the global execution pipeline is "unrolled" into. To illustrate this, consider a divider. In this design, the divider consists of 13 stages. Consider two possibilities for how this might be handled in an in-order pipeline:

- The pipeline has one canonical execution stage. The first cycle of the divide is processed without a stall, and every subsequent cycle stalls the preceding pipeline stages until the result is produced. Even if no dependency exists, this behavior is necessary to maintain the ordering invariants required for correctness. Thus, in this model, the backend must incur a 12-cycle stall per divide operation.
- The pipeline "unrolls" to 13 stages. Thus, the divider logic is distributed across the 13 unrolled pipeline stages. Other instructions flow alongside the divider, oftentimes through pure padding stages. The divide operation now introduces no structural stalls at a relatively low additional execution logic cost. Instructions that finish in, say, one cycle are simply carried through the pipeline unchanged until they commit.

On paper, the second option seems ideal. Assuming forwarding covers the full speculative space of the pipeline, the second option inherently facilitates higher IPC by removing a major cause of stalling while otherwise maintaining performance (excluding mitigating factors such as the increased cost of pipeline flushes). However, as computer architecture can never be easy, it becomes evident that the forwarding network grows considerably with every stage added. On FPGAs in particular, this can be extremely difficult to route efficiently. Thus, a "sweet spot" exists somewhere that eliminates as much stalling as possible while keeping forwarding off the critical path. This is the exact rationale for the inclusion of the ``EXECUTION_UNROLL`` parameter.

## Fetch Design and Speculation
The fetch unit can be thought of as the following: a memory bus and speculative program counter continue to fetch instructions ahead of the program. They feed registers that pre-decode instructions, apply branch prediction and PC redirects, and then checks into an instruction FIFO. The instruction FIFO maintains instructions in speculated order, not strictly program order. Thus, if a branch is found in an instruction word, the speculation machinery preemptively redirects the PC prior to FIFO check-in and treats the predicted target as the next sequential instruction. The best way to explain the mechanism is by walking along the path a fetched word must take until it is handed to the decoder. The fetch machinery involved in this design is enormously complex, and thus careful attention must be paid to the interlocking mechanisms that allow it to function. 

The first step to acquiring bytes from the cache is selection of the correct prefetch PC. The prefetch PC can be thought of as the tail of the instruction FIFO, with the head being represented by the next decode PC. These must be logically separate to allow for the queue to run ahead of the demands of the decoder and issuer (which will together be referred to as the "dispatcher" for simplicity). By separating consumption from enqueueing, word extraction, branch speculation, and instruction stream sorting may run ahead of any stalls or issue refusals that the dispatcher may encounter. This methodology "buffers" the instruction stream, meaning that it builds up the stream asynchronously to when it is needed. 

The prefetch PC must concern itself with a large set of next candidates for the variety of cases the full core encounters. The next cycle candidates for ``prefetch_pc``, corresponding to the desired address next to be latched to the staging register, are the following: ``redirect_pc``, ``RESET_VECTOR``, ``prediction_fix_pc``, ``fetch_replay_pc``, ``steer_target``, ``prefetch_seq``, ``prefetch_pc``. Every candidate value is either short path or constant, and they both combinationally override ``req_address`` and register to ``prefetch_pc`` the positive edge after their hit conditions are asserted. All causes have independent generation validity and are selected by priority if valid, with priority being roughly analogous to the age of the instruction that generated the condition. On the case where no valid conditions are asserted, the next PC is set equal to the current registered PC.

The highest priority condition is reset, given by ``reset || reset_reg`` (registered duplicate for timing). On that signal, the prefetch PC is forced to the adjustable parameter ``RESET_VECTOR`` unconditionally. Second most in priority is a backend redirect of any cause, encoded by the variable ``redirect_pc`` and the validity signal ``redirect_fetch``. These two variables contain all possible generated redirects from the backend. The frontend needs not to be aware of what caused the redirect specifically, be it a trap, misprediction, interrupt, or other. The frontend simply takes the given vector and redirects to it, conditional only on there not being an active reset. The backend is thus responsible for ensuring that the signal is valid, priority corrected, and pointing at the right target.

Next most in priority is ``prediction_fix_pc``, which is provided by the speculative machinery. This value is derived from several separate mechanisms multiplexed together and flopped for a correction next cycle. Semantically, it is a PC value applied if the BTB prediction disagrees from the more sophisticated prediction machinery. Prediction generally can be seen as three separate layers: The BTB, the GShare + address adder, and the BRU misprediction check. These happen in listed order, and their cost is determined in listed order. A correct BTB/RAS hit costs no cycles, a BTB miss corrected by the GShare + address adder can cost two cycles, whereas a GShare misprediction can cost ~10+ cycles. From these options, ``prediction_fix_pc`` applies specifically to the second step, that being the GShare, address adder, and RAS pop.

Simply put, ``prediction_fix_pc`` is either the verified branch target calculated from the instruction word, the otherwise sequential PC, or the RAS top. Which one it is entirely depends on the case of the prediction made by the BTB and its corresponding classification. 

### GShare (GHR depth)
| GHR / PHT | CoreMark/MHz | Mispredicts | Fmax est (MHz) |
|---|---|---|---|
| NONE | 3.134 | 134,975 | 193.4 |
| 8 / 256 | 3.554 | 86,823 | 184.4 |
| 10 / 1K | 3.709 | 73,197 | 190.3 |
| 12 / 4K | 3.978 | 52,442 | 188.7 |
| 13 / 8K | 4.148 | 40,888 | 188.1 |
| 14 / 16K | 4.275 | 32,908 | 192.1 |
| 15 / 32K | 4.377 | 27,039 | 196.1 |
| 16 / 64K | 4.449 | 22,882 | 183.1 |
| 17 / 128K | 4.479 | 21,199 | 185.4 |
| 18 / 256K | 4.505 | 19,922 | 184.8 |

### Tagged predictor (`ENABLE_TAGE`)
`ENABLE_TAGE` replaces the GShare table with a small base table plus tagged tables indexed with increasing lengths of global history (6, 18 and 48 branches by default). The longest history whose tag matches decides the direction. Every table is distributed RAM, so the predictor uses no block RAM. Rows and expected tags are formed beside the fetch request, the tables are read and compared in the response cycle, and the staging cycle sees only a registered direction. Data a whole fetch window shares for training waits in a small table indexed by fetch window number, so an instruction carries only the window number and a 3-bit tag.

The table above is from the sweep; the rows below are a separate series with newer compiler flags, a 4 KiB D$ and BTB 128 (10 iterations, one high-effort run each), and are not comparable with it.

| Predictor | CoreMark/MHz | Mispredicts | Fmax est (MHz) | LUTs | BRAMs |
|---|---|---|---|---|---|
| GShare 18 / 256K | 4.639 | 18,964 | 187.2 | 16,606 | 47 |
| Tagged 3x512, 2K base | 4.811 | 10,674 | 184.8 | 18,011 | 7 |
| Tagged 3x256, 2K base | 4.750 | 13,727 | 197.1 | 17,360 | 7 |
| Tagged 3x256, 2K base, early byte/half forward (default until 2026-12-22) | 5.003 | 13,933 | 195.3 | 17,629 | 7 |

`ENABLE_EARLY_SUBWORD_FORWARD` extends the early word forward to byte and halfword loads, so any D$ hit can feed a waiting instruction in the cycle its response arrives. On Embench-IoT (-O2, Cortex-M4 = 1.00 per MHz) GShare 18 scores 1.283, the tagged 3x256 predictor alone 1.279, and both together 1.326.

Provider and alternate are derived when a branch trains, and the prediction is the longest match that is not a new, unproven entry. This costs about 0.1% of CoreMark/MHz against looking one match further, and shortens the response cycle. RAS targets and snapshots sit in tables indexed by the same window number.

### BTB
| BTB entries | CoreMark/MHz | Mispredicts | Fmax est (MHz) |
|---|---|---|---|
| NONE | 4.229 | 27,095 | 189.8 |
| 32 | 4.270 | 32,170 | 186.6 |
| 64 | 4.275 | 32,908 | 192.1 |
| 128 | 4.275 | 33,226 | 189.5 |
| 256 | 4.288 | 33,214 | 182.4 |
| 512 | 4.285 | 33,519 | 181.7 |

### RAS
| RAS depth | CoreMark/MHz | Mispredicts | Fmax est (MHz) |
|---|---|---|---|
| NONE | 4.225 | 35,541 | 200.2 |
| 4 | 4.275 | 32,908 | 192.1 |
| 8 | 4.275 | 32,908 | 190.7 |
| 16 | 4.275 | 32,908 | 193.6 |

### Fetch FIFO
| FIFO depth | CoreMark/MHz | Mispredicts | Fmax est (MHz) |
|---|---|---|---|
| 4 | 3.636 | 27,280 | 177.5 |
| 8 | 4.275 | 32,908 | 192.1 |
| 16 | 4.223 | 37,511 | 178.3 |
| 32 | 4.212 | 38,356 | 181.3 |

## Producer Tracking

## Decode and Issue

## Backend Behavior

## Integer Lanes

## Multiplier Design

## Divider Design

## Memory Lanes and LSU
Floating Point Support Under Construction
Rationale for single lane

## Cache Design and Crossbar
The default caches stream over one external bus that may hold several transactions (up to `MEMORY_OUTSTANDING`). Responses must return in request order. A memory that takes one request at a time still works by holding `mem_req_ready` low.

- **D$ (`DCache.sv`):** write-through, one or two ways. A missed load is answered by the first word back, and hits are served while the rest of the line arrives. A store writes the array only on a hit, so a store miss evicts nothing.
- **Store port (`LoadStoreUnitSplit.sv`):** stores use the D$ RAM's second port, so a queued store and a direct load go in the same cycle. If both touch the same word, the load is resent.
- **I$ (`ICache.sv`):** direct-mapped. After a miss the next line is prefetched while hits continue. Valid bits sit in the tag RAM and are cleared by a sweep after reset and FENCE.I.

The store port is chosen automatically for one memory lane with caches and `ENABLE_LSU_DIRECT_SEND`; `LoadStoreUnit.sv` serves every other setting.

## Atomic Microcode
Under Construction

## Serial Lanes

## Floating Point Lanes
Under Construction

## Writeback

## Register Files and XOR

## Trap Handling

## Performance

## Configuration Guide

## Memory Lanes
Memory operations, in particular loads, must be handled differently than most other instructions due to their variable latency nature. Given that the pipeline design is strictly in order, an instruction dependent on load data MUST stall itself and everything younger to prevent correctness issues. There is no replay mechanism to otherwise repair an instruction if it were to continue past its operand selection stage missing its dependency data. Additionally, even in the case where a load does not have any immediate dependencies on its result, it still must stall the pipeline to maintain in-order semantics before it commits to the register file. No younger instruction may commit to the register file until the load has completed and commit entirely. Without this, unintentional WAW among other correctness issues are possible, corrupting the register file state and breaking flush recovery. Given these invariants, the memory architecture must satisfy them in a way that preserves correctness while also minimizing backend stall cycles.

The following design was arrived at, meeting the intended goals outlined above. Memory lanes consist of two blocks, the lane itself and the LSU. Memory lanes are unrolled like other lanes by EXECUTION_UNROLL, and stall globally under the same conditions other lanes do. A "lane" serves to maintain pipeline ordering, serve as a forwarding reference to other lanes and itself, pass forward results, and check into the register file. A single LSU sits above all memory lanes, to which they check desired operations into. The LSU arbitrates in the case of multiple memory lanes and maintains age ordering over its single bus. The LSU receives results from the response bus and checks them back into the corresponding memory lane slots that issued the request. Importantly, the LSU maintains a concept of pipeline motion, and thus the pipeline may step forward while memory operations are pending. The LSU maintains the index of the outgoing instruction and checks it into the lane index adjusted for pipeline motion. This serves as a sort of "pass and catch" mechanism, where the instructions "pass" to the LSU, flow forward without causing stalls while waiting, and "catch" the result at a later index, avoiding stalls in the ideal case. However, as painfully obvious in CPU architecture, the ideal case is not the only case. 

Stalls are still possible in several scenarios. Primarily, stalls will occur on load use dependencies. If a younger instruction is dependent on a load, it is still considered valid by the issuer regardless of the status of the load data. However, once in the operand selection stage of the backend, the pipeline will stall if the load data is not ready. This means the memory lane will freeze and the load instruction will maintain its lane and index. Similar to the iterating units present on integer lanes, the operand selection stage looks at a ready bit from its dependency index of the memory lane. This bit is indistinguishable from the one used by iterating units to dictate operand readiness. A useful analogy is that every stage of a memory lane is an iterating unit. The LSU continues to await a response and process instructions while the pipeline is stalled, and continues to check them into lane slots as results appear. 

The other possibility of a stall is a memory operation reaching the iteration point without a valid result. In this case, the pipeline will globally stall until the LSU checks in a result. This maintains ordering, which is a primary correctness concern.


BackendTop connects the issuer packet arrays to the configured integer and memory lanes and their shared integer file. LoadStoreUnit queues one request per registered memory forwarding point per lane. On pipeline advance it appends the AGU candidates in issue-age order, before the same-cycle redirect squash is known. Candidates killed by that redirect are counted into a registered squash count, never sent, and retracted from the tail on the next edge; they are always the youngest entries. Its 32-bit bus can issue one request per cycle and requires one response per load or store, strictly in request order. The bus peer must discard outstanding transfers on reset. The LSU keeps the owner until the response handshake. That lane captures the result in its oldest unfinished slot, including during a stall. Consumers forward from the registered slot on the following cycle. System (Core/SystemTop.sv): CoreTop plus a data-side Crossbar, a small CLINT and RAM, all in Core/Peripherals.
- Address map: the CLINT occupies [0, 0x100) and a register-only UART occupies [0x100, `RAM_BASE` = 0x200). RAM spans [0x200, `MAX_MEMORY_ADDRESS`].
- UART registers (word offsets, low byte used): TX_DATA 0x00 (write-only byte buffer), TX_BUSY 0x04 (read-only, tied low), RX_DATA 0x08 (read-only byte buffer), RX_READY 0x0C (read-only, registered, cleared by reading RX_DATA). There is no serial hardware yet, so nothing sets RX_READY or loads RX_DATA.
- The bus has no error response. Misaligned and above-range data accesses never reach it architecturally (the AGU traps them); as a safeguard the crossbar performs no access for them.
- `RESET_VECTOR` = `RAM_BASE`.
- Instructions and data share the RAM. CoreTop exports a fetch port (`fetch_request`/`fetch_address` out, `fetch_data`/`fetch_valid` in, one-cycle response), and the Crossbar arbitrates it with the data bus, data first.
- The RAM is word-interleaved into 4 single-port banks (the next power of two at or above the 3-word fetch window), so a fetch loses only when the data access hits one of the banks it needs. A denied fetch returns `fetch_valid = 0` and Fetch re-requests.
- Fetch words outside the RAM read zero, which decodes as ILLEGAL.
- SystemTop's `HEX_FILE` loads the RAM; its word 0 is 0x200.
- The frontend's InstructionMemory is no longer instantiated; tests that used it via FetchTop need a memory model.
- CLINT registers use ACLINT semantics at compacted offsets: msip 0x00, mtimecmp 0x08/0x0C, mtime 0x10/0x14.
- mtimecmp resets to all ones, so the timer cannot fire until it is programmed.
- mtime feeds the time/timeh CSRs.
- The CLINT timer and software levels drive mip.MTIP and mip.MSIP directly, so they follow spec level semantics: they stay pending until software writes mtimecmp or msip, and trap entry does not clear them. A rising edge of `external_interrupt` becomes an INT_EXTERNAL pulse that sets the sticky mip.MEIP, which trap entry clears.

Memory model: the bus never reports errors; it only adds latency, and responses return in request order. Every memory trap is detected in the AGU: misaligned for the access size, or a word above `MAX_MEMORY_ADDRESS`. A faulting request is enqueued as a marker; at the LSU send head, once nothing older is outstanding, it completes its slot with an error and locks the LSU (nothing younger is sent). The memory lane classifies the trap at writeback from its own size and offset (misaligned load/store, else load/store access fault), and the writeback `trap` flushes the LSU. Stores are posted: a store's slot completes when it enters the LSU, and its response is ignored. Any other trap leaves queued (retired) stores draining, and FENCE/FENCE.I wait at writeback until the LSU is empty. A registered full flag stalls the backend when the queue cannot take another group. Check-ins are blocked for 3 cycles after a trap. See the [stall and redirect protocol](Core/STALL_AND_REDIRECT.md). Each writeback port corresponds to one original issue slot, selected by the registered instruction age. The writeback trap clears every backend valid bit, and the skid cycle recovers the frontend to the trap target.

## Integer Lanes
![IntegerLane](Docs/IntegerLane.png)

## Multiplier Design
Since 2026-12-23 `Multiplier.sv` is a radix-4 Booth multiplier in two steps, without DSPs. Step 1 forms 17 rows, adds them in pairs on carry chains, applies one 3:2 pass and registers 6 rows. Step 2 reduces them to 2 with three 3:2 passes and does one 64-bit add. Latency is the same as before and the area is lower. The text and table below describe the earlier radix-2 design.

The earlier implementation used a pipelined radix-2 carry-save partial Wallace tree multiplier. Radix-2 refers to the number of operand bits corresponding to a generated partial product. A radix-4 partial product constructor would generate a partial product for every 2 bits, while radix-2 generates a partial product every 1 bit. Carry-save refers to the method by which partial products are reduced to lower carry propagation. A carry-save multiplier uses the identity ``X + Y + Z`` = ``S + C``, where S is ``X ⊕ Y ⊕ X`` and C is the carry vector. Done over every set of 3 partial products, this method reduces the product list in parallel by a factor of 1.5. This allows carry dependencies otherwise evaluated in rippling fashion to be calculated in smaller, parallel batches. A Wallace tree refers to the reptation of a reduction operation (such as carry-save) until the product is the sum of 2 remaining vectors. While similar in concept, this design does not use a full Wallace tree, rather opting for reduction until 4 vectors remain. 

The final configuration was arrived at empirically through evaluating several parameters and architecture variants. Notably, the additional routing and selection logic associated with radix-4 lost on timing compared to every tested radix-2 configuration. Additionally, the reduction to 2 vectors traditionally used by a Wallace tree lost to a 4-vector reduction. This is likely because FPGAs have quite efficient adders in comparison to general logic. The logic from the extra reduction tree nodes created sufficient routing, congestion, and LUT delay to be greater than the time saved by the reduced carry chain. The final configuration best distributed the critical path over the reduction/product generation stage and the addition stage, closing at 231.4MHz. More or less compression stages distributed critical path less evenly, thus performing worse post synthesis. 

Note: The design has moved compressions around a bit since these were run.

| Radix | Compressions | Final Vectors | Fmax | Period | LUTs | FFs |
|---|---|---|---|---|---|---|
| Radix-2 | 8 | 2 | 169.5 MHz | 5.900 ns | 1,639 | 219 |
| Radix-2 | 7 | 3 | 182.0 MHz | 5.496 ns | 1,637 | 252 |
| **Radix-2** | **6** | **4** | **231.4 MHz** | **4.321 ns** | **1,552** | **285** |
| Radix-2 | 5 | 6 | 188.4 MHz | 5.308 ns | 1,549 | 348 |

In-core note (2026-11-22, revised 2026-11-23): inside CoreTop at 5 ns, step 1 now stops after 4 compressions and registers 8 vectors; the fifth and sixth compressions (8 to 6 to 4) run ahead of the final adder in step 2. The table above is the standalone study and is unchanged.

To handle signedness and RISC-V specific writeback needs, 3 compensation vectors are injected into the initial partial product pool. They are compressed by the partial Wallace tree like other vectors and are not treated differently. The compensation vectors are either 0 or a bitwise inversion of the 2 initial input operands. The third vector consists of the remaining ones that need to be added to the inverted compensation vectors to form a 2's compliment result. In total, the full pool of vectors consists of 32 shift-derived partial products and 3 signedness compensation vectors. 

## Divider Design
(needs update, design has now changed)

`Divider.sv` reuses one digit step every cycle and skips the leading zero nibbles of the dividend. Only one divide is ever in progress, so unrolled stages never overlapped work. `DIVIDER_AUTO_PIPE` is the quotient bits per cycle: 1, 2 or 4. The text and table below describe the earlier unrolled divider, removed on 2026-12-23.

The divider implementation, kindly one-shotted by GPT-6 Astra, uses an "auto-pipelined" radix-2^x restorative division algorithm with parallel trial subtraction. Radix, similar to the multiplier, specifies the number of operand bits corresponding to a generated division step. Restorative refers to a section of the algorithm where the new remainder (the main chaining dependency) is calculated. A restoring implementation discards a subtraction result if it is negative, retaining the previous shifted remainder, while a non-restoring implementation retains the negative result and compensates for it by adding the divisor during the next iteration instead of subtracting it. 

The design is "auto-pipelined", referring to its parameterizable pipeline distribution. A top-level parameter at compile time decides where in the overall combinational cycle to inject registers. This serves three purposes: First, it helps in development by allowing for less manual rewriting of RTL while arriving at an optimally timed result. Second, it can be used during compile time depending on the desired configuration to insert more or less stages based on how aggressive the frequency requirements are. For example, a divider in a dual-issue configuration may only need to meet 200 MHz, thus allowing for total pipeline register count and cycle latency to be reduced in comparison to, say, a 260 MHz single-issue configuration. Third, it allows for advanced users to manually adjust the pipelining requirements at compile time to accomplish individual goals, custom requirements, or hardware specific optimizations. Together, these factors make a strong case for auto-pipelining implementations of any module when possible in highly configurable designs. Stage Formula: ``STAGES = ((32 + AUTO_PIPE - 1) / AUTO_PIPE) + 2`` Radix Formula: ``RADIX = 2^AUTO_PIPE``

There is no clear winner for which configuration is optimal for Anvil-Core. This would depend on target frequency as well as division instruction frequency. The radix-4 implementation achieves a higher fmax, albeit at the cost of additional divider latency and thus pipeline stalling. The radix-8 implementation, while slower, is typically still above target frequency for Anvil-Core. Thus, the relatively slower frequency does not become part of the overall critical path. This takes frequency out of the equation of most optimal implementation, and thus only the quantity of stages and utilization needs to be considered. The default configuration uses Radix-8 on the premise that it provides strictly better IPC. However, it may be easily swapped for radix-8 on more constrained systems. 

Below are synthesis numbers for several selected configurations:

| Radix | Stages | Fmax | Period | LUTs | FFs |
|---|---|---|---|---|---|
| Radix-4 | 18 | 246.9 MHz | 4.050 ns | 1,863 | 1,477 |
| Radix-8 | 13 | 220.3 MHz | 4.540 ns | 2,826 | 2,090 |
| Radix-16 | 10 | 201.4 MHz | 4.966 ns | 4,627 | 3,526 |


## Frontend timing across parameter sets

Implementation note: from 2026-11-22, Synthesis/Scripts flows run `phys_opt_design -directive AggressiveFanoutOpt` after placement. Runs before that date used opt/place/route only. Treat later frontend runs as a separate series from the rows below.

Note: These numbers are out of context and representative, not authoritative

```bash
create_clock -name frontend_clk -period 2.500 [get_ports clk]
set late_controls [get_ports {stall redirect_taken redirect_pc[*]}]
set_input_delay -clock frontend_clk -max 3.250 $late_controls # Dual Issue
set_input_delay -clock frontend_clk -max 2.500 $late_controls # Single Issue
set_input_delay -clock frontend_clk -min 2.000 $late_controls
set_input_delay -clock frontend_clk -max 1.000 [get_ports {reset serial_active}]
set_input_delay -clock frontend_clk -min 1.000 [get_ports reset]
set_input_delay -clock frontend_clk -min 0.500 [get_ports serial_active]
set_output_delay -clock frontend_clk -max 0.000 [all_outputs]
set_output_delay -clock frontend_clk -min 0.000 [all_outputs]
```

| ISA | Issue Width | FIFO Words | Cache Line Words | Lanes | Frequency (MHz) | Period (ns) | LUTs | FFs |
|---|---|---|---|---|---|---|---|---|
| RV32IMAFC | 2 | 8 | 2 | 5 | 226.96 | 4.406 | 5,337 | 2,276 |
| RV32IMC | 2 | 8 | 2 | 4 | 231.00 | 4.329 | 4,721 | 2,025 |
| RV32IC | 2 | 8 | 2 | 4 | 223.76 | 4.469 | 4,737 | 2,019 |
| RV32IMAFC | 1 | 8 | 1 | 4 | 274.65 | 3.641 | 2,045 | 1,427 |
| RV32IMC | 1 | 8 | 1 | 3 | 283.61 | 3.526 | 1,831 | 1,314 |
| RV32IC | 1 | 8 | 1 | 3 | 279.25 | 3.581 | 1,821 | 1,310 |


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

| # | Configuration | Changes vs baseline | Stages | CoreMark/MHz | vs baseline | IPC | Verified |
|---|---|---|---|---|---|---|---|
| 1 | Baseline | - | 11 | 3.586 |  | 0.929 | PASS |
| 2 | Scalar | `ISSUE_WIDTH=1` `INTEGER_LANES={1111}` | 11 | 2.847 | -20.6% | 0.738 | PASS |
| 3 | Symmetric lanes | `INTEGER_LANES={1111, 1111}` | 11 | 3.586 | +0.0% | 0.929 | PASS |
| 4 | Three integer lanes | `INTEGER_LANES={1111, 0011, 0011}` | 11 | 3.586 | +0.0% | 0.929 | PASS |
| 5 | Single branch unit | `INTEGER_LANES={1111, 0001}` | 11 | 3.583 | -0.1% | 0.929 | PASS |
| 6 | Unroll 1 | `EXECUTION_UNROLL=1` | 9 | 3.050 | -14.9% | 0.791 | PASS |
| 7 | Unroll 2 | `EXECUTION_UNROLL=2` | 10 | 3.581 | -0.1% | 0.928 | PASS |
| 8 | Unroll 6 | `EXECUTION_UNROLL=6` | 14 | 3.586 | +0.0% | 0.929 | PASS |
| 9 | Unroll 10 | `EXECUTION_UNROLL=10` | 18 | 3.586 | +0.0% | 0.929 | PASS |
| 10 | No ALU bypass | `ENABLE_BYPASS=0` `ENABLE_SHIFT_BYPASS=0` | 11 | 2.947 | -17.8% | 0.764 | PASS |
| 11 | No shift bypass | `ENABLE_SHIFT_BYPASS=0` | 11 | 3.313 | -7.6% | 0.858 | PASS |
| 12 | RV32IC (no M) | `SUPPORT_MUL=0` `SUPPORT_DIV=0` | 11 | 1.012 | -71.8% | 0.704 | PASS |
| 13 | 1-word fetch | `FETCH_WORDS=1` | 11 | 3.069 | -14.4% | 0.796 | PASS |
| 14 | Fetch FIFO 4 | `FETCH_FIFO_WORDS=4` | 11 | 3.108 | -13.3% | 0.805 | PASS |
| 15 | Fetch FIFO 16 | `FETCH_FIFO_WORDS=16` | 11 | 3.521 | -1.8% | 0.912 | PASS |
| 16 | Static prediction | `ENABLE_GSHARE=0` `ENABLE_SQUASHED_TRAINING=0` | 11 | 3.161 | -11.9% | 0.819 | PASS |
| 17 | Large GShare | `GSHARE_GHR_DEPTH=12` `GSHARE_PHT_DEPTH=4096` | 11 | 4.059 | +13.2% | 1.052 | PASS |
| 18 | No squashed training | `ENABLE_SQUASHED_TRAINING=0` | 11 | 3.407 | -5.0% | 0.883 | PASS |
| 19 | No RAS | `ENABLE_RAS=0` `ENABLE_RAS_REPAIR=0` | 11 | 3.562 | -0.7% | 0.923 | PASS |
| 20 | No BTB | `ENABLE_BTB=0` | 11 | 3.548 | -1.1% | 0.919 | PASS |
| 21 | Minimal | `ISSUE_WIDTH=1` `EXECUTION_UNROLL=1` `INTEGER_LANES={0011}` `ENABLE_BYPASS=0` `ENABLE_SHIFT_BYPASS=0` `SUPPORT_MUL=0` `SUPPORT_DIV=0` `FETCH_WORDS=1` `FETCH_FIFO_WORDS=4` `ENABLE_GSHARE=0` `ENABLE_SQUASHED_TRAINING=0` `ENABLE_RAS=0` `ENABLE_RAS_REPAIR=0` `ENABLE_BTB=0` | 9 | 0.669 | -81.3% | 0.466 | PASS |
| 22 | Maximal | `INTEGER_LANES={1111, 1111, 0011}` `DIVIDER_AUTO_PIPE=4` `FETCH_FIFO_WORDS=16` `GSHARE_GHR_DEPTH=12` `GSHARE_PHT_DEPTH=4096` `RAS_DEPTH=16` `BTB_ENTRIES=256` | 11 | 3.992 | +11.3% | 1.034 | PASS |

