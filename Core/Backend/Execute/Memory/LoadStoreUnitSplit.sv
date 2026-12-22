// Load/store unit with separate load and store ports (STORE_PORT_ON; one
// memory lane, direct send, DCacheStream). Same lane-side contract, traps,
// squash and locking as LoadStoreUnit.sv; see there. Differences:
// - The queue head goes out as a store (request_store / store_ready) or as a load
//   (request_valid / request_ready). Accepting a store completes it: only loads
//   get responses, in order.
// - A load may be sent directly in the cycle the only queued entry, a store,
//   leaves through the store port. The D$ answers response_miss when both touch
//   the same word, and the load is resent from the queue.
// - An entry is freed when it is sent, so the queue only holds unsent requests.
module LoadStoreUnitSplit
    import Parameters::*;
    import DerivedParameters::*;
(
    input logic clk, reset, advance,
    input logic trap,
    output logic cancel_checkin,
    input logic pending [MEMORY_LANE_COUNT], store [MEMORY_LANE_COUNT],
    input logic fault [MEMORY_LANE_COUNT],
    input logic candidate [MEMORY_LANE_COUNT],
    input logic early_load [MEMORY_LANE_COUNT],
    input logic present [MEMORY_LANE_COUNT],
    input logic [AGE_WIDTH-1:0] age [MEMORY_LANE_COUNT],
    input logic [31:0] address [MEMORY_LANE_COUNT], data [MEMORY_LANE_COUNT],
    input logic [3:0] mask [MEMORY_LANE_COUNT],
    input logic [1:0] size [MEMORY_LANE_COUNT],
    output logic returned [MEMORY_LANE_COUNT],
    output logic [31:0] return_data,
    output logic request_valid, request_write, // loads only: request_write = 0
    output logic request_direct,
    output logic request_store, // store port valid
    input logic store_ready,    // from flops
    output logic [31:0] request_write_address, // queue head address (store, or queued load)
    output logic [31:0] request_direct_address,
    output logic [31:0] request_address, request_data,
    output logic [3:0] request_mask,
    output logic [1:0] request_size,
    input logic request_ready, response_valid,
    input logic response_miss,
    input logic direct_hit, // with a direct request, combinational: it will hit
    input logic [31:0] response_data,
    output logic response_ready,
    output logic full,
    output logic busy
);
    if (MEMORY_LANE_COUNT != 1 || !ENABLE_LSU_DIRECT_SEND) begin : bad_parameters
        $fatal(1, "LoadStoreUnitSplit needs one memory lane and ENABLE_LSU_DIRECT_SEND");
    end
    localparam int DEPTH = EXECUTION_UNROLL + 3;
    localparam int LOCK_CYCLES = 3;
    typedef logic [$clog2(DEPTH)-1:0] Pointer;
    typedef logic [$clog2(DEPTH+1)-1:0] Count;
    typedef struct packed {
        logic store;
        logic [31:0] address, data;
        logic [3:0] mask;
        logic [1:0] size;
    } Request;
    function automatic Pointer next_pointer(Pointer p);
        return int'(p) == DEPTH - 1 ? '0 : p + 1'b1;
    endfunction
    function automatic Pointer last_pointer(Pointer p);
        return p == 0 ? Pointer'(DEPTH - 1) : p - 1'b1;
    endfunction

    Request queue [DEPTH];
    Request head; // queue[send_head]
    Pointer tail, send_head;
    Count unsent, awaiting_response;
    // The youngest entry is dead: its op was squashed (redirect, fault) in the
    // cycle it was enqueued.
    logic squashed_q;
    logic locked;
    logic [1:0] lock_timer;
    logic held_trap;
    wire trap_edge = trap && !held_trap;
    assign cancel_checkin = trap || lock_timer != 0 || locked;

    // Enqueue-then-retract, one lane.
    wire enqueue = advance && !trap && lock_timer == 0 && !locked;
    wire push = enqueue && candidate[0];
    wire squash = push && !pending[0]; // redirect or fault; a faulting request is never pending
    wire Pointer live_tail = squashed_q ? last_pointer(tail) : tail;
    wire Count sendable = unsent - Count'(squashed_q);
    wire Request incoming = '{store[0], address[0], data[0], mask[0], size[0]};
    always_ff @(posedge clk) if (enqueue && present[0]) queue[live_tail] <= incoming;

    // Direct-send settlement, as in LoadStoreUnit.
    logic direct_inflight, direct_kept;
    // Survival and hit are merged ahead of the flop (timing: a returned load
    // feeds forward readiness and the global stall).
    wire direct_keep = direct_kept;
    wire queue_valid = !reset && unsent != Count'(squashed_q) && !direct_keep;
    wire sent_store = request_store && store_ready;

    // Idle for a direct send: nothing sendable besides a store that leaves now,
    // and no response owed after this cycle. A squashed store at the head only
    // makes sendable1_q conservative: nothing else is queued then either.
    logic idle_lock_q, sendable0_q, sendable1_q, awaiting0_q, awaiting1_q;
    wire queue_clears = direct_keep ? sendable1_q :
        sendable0_q || (sendable1_q && head.store && store_ready);
    wire direct_select = idle_lock_q && early_load[0] && queue_clears &&
        (awaiting0_q || (awaiting1_q && response_valid)) && !(queue_valid && !head.store);

    assign request_store = queue_valid && head.store;
    assign request_valid = direct_select || (queue_valid && !head.store);
    assign request_write = 1'b0;
    assign request_direct = direct_select;
    assign request_address = direct_select ? address[0] : head.address;
    assign request_direct_address = address[0];
    assign request_write_address = head.address;
    assign request_data = head.data;
    assign request_mask = head.mask;
    assign request_size = direct_select ? size[0] : head.size;

    wire sent_load = request_valid && request_ready;
    wire sent_direct = sent_load && direct_select;
    wire advance_head = sent_store || (sent_load && !direct_select) || direct_keep;
    wire Pointer next_head = advance_head ? next_pointer(send_head) : send_head;
    always_ff @(posedge clk) begin
        // Same bypass argument as LoadStoreUnit: below full, live_tail meets the
        // next head only when nothing older is unsent. Both outcomes are formed
        // first; whether the head is sent (late) only selects.
        head <= advance_head ?
            (!full && present[0] && live_tail == next_pointer(send_head) ? incoming : queue[next_pointer(send_head)]) :
            (!full && present[0] && live_tail == send_head ? incoming : queue[send_head]);
        direct_inflight <= !reset && sent_direct;
        direct_kept <= !reset && sent_direct && enqueue && pending[0] && direct_hit;
    end

    // Every response is a load's.
    assign response_ready = awaiting_response != 0;
    wire completed = response_valid && response_ready;
    assign returned[0] = direct_kept || (response_valid && !direct_inflight);
    assign return_data = response_data;

    wire Count unsent_next = sendable + Count'(push) - Count'(advance_head);
    wire Count awaiting_next = awaiting_response + Count'(sent_load) - Count'(completed);
    always_ff @(posedge clk) begin
        if (reset) begin
            tail <= '0;
            send_head <= '0;
            unsent <= '0;
            awaiting_response <= '0;
            squashed_q <= 1'b0;
            locked <= 1'b0;
            held_trap <= 1'b0;
            lock_timer <= '0;
            full <= 1'b0;
            busy <= 1'b0;
            idle_lock_q <= 1'b0;
            sendable0_q <= 1'b1;
            sendable1_q <= 1'b0;
            awaiting0_q <= 1'b1;
            awaiting1_q <= 1'b0;
        end else begin
            idle_lock_q <= !trap_edge && lock_timer <= 2'd1 && !locked && !(enqueue && fault[0]);
            // As in LoadStoreUnit: this cycle's squash is not subtracted.
            sendable0_q <= unsent_next == '0;
            sendable1_q <= unsent_next == Count'(1);
            awaiting0_q <= awaiting_next == '0;
            awaiting1_q <= awaiting_next == Count'(1);
            awaiting_response <= awaiting_next;
            held_trap <= trap && !advance;
            if (trap_edge) lock_timer <= 2'(LOCK_CYCLES);
            else if (lock_timer != 0) lock_timer <= lock_timer - 2'd1;
            if (trap_edge) locked <= 1'b0;
            else if (enqueue && fault[0]) locked <= 1'b1;
            tail <= push ? next_pointer(live_tail) : live_tail;
            send_head <= next_head;
            unsent <= unsent_next;
            squashed_q <= squash;
            full <= int'(unsent_next) > DEPTH - 1;
            busy <= unsent_next != '0 || awaiting_next != '0;
        end
    end
endmodule
