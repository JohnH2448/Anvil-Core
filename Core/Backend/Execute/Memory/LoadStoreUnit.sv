// Load/store unit: one in-order request queue onto the single data bus.
//
// Memory model: the bus never reports errors. Every memory trap
// (misaligned, out of range) is detected in the AGU; the bus only adds
// latency, which the queue tolerates (responses return in order).
//
//   loads   complete in their lane when the response returns.
//   stores  are posted: they complete in their lane at enqueue; their
//           response is popped silently.
//   faults  an AGU-faulting request completes in its lane with a trap and is
//           never pending here: it is retracted like a squash, together with
//           any younger request of its group. Its advancing edge sets `locked`,
//           which cancels every younger check-in until the next trap. Older
//           entries keep draining.
//   traps   nothing younger than the trapping instruction was admitted, and
//           older loads hold the trap back (result_pending), so at any trap the
//           queue holds only retired stores. It keeps draining; no flush.
module LoadStoreUnit
    import Parameters::*;
    import DerivedParameters::*;
(
    input logic clk, reset, advance,
    // Writeback-time trap from BackendTop.
    input logic trap,
    output logic cancel_checkin,
    input logic pending [MEMORY_LANE_COUNT], store [MEMORY_LANE_COUNT],
    // AGU-detected fault on a live request (after the same-cycle squash).
    input logic fault [MEMORY_LANE_COUNT],
    // pending before the same-cycle redirect squash. Enqueue uses candidates
    // only; the redirect reaches the LSU solely through the squashed_q flop.
    input logic candidate [MEMORY_LANE_COUNT],
    // DIRECT_SEND: a valid load sits in the AGU stage, from flops only
    // (pre-allocated before execute; no stall or squash).
    input logic early_load [MEMORY_LANE_COUNT],
    // Entry write enable from flops only: writing the slot at the tail is
    // harmless when the request is not counted (squash, fault).
    input logic present [MEMORY_LANE_COUNT],
    input logic [AGE_WIDTH-1:0] age [MEMORY_LANE_COUNT],
    input logic [31:0] address [MEMORY_LANE_COUNT], data [MEMORY_LANE_COUNT],
    input logic [3:0] mask [MEMORY_LANE_COUNT],
    input logic [1:0] size [MEMORY_LANE_COUNT], // MemorySize_
    // Completion to the owning lane: a load response.
    output logic returned [MEMORY_LANE_COUNT],
    output logic [31:0] return_data,
    output logic request_valid, request_write,
    // The request is a direct send: the crossbar must not enable a device.
    output logic request_direct,
    // Store-side view of the same request, from the queue head only (stores
    // never direct-send): request_store = request_valid && request_write, and
    // request_write_address = request_address whenever request_store is set.
    // The RAM's write enables decode these, keeping the direct-send select off
    // them (timing).
    output logic request_store,
    output logic [31:0] request_write_address,
    // Direct-send address (the AGU's lane 0, unmuxed): the D$ looks its tag up
    // in parallel with the queue head's and selects the hit after the compare.
    output logic [31:0] request_direct_address,
    output logic [31:0] request_address, request_data,
    output logic [3:0] request_mask,
    output logic [1:0] request_size,
    input logic request_ready, response_valid,
    // Registered, with response_valid (caches only, 0 otherwise): a direct send
    // missed the D$ (or hit the device half). Its response is garbage and is
    // absorbed; the entry stays unsent and goes out from the queue. The D$
    // answers every direct send the next cycle, with no side effects.
    input logic response_miss,
    input logic [31:0] response_data,
    output logic response_ready,
    // Registered: the queue may not take another full group. Stalls the backend.
    output logic full,
    // Registered: the queue holds entries (posted stores may not have reached
    // memory yet). FENCE/FENCE.I wait for it to clear.
    output logic busy
);
    // Direct send needs a single memory lane.
    localparam bit DIRECT_SEND = ENABLE_LSU_DIRECT_SEND && MEMORY_LANE_COUNT == 1;
    // Posted stores free their lane slot at enqueue, so entries outlive the
    // slots; the extra room covers a store in flight plus the full threshold.
    localparam int DEPTH = MEMORY_LANE_COUNT * (EXECUTION_UNROLL + 3);
    // Check-ins are cancelled for this many cycles after a trap edge.
    localparam int LOCK_CYCLES = 3;
    typedef logic [(DEPTH > 1 ? $clog2(DEPTH) : 1)-1:0] Pointer;
    typedef logic [$clog2(DEPTH+1)-1:0] Count;
    typedef logic [(MEMORY_LANE_COUNT > 1 ? $clog2(MEMORY_LANE_COUNT) : 1)-1:0] Owner;
    typedef struct packed {
        Owner owner;
        logic store;
        logic [31:0] address, data;
        logic [3:0] mask;
        logic [1:0] size;
    } Request;

    Request queue [DEPTH];
    // queue[send_head], registered (timing: the bus request fields, and with
    // caches the D$ tag lookup, start at a flop instead of a DEPTH:1 read).
    Request head;
    Pointer tail, send_head, return_head;
    // awaiting_response: bus requests without a response.
    Count unsent, awaiting_response;
    // locked: a live faulting request has advanced; younger check-ins are
    // cancelled until its trap (or an older trap) arrives.
    logic locked;
    logic [1:0] lock_timer;
    logic held_trap;
    wire trap_edge = trap && !held_trap;
    assign cancel_checkin = trap || lock_timer != 0 || locked;
    function automatic Pointer offset_pointer(Pointer base, Count offset);
        int unsigned sum;
        sum = int'(base) + int'(offset);
        return Pointer'(sum >= DEPTH ? sum - DEPTH : sum);
    endfunction
    function automatic Pointer retreat_pointer(Pointer base, Count offset);
        int unsigned sum;
        sum = int'(base) + DEPTH - int'(offset);
        return Pointer'(sum >= DEPTH ? sum - DEPTH : sum);
    endfunction

    // Enqueue-then-retract. A redirect in the enqueuing cycle kills only the
    // youngest requests of the group (issue age above the branch). A faulting
    // request is never pending, and a request younger than a fault in the same
    // group is retracted with it. Each of these kills a youngest suffix
    // of the group. Candidates are enqueued and counted immediately; the number
    // killed is registered in squashed_q and retracted from tail/unsent one
    // cycle later. Killed entries are always the youngest at the tail, so
    // excluding them from the sendable count (unsent - squashed_q) guarantees
    // none reaches the bus. Nothing is enqueued in a trap cycle, the check-in
    // lock after it, or while locked.
    wire enqueue = advance && !trap && lock_timer == 0 && !locked;
    Count pushes, squashed, squashed_q;
    logic any_fault;
    always_comb begin
        pushes = '0;
        squashed = '0;
        any_fault = 1'b0;
        foreach (candidate[i]) begin
            logic younger_than_fault;
            younger_than_fault = 1'b0;
            foreach (candidate[j])
                younger_than_fault |= fault[j] && age[j] < age[i];
            any_fault |= fault[i];
            pushes += Count'(enqueue && candidate[i]);
            squashed += Count'(enqueue && candidate[i] && (!pending[i] || younger_than_fault));
        end
    end
    Pointer live_tail;
    Count sendable;
    assign live_tail = retreat_pointer(tail, squashed_q);
    assign sendable = unsent - squashed_q;

    Count rank [MEMORY_LANE_COUNT];
    for (genvar i = 0; i < MEMORY_LANE_COUNT; i++) begin : enqueue_order
        always_comb begin
            rank[i] = '0;
            foreach (candidate[j])
                rank[i] += Count'(candidate[j] && age[j] < age[i]);
        end
    end
    always_ff @(posedge clk) begin
        foreach (candidate[i]) begin
            if (enqueue && present[i])
                queue[offset_pointer(live_tail, rank[i])] <=
                    '{Owner'(i), store[i], address[i], data[i], mask[i], size[i]};
        end
    end

    wire completed = response_valid && response_ready;
    // !reset stays: before the counters reset, a garbage head could be a store.
    wire head_ready = !reset && unsent != squashed_q;
    // Direct-send settlement state (see the direct block below).
    logic direct_inflight, direct_kept;
    // direct_kept is only set with sent_direct, as is direct_inflight, so the
    // kept flag is the settle condition; a D$ miss (response_miss, a flop)
    // turns it into a drop.
    wire direct_keep = direct_kept && !response_miss;     // settle this cycle
    wire direct_absorb = direct_inflight && !direct_keep; // swallow this response
    // A head that was just sent directly (direct_keep) is not resent.
    wire queue_valid = head_ready && !direct_keep;

    // Direct send (DIRECT_SEND, single lane): an idle LSU puts a RAM load on
    // the bus straight from the AGU in its execute cycle, so the BRAM input
    // register samples it one cycle earlier than the queue path would.
    //   decision: early_load (a valid load in the AGU stage) and an idle LSU:
    //         nothing sendable in the queue, no response owed after this cycle,
    //         not locked, no check-in lock. All flops, so request_valid is a
    //         flop function; execute only drives the address.
    //   No devices: request_direct gates every device enable in the crossbar,
    //         so a direct send can only read RAM. A device-half address is
    //         dropped like the cases below (its response is garbage) and the
    //         load is sent from the queue.
    //         Anything that would have cancelled the send is absorbed after it
    //         instead, so the read must be side-effect free:
    //           squash (older branch, same group)  absorb; entry retracted
    //           stall (load not advancing)          absorb; enqueued later
    //           AGU fault                           absorb; entry retracted
    //           device-half address                 absorb; sent from queue
    //           trap cycle                          absorb; never enqueued
    //         Nothing older is outstanding, so the absorb can only match
    //         this response.
    //   Stores and device loads keep the queue path.
    // A send that survives (load advances, enqueued, pending) advances
    // send_head as if sent from the queue.
    logic direct_valid;
    logic direct_select; // address/size select: flops only (idle && early_load)
    logic idle_lock_q, sendable0_q, sendable1_q, awaiting0_q, awaiting1_q;
    if (DIRECT_SEND) begin : direct
        // Every term is precomputed into a flop one edge earlier (timing: the
        // select feeds the bus address mux), leaving a mux by direct_keep and
        // the live response_valid:
        //   idle_lock_q   lock_timer == 0 && !locked
        //   sendable0/1_q unsent - squashed_q == 0 / == 1, so
        //                 unsent - direct_keep == squashed_q is
        //                 direct_keep ? sendable1_q : sendable0_q
        //   awaiting0/1_q awaiting_response == 0 / == 1
        // With one owed, response_ready is already 1, so response_valid is
        // the completion (avoids a loop through response_ready -> sent).
        wire idle = idle_lock_q && (direct_keep ? sendable1_q : sendable0_q) &&
            (awaiting0_q || (awaiting1_q && response_valid));
        // !queue_valid makes direct/queue exclusivity structural rather than
        // relying on the precomputed sendable/awaiting flops: a direct load
        // must never share the bus with a queued store, because the RAM
        // writes the store into the row of request_address (the direct
        // load's address) while bank/enable follow request_write_address.
        assign direct_select = idle && early_load[0] && !queue_valid;
        assign direct_valid = direct_select;
    end else begin : no_direct
        assign direct_valid = 1'b0;
        assign direct_select = 1'b0;
    end

    assign request_valid = direct_valid || queue_valid;
    assign request_direct = direct_valid;
    // When direct_select is set the queue is empty, so a not-in-RAM load just
    // leaves request_valid low; the select never waits for the range compare.
    assign request_address = direct_select ? address[0] : head.address;
    // Direct sends are loads: data and mask are only used by writes, so they
    // always come from the queue head. Only address/size (and write) select.
    assign request_data = head.data;
    assign request_write = !direct_valid && head.store;
    // direct_valid and queue_valid are exclusive (direct_select includes
    // !queue_valid), so this equals request_valid && request_write without
    // the direct terms.
    assign request_store = queue_valid && head.store;
    assign request_write_address = head.address;
    assign request_direct_address = address[0];
    assign request_mask = head.mask;
    assign request_size = direct_select ? size[0] : head.size;

    // Next head entry: queue[next_head], or a request written into that slot
    // on this edge. The bypass ignores enqueue (and so the late global
    // stall). With !full (a flop) the queue holds at most DEPTH - lanes
    // entries, so a lane's slot at live_tail + rank equals next_head only when
    // no unsent entry exists: a slot that is not actually written holds
    // nothing sendable and is don't-care until a real push, whose edge this
    // bypass catches. With full set nothing is enqueued (full stalls the
    // backend), and the tail may wrap onto the head (a stalled cache can
    // leave the whole queue unsent), so the bypass is off.
    always_ff @(posedge clk) begin
        Pointer next_head;
        next_head = (sent_queue || direct_keep) ? offset_pointer(send_head, 1) : send_head;
        head <= queue[next_head];
        for (int i = 0; i < MEMORY_LANE_COUNT; i++)
            if (!full && present[i] && offset_pointer(live_tail, rank[i]) == next_head)
                head <= '{Owner'(i), store[i], address[i], data[i], mask[i], size[i]};
    end
    wire sent = request_valid && request_ready;
    wire sent_direct = sent && direct_valid;
    wire sent_queue = sent && !direct_valid;
    // A direct send is settled one cycle later (timing: the survival test,
    // which sees the squash and fault, only reaches flops).
    // Next cycle, when its response arrives:
    //   kept: it is the queue head; it advances send_head/unsent as if sent
    //        from the queue, and the queue may not send it again that cycle;
    //   dropped: its response is absorbed (nothing older was outstanding, so
    //        it is exactly that response); a pushed entry is retracted by
    //        squashed_q; an unpushed one (stall) is sent again later.
    always_ff @(posedge clk) begin
        direct_inflight <= !reset && sent_direct;
        // A device-half address is not kept: the crossbar blocked the device,
        // so the entry stays unsent and the queue sends it next.
        direct_kept <= !reset && sent_direct && enqueue && pending[0] && !address[0][31];
    end
    // Responses are only ever due while something is outstanding (keeps the
    // AGU off this output).
    assign response_ready = awaiting_response != 0;

    // Posted stores pop silently; loads complete their slot. A trap never
    // drops an entry, so no response is ever killed.
    wire pop = completed && !direct_absorb;
    // The head's "load owned by lane i" bit is read one cycle early into a
    // flop (timing: returned feeds the lanes' pending/early-word logic and
    // from there forward_ready and the global stall; a DEPTH:1 read of the
    // queue must not sit in front of it). head_load_q reads the entry that is
    // the return head next cycle. That entry was written at least one edge
    // earlier whenever its response can arrive, except a kept direct send,
    // which is enqueued on the edge its response follows: direct_keep (a
    // flop) covers it, and a direct send is always a lane-0 load.
    Pointer return_next;
    assign return_next = pop ? offset_pointer(return_head, 1) : return_head;
    logic head_load_q [MEMORY_LANE_COUNT];
    always_ff @(posedge clk)
        foreach (head_load_q[i])
            head_load_q[i] <= !queue[return_next].store && queue[return_next].owner == Owner'(i);
    for (genvar i = 0; i < MEMORY_LANE_COUNT; i++)
        assign returned[i] = pop && (head_load_q[i] || (i == 0 && direct_keep));
    assign return_data = response_data;

    // Occupancy (enqueue to return-head pop) for the registered full flag:
    // set when the queue could not take another MEMORY_LANE_COUNT pushes next cycle.
    Count used, used_next;
    assign used_next = used + pushes - squashed_q - Count'(pop);

    always_ff @(posedge clk) begin
        if (reset) begin
            tail <= '0;
            send_head <= '0;
            return_head <= '0;
            unsent <= '0;
            awaiting_response <= '0;
            squashed_q <= '0;
            locked <= 1'b0;
            held_trap <= 1'b0;
            lock_timer <= '0;
            used <= '0;
            full <= 1'b0;
            busy <= 1'b0;
            idle_lock_q <= 1'b0; // no direct send in or right after reset
            sendable0_q <= 1'b1;
            sendable1_q <= 1'b0;
            awaiting0_q <= 1'b1;
            awaiting1_q <= 1'b0;
        end else begin
            // Direct-send idle terms for the next cycle (see the direct block):
            // the same next-state values as the counters below.
            idle_lock_q <= !trap_edge && lock_timer <= 2'd1 && !locked && !(enqueue && any_fault);
            // Conservative: this cycle's squash (redirect, fault; late)
            // is not subtracted, so the redirect reaches the LSU
            // only through squashed_q. The true count is this minus squashed,
            // so == 0 stays exact, and == 1 under direct_keep is exact too
            // (the kept entry is pending, never squashed). A squash only
            // costs the direct send for one cycle.
            sendable0_q <= sendable + pushes - Count'(sent_queue || direct_keep) == '0;
            sendable1_q <= sendable + pushes - Count'(sent_queue || direct_keep) == Count'(1);
            awaiting0_q <= awaiting_response + Count'(sent) - Count'(completed) == '0;
            awaiting1_q <= awaiting_response + Count'(sent) - Count'(completed) == Count'(1);
            awaiting_response <= awaiting_response + Count'(sent) - Count'(completed);
            held_trap <= trap && !advance;
            if (trap_edge) lock_timer <= 2'(LOCK_CYCLES);
            else if (lock_timer != 0) lock_timer <= lock_timer - 2'd1;
            // Set by a live fault on its advancing edge (fault reaches only this
            // flop); cleared by the trap it raises, or by an older trap.
            if (trap_edge) locked <= 1'b0;
            else if (enqueue && any_fault) locked <= 1'b1;
            tail <= offset_pointer(live_tail, pushes);
            if (sent_queue || direct_keep) send_head <= offset_pointer(send_head, 1);
            if (pop) return_head <= offset_pointer(return_head, 1);
            unsent <= sendable + pushes - Count'(sent_queue || direct_keep);
            squashed_q <= squashed;
            used <= used_next;
            full <= int'(used_next) > DEPTH - int'(MEMORY_LANE_COUNT);
            busy <= used_next != '0;
        end
    end
endmodule
