package Parameters;

    // ------------------------------------------------------------ Pipeline

    // How many instructions may issue per cycle (Max: 2)
    parameter unsigned ISSUE_WIDTH = 2;
    // How many pipeline stages the backend unrolls to (Min: 1, Max: 10)
    parameter unsigned EXECUTION_UNROLL = 2;
    // Enables ALU direct bypass to operand selection (add, sub, xor, or, and)
    parameter bit ENABLE_BYPASS = 1;
    // Enables shift bypass to operand selection (needs ENABLE_BYPASS)
    parameter bit ENABLE_SHIFT_BYPASS = 1;
    // Enables compare bypass to operand selection (needs ENABLE_BYPASS)
    parameter bit ENABLE_COMPARE_BYPASS = 0;
    // Enables same-group ALU -> ALU bypass. Critical Path! (needs ENABLE_BYPASS)
    parameter bit ENABLE_SLICE_BYPASS = 0;

    // ------------------------------------------------------------ ISA support

    // Enables the core to support RISCV multiply instructions
    parameter bit SUPPORT_MUL = 1;
    // Enables the core to support RISCV divide instructions
    parameter bit SUPPORT_DIV = 1;
    // Enables the core to support RISCV floating point instructions
    parameter bit SUPPORT_FLOAT = 0;
    // Enables the core to support RISCV atomic instructions
    parameter bit SUPPORT_ATOMIC = 0;

    // ------------------------------------------------------------ Execution lanes
    // Physical lane order: serial (lane 0), integer, memory, floating.

    // How many integer lanes the backend instantiates
    parameter unsigned INTEGER_LANE_COUNT = 2;
    // Per integer lane capability mask [3:0] = {DIV, MUL, BRU, ALU}
    parameter logic [3:0] INTEGER_LANE_CAPABILITIES [(INTEGER_LANE_COUNT > 0 ? INTEGER_LANE_COUNT : 1)] = '{
        4'b1111,
        4'b0011
    };
    // How many memory lanes the backend instantiates (Max: 1)
    parameter unsigned MEMORY_LANE_COUNT = 1;
    // Per memory lane capability mask [2:0] = {FLOAT, ATOMIC, MEMORY}
    parameter logic [2:0] MEMORY_LANE_CAPABILITIES [(MEMORY_LANE_COUNT > 0 ? MEMORY_LANE_COUNT : 1)] = '{
        3'b001
    };
    // How many floating point lanes the backend instantiates
    parameter unsigned FLOATING_LANE_COUNT = 0;
    // Per floating lane capability mask [1:0] = {CONVERSION, FLOAT}
    parameter logic [1:0] FLOATING_LANE_CAPABILITIES [(FLOATING_LANE_COUNT > 0 ? FLOATING_LANE_COUNT : 1)] = '{
        2'b11
    };
    // Quotient bits the divider resolves per stage (radix 2^N, range 1..4)
    parameter unsigned DIVIDER_AUTO_PIPE = 2;
    // Reuses one divider step instead of unrolling them and skips the dividend's
    // leading zero nibbles (DividerIterative.sv; needs DIVIDER_AUTO_PIPE 1, 2 or 4)
    parameter bit ENABLE_ITERATIVE_DIVIDER = 1;
    // FP loads forward to FP consumers only from the register file
    parameter bit FP_LOAD_RF_ONLY = 0; // need to use this when designing memory/float lanes and their ports

    // Memory slots store loads already formatted (byte shift, extension) instead
    // of formatting them at every reader (needs both early load forwards)
    parameter bit ENABLE_FORMATTED_LOADS = 1;

    // ------------------------------------------------------------ Fetch

    // The number of words the prefetcher may receive per cycle
    parameter unsigned FETCH_WORDS = 2; // prev cache_line_words
    // The number of words the prefetcher may store in its FIFO
    parameter unsigned FETCH_FIFO_WORDS = 8;

    // An empty FIFO passes the committing window straight to the serve registers
    // (one cycle less after every redirect or fetch gap)
    parameter bit ENABLE_FIFO_BYPASS = 1;

    // Shorter fetch paths, cycle-identical: the cache row after the fetch address
    // is formed per next-PC source instead of behind their mux, the BTB looks a
    // redirect up on its own port, the RAS push value is selected not added, and
    // with ENABLE_STREAM_ICACHE the length/branch predecode is stored in the I$
    parameter bit ENABLE_FAST_FETCH = 1;

    // ------------------------------------------------------------ Branch prediction

    // Enables the GShare conditional branch predictor
    parameter bit ENABLE_GSHARE = 1;
    // GShare global history length in branches; the PHT has 2^GSHARE_GHR_DEPTH
    // entries (the index is the PC XOR the full history)
    parameter unsigned GSHARE_GHR_DEPTH = 18;
    // GShare PHT in block RAM (synchronous reads, read with the fetch request);
    // 0 = distributed (LUT) RAM with asynchronous reads
    parameter bit GSHARE_PHT_BRAM = 1;
    // Enables GShare training on branches squashed by an older redirect
    parameter bit ENABLE_SQUASHED_TRAINING = 1; // 1 is better here trust

    // Replaces GShare's table with the tagged predictor (Tage.sv): a base table
    // plus tagged tables of increasing history length, all distributed RAM.
    // Needs ENABLE_GSHARE (shared training path); GHR_DEPTH and PHT_BRAM unused
    parameter bit ENABLE_TAGE = 1;
    // The same predictor with a shorter lookup path (TageFast.sv): training data
    // is derived at training, and the prediction is the longest match that is not a
    // new, unproven entry
    parameter bit ENABLE_FAST_TAGE = 1;
    // Tagged tables, and each one's history length in branches (increasing)
    parameter unsigned TAGE_TABLES = 3;
    parameter int unsigned TAGE_HISTORY [TAGE_TABLES] = '{6, 18, 48};
    // Entries per tagged table and in the base table (powers of two)
    parameter unsigned TAGE_ENTRIES = 256;
    parameter unsigned TAGE_BASE_ENTRIES = 2048;
    // Tag bits per tagged entry
    parameter unsigned TAGE_TAG_WIDTH = 9;

    // Enables the return address stack: predicts JALR/C.JR returns at fetch
    parameter bit ENABLE_RAS = 1;
    // RAS entry count (power of two >= 2)
    parameter unsigned RAS_DEPTH = 4;
    // Enables RAS repair: a backend redirect restores the RAS pointer/count each
    // window carried from before its update (needs ENABLE_RAS)
    parameter bit ENABLE_RAS_REPAIR = 1;

    // Enables the branch target buffer: steers fetch to a taken branch's target
    // from the window address; the prediction stage verifies it
    parameter bit ENABLE_BTB = 1;
    // BTB entry count (power of two >= 2)
    parameter unsigned BTB_ENTRIES = 128;

    // ------------------------------------------------------------ Memory system

    // Enables LSU direct send: an idle LSU sends a load straight from the AGU in
    // its execute cycle instead of from the queue a cycle later
    parameter bit ENABLE_LSU_DIRECT_SEND = 1; // Single memory lane only (off automatically on 2+)
    // Enables the early word forward: a word load's raw bus response is
    // forwarded to consumers the cycle it arrives (one cycle lower load-use
    // latency). Byte/half loads still forward from the slot a cycle later.
    // Puts BRAM/device read data -> crossbar mux -> consumer operand mux on
    // one path. Critical Path!
    parameter bit ENABLE_EARLY_WORD_FORWARD = 1; // 3.059 -> 2.84 CoreMark
    // Extends the early word forward to byte/half loads: the raw response is
    // byte-selected and sign-filled ahead of the consumer operand mux (one to two
    // LUT levels more on that path). Critical Path! (needs ENABLE_EARLY_WORD_FORWARD)
    parameter bit ENABLE_EARLY_SUBWORD_FORWARD = 1;

    // ------------------------------------------------------------ Caches
    // Memory mode:
    //   0  bare BRAM: one initialized RAM of MAX_MEMORY_ADDRESS + 1 bytes, no
    //      caches. Drop-in FPGA build.
    //   1  cached: I$/D$ and one external memory bus out of SystemTop, no RAM
    //      instantiated. MAX_MEMORY_ADDRESS only sets the AGU fault bound.

    // Enables the instruction and data caches together (no per-cache switch).
    // 1: address[31] = 0 is cached external memory (I$ and D$, each with one
    // external 32-bit bus); address[31] = 1 is uncached device memory/flash.
    // 0: the current tightly coupled RAM and Crossbar, unchanged
    parameter bit ENABLE_CACHES = 1;
    // Instruction cache capacity in bytes (power of two)
    parameter unsigned ICACHE_BYTES = 16384;
    // Data cache capacity in bytes (power of two)
    parameter unsigned DCACHE_BYTES = 8192;
    // Line size in words for both caches (power of two, >= FETCH_WORDS + 1)
    parameter unsigned CACHE_LINE_WORDS = 8;
    // D$ store FIFO entries (write-through: every RAM-half store, drained to
    // memory in the background, completely on FENCE/FENCE.I and before refills)
    parameter unsigned STORE_FIFO_DEPTH = 4;

    // Lets the external bus carry several transactions (PipelinedCrossbar.sv)
    parameter bit ENABLE_PIPELINED_BUS = 1;
    // Transactions in flight with ENABLE_PIPELINED_BUS (power of two)
    parameter unsigned MEMORY_OUTSTANDING = 8;
    // Streaming instruction cache: keeps serving hits while it prefetches the
    // next line (ICacheStream.sv)
    parameter bit ENABLE_STREAM_ICACHE = 1;
    // Prefetches the line after a missed one (needs ENABLE_STREAM_ICACHE)
    parameter bit ENABLE_ICACHE_PREFETCH = 1;
    // Stores use the data cache's second RAM port, so a queued store and a load
    // go in the same cycle (LoadStoreUnitSplit.sv). Off automatically without
    // ENABLE_CACHES, ENABLE_STREAM_DCACHE, ENABLE_LSU_DIRECT_SEND and one memory lane
    parameter bit ENABLE_STORE_PORT = 1;
    // Streaming data cache: missed word first, hits under a refill (DCacheStream.sv)
    parameter bit ENABLE_STREAM_DCACHE = 1;
    // Data cache ways, 1 or 2 (needs ENABLE_STREAM_DCACHE)
    parameter unsigned DCACHE_WAYS = 2;

    // ------------------------------------------------------------ Address map
    // RAM in [0, MAX_MEMORY_ADDRESS]; devices where address[31] = 1 (CLINT at
    // 0x8000_0000, UART at 0x8000_0100). Fetch PCs stay trimmed to the RAM.

    // PC fetched out of reset
    parameter logic [31:0] RESET_VECTOR = 32'h0000_0000;
    // Last valid RAM address (below 0x8000_0000); a lower-half access above it
    // faults in the AGU
    parameter logic [31:0] MAX_MEMORY_ADDRESS = 32'h0000_FFFF;

endpackage

