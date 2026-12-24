// Shared constants only. Raw settings are deliberately not imported/re-exported.
package DerivedParameters;
    localparam int unsigned MEMORY_ADDRESS_BITS =
        $clog2({1'b0, Parameters::MAX_MEMORY_ADDRESS} + 33'd1);
    // The whole 32-bit space is never memory: the upper half holds devices.
    // Kept as a constant 0 so the wrap/range hardware it guards stays in.
    localparam bit FULL_ADDRESS_SPACE = 1'b0;
    localparam int unsigned FETCH_PC_WIDTH = MEMORY_ADDRESS_BITS > 0 ? MEMORY_ADDRESS_BITS : 1;
    typedef logic [FETCH_PC_WIDTH-1:0] fetch_pc_t;
    // The I$ bank row after a fetch address's.
    localparam int unsigned FETCH_ROW_SHIFT = 2 + $clog2(Parameters::FETCH_WORDS + 1);
    function automatic logic [31:0] fetch_row_after(input logic [31:0] pc);
        return (32'(fetch_pc_t'(pc)) >> FETCH_ROW_SHIFT) + 32'd1;
    endfunction

    typedef logic [3:0] integer_caps_t [(Parameters::INTEGER_LANE_COUNT > 0 ? Parameters::INTEGER_LANE_COUNT : 1)];
    function automatic integer_caps_t build_integer_caps();
        integer_caps_t caps;
        caps = '{default: '0};
        for (int lane = 0; lane < Parameters::INTEGER_LANE_COUNT; lane++)
            caps[lane] = Parameters::INTEGER_LANE_CAPABILITIES[lane] & {(Parameters::SUPPORT_DIV != 0), (Parameters::SUPPORT_MUL != 0), 2'b11};
        return caps;
    endfunction
    localparam integer_caps_t EFFECTIVE_INTEGER_CAPS = build_integer_caps();
    // Slice bypass: only with dual issue and ALUs on integer lanes 1 and 2.
    // Two same-group ALU ops then always allocate older -> lane 1 (upper),
    // younger -> lane 2 (lower) (Issuer: lowest free lane, oldest first).
    localparam bit SLICE_BYPASS_ON = Parameters::ENABLE_SLICE_BYPASS &&
        Parameters::ISSUE_WIDTH == 2 && Parameters::INTEGER_LANE_COUNT >= 2 &&
        EFFECTIVE_INTEGER_CAPS[0][0] &&
        EFFECTIVE_INTEGER_CAPS[Parameters::INTEGER_LANE_COUNT >= 2 ? 1 : 0][0];

    // Stores on the data cache's second port: only where every piece exists.
    localparam bit STORE_PORT_ON = Parameters::ENABLE_CACHES &&
        Parameters::ENABLE_LSU_DIRECT_SEND && Parameters::MEMORY_LANE_COUNT == 1;

    typedef logic [2:0] memory_caps_t [(Parameters::MEMORY_LANE_COUNT > 0 ? Parameters::MEMORY_LANE_COUNT : 1)];
    function automatic memory_caps_t build_memory_caps();
        memory_caps_t caps;
        caps = '{default: '0};
        for (int lane = 0; lane < Parameters::MEMORY_LANE_COUNT; lane++)
            caps[lane] = Parameters::MEMORY_LANE_CAPABILITIES[lane] & {(Parameters::SUPPORT_FLOAT != 0), (Parameters::SUPPORT_ATOMIC != 0), 1'b1};
        return caps;
    endfunction
    localparam memory_caps_t EFFECTIVE_MEMORY_CAPS = build_memory_caps();

    typedef logic [1:0] floating_caps_t [(Parameters::FLOATING_LANE_COUNT > 0 ? Parameters::FLOATING_LANE_COUNT : 1)];
    function automatic floating_caps_t build_floating_caps();
        floating_caps_t caps;
        caps = '{default: '0};
        for (int lane = 0; lane < Parameters::FLOATING_LANE_COUNT; lane++)
            caps[lane] = Parameters::FLOATING_LANE_CAPABILITIES[lane] & {2{Parameters::SUPPORT_FLOAT != 0}};
        return caps;
    endfunction
    localparam floating_caps_t EFFECTIVE_FLOATING_CAPS = build_floating_caps();

    // Shared derived configuration: compute once, consume with DerivedParameters::NAME.
    // Physical lane order: serial, integer, memory, floating.
    localparam int unsigned SERIAL_LANE_ID = 0;
    localparam int unsigned TOTAL_LANE_COUNT = 1 + Parameters::INTEGER_LANE_COUNT +
        Parameters::MEMORY_LANE_COUNT + Parameters::FLOATING_LANE_COUNT;
    localparam int unsigned UNROLL_WIDTH = (Parameters::EXECUTION_UNROLL > 0) ? $clog2(Parameters::EXECUTION_UNROLL + 1) : 1;
    localparam int unsigned LANE_WIDTH = (TOTAL_LANE_COUNT > 1) ? $clog2(TOTAL_LANE_COUNT) : 1;

    function automatic int unsigned count_integer_lanes(input int unsigned capability_bit);
        int unsigned count;
        count = 0;
        for (int unsigned lane = 0; lane < Parameters::INTEGER_LANE_COUNT; lane++) begin
            count += int'(EFFECTIVE_INTEGER_CAPS[lane][capability_bit]);
        end
        return count;
    endfunction

    function automatic int unsigned count_memory_lanes(input int unsigned capability_bit);
        int unsigned count;
        count = 0;
        for (int unsigned lane = 0; lane < Parameters::MEMORY_LANE_COUNT; lane++) begin
            count += int'(EFFECTIVE_MEMORY_CAPS[lane][capability_bit]);
        end
        return count;
    endfunction

    function automatic int unsigned count_floating_lanes(input int unsigned capability_bit);
        int unsigned count;
        count = 0;
        for (int unsigned lane = 0; lane < Parameters::FLOATING_LANE_COUNT; lane++) begin
            count += int'(EFFECTIVE_FLOATING_CAPS[lane][capability_bit]);
        end
        return count;
    endfunction

    localparam int unsigned BRU_LANE_COUNT = count_integer_lanes(1);

    // Halfword instruction slots in one fetch window.
    localparam int unsigned FETCH_SLOTS = Parameters::FETCH_WORDS * 2;
    localparam int unsigned AGE_WIDTH =(Parameters::ISSUE_WIDTH > 1) ? $clog2(Parameters::ISSUE_WIDTH) : 1;
    // GShare PHT entries: one per history pattern (no separate depth parameter).
    localparam int unsigned GSHARE_PHT_DEPTH = 1 << Parameters::GSHARE_GHR_DEPTH;
    // Fetch windows are numbered; what every instruction of a window shares (RAS
    // state, the predictor's lookup) sits in tables indexed by that number, and
    // the instruction carries only the number. Deep enough for one window per FIFO
    // instruction plus the stages around it, so a live number is never reused.
    localparam int unsigned WINDOW_ID_W = $clog2(Parameters::FETCH_FIFO_WORDS * 2 + 16);
    // Predictor tag carried by each instruction: GShare's PHT index, or with
    // Tage {slot 0 completes the previous window's last halfword, slot}.
    localparam int unsigned PREDICT_TAG_W = !Parameters::ENABLE_GSHARE ? 1 :
        Parameters::ENABLE_TAGE ? 1 + $clog2(FETCH_SLOTS) : Parameters::GSHARE_GHR_DEPTH;
    // Training bus: the tag, with Tage behind the window number.
    localparam int unsigned PHT_INDEX_W = PREDICT_TAG_W +
        (Parameters::ENABLE_GSHARE && Parameters::ENABLE_TAGE ? WINDOW_ID_W : 0);
    // RAS repair: snapshot = {pointer, count} before a window's RAS update;
    // restore = {enable, pop, snapshot}, sent back with a branch redirect.
    localparam bit RAS_REPAIR_ON = Parameters::ENABLE_RAS && Parameters::ENABLE_RAS_REPAIR;
    localparam int unsigned RAS_PTR_W = $clog2(Parameters::RAS_DEPTH > 1 ? Parameters::RAS_DEPTH : 2);
    localparam int unsigned RAS_SNAP_W = RAS_REPAIR_ON ? 2 * RAS_PTR_W + 1 : 1;
    localparam int unsigned RAS_RESTORE_W = RAS_SNAP_W + 2;
    localparam int unsigned UNROLLED_W = $clog2(Parameters::EXECUTION_UNROLL+2) + 1; // extra room bit just in case

    
endpackage
