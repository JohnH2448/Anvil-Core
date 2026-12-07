# Caches

Status: implemented. Two memory modes, selected by `ENABLE_CACHES`:
- **0, bare BRAM:** the CPU as before caches. One initialized RAM of
  `MAX_MEMORY_ADDRESS + 1` bytes plus `Crossbar.sv`. Drop-in FPGA build.
- **1, cached:** `ICache`, `DCache` and `CachedCrossbar`, with one external
  memory bus (`mem_*`) out of `SystemTop`. No RAM is instantiated and
  `HEX_FILE` is unused. `MAX_MEMORY_ADDRESS` only sets the AGU's fault bound;
  the caches have no faults, just hit or miss-and-wait. Out-of-range addresses
  may appear on the bus. `ExternalMemory.sv` is an optional BRAM model for that
  bus: the sim harnesses attach it (1-cycle response), and an
  FPGA design may too.

As built, simpler than the plan below in three places:
- **I$ miss:** tags are read synchronously, so `fetch_address` only reaches RAM
  address pins, as in bare mode. `fetch_valid` is the registered request. The
  compare runs in the response cycle on flops and registers a miss. One cycle
  later `replay`/`replay_pc` make the fetch queue drop the garbage window from
  staging (only if it was accepted) and refetch. Older packets are untouched.
  `fetch_valid` stays low during the refill.
- **FENCE drain:** no new handshake. The D$ exports a registered `memory_busy`
  (FIFO not empty or an op in flight), ORed into the backend's existing
  `fence_drain` stall. FENCE.I's retire pulse (`redirect_fence`) flushes the
  I$.
- **Direct send with caches:** kept. The D$ answers every direct send the next
  cycle. On a miss or a device-half address it sets a registered
  `response_miss` and does nothing else. The LSU treats that send as dropped:
  it absorbs the response and resends the load from the queue, where it
  misses normally. The tags are read twice (direct address and queue head
  address), and the hit is selected after the compares.
- **Buses:** one outstanding transaction per cache and across the crossbar,
  single-word transfers, one bubble between D$ transactions.

Harness taps now read `system.device_*` (the device request view, the same in
both configurations).

## Parameters

| Parameter | Meaning |
|---|---|
| `ENABLE_CACHES` | one switch for both caches (no per-cache control) |
| `ICACHE_BYTES` | I$ capacity, power of two |
| `DCACHE_BYTES` | D$ capacity, power of two |
| `CACHE_LINE_WORDS` | line size for both, power of two, >= `FETCH_WORDS + 1` |
| `STORE_FIFO_DEPTH` | D$ store FIFO entries |

## Two configurations

| | `ENABLE_CACHES = 0` (uncached) | `ENABLE_CACHES = 1` (cached) |
|---|---|---|
| Crossbar | `Crossbar.sv` (today) | `CachedCrossbar.sv` |
| `address[31] = 0` | tightly coupled RAM | cached; external memory behind I$/D$ |
| `address[31] = 1` | CLINT, UART | CLINT, UART on CachedCrossbar, reached through the D$ (uncached) |

```
 fetch ──► ICache ──(32-bit)──┐
                               ├─► CachedCrossbar ──┬─► external memory bus (32-bit)
 data  ──► DCache ──(32-bit)──┘   (D$ wins, I$ waits) ├─► CLINT
            device ops, refills, drains               └─► UART
            all prioritized inside the D$
```

Each cache has one external 32-bit bus. All priority between kinds of traffic
(device ops, refills, drains) is decided inside the caches. The crossbar only
arbitrates the two cache streams: the D$ wins, and that includes background
drains.

## D$ policy: write-through with a store FIFO and no write-allocate

- Lines are never dirty. Every RAM-half store enters the FIFO, and also
  updates its line if the line is cached.
- Stores never miss from the LSU's view: one-cycle answer unless the FIFO is
  full.
- A store writes the data array unconditionally in its request cycle. If the
  tag didn't match, the line's valid flop is cleared on the next edge. The
  victim was clean, so this needs no tag compare on the write enable.
- Device loads and stores bypass the FIFO and stay in program order with each
  other. Device ops may overtake queued memory stores, which is harmless with
  no DMA.
- **Cost of the unconditional store write:** a store miss invalidates the line
  at its index (write-invalidate). MicroBlaze's write-through leaves the cache
  untouched on a store miss. Stores to uncached lines (spills, `memset`) can
  therefore evict hot lines and lower the load hit rate. The alternative is a
  write qualified by the registered hit one cycle later, plus a one-entry
  pending write that a next-cycle load to the same word forwards from.
  Measure first, switch if CoreMark shows the cost.

### Refill ordering hazard

A refill must never read a word that an older queued store hasn't written yet.

- **The common case:** `sw` to an uncached line goes only to the FIFO; a
  following `lw` to that line misses and refills stale data.
- **The rare case:** a store hits, then its line is evicted while the store is
  still queued, and a later miss refills.

**Current choice:** a refill first drains the whole FIFO. The bus and memory
are in order, so this is correct by construction, with no compares. The cost
is up to `STORE_FIFO_DEPTH` writes per miss.

**Later options:** drain only when an entry matches the refill's line
(compares from flops), or merge FIFO data into the refill.

### D$ external bus priority (from flops, at word boundaries; a refill is never split)

1. device op (loads above all)
2. full FIFO drain
3. refill (after its drain)
4. background drain

## Timing rules

1. Hit data is never qualified. I$ data goes to staging; D$ data goes to the
   response and the early word forward.
2. **I$:** the tag compare never gates `fetch_valid`. A miss is registered and
   replays as a frontend redirect a cycle later, so the fetch-address cone is
   unchanged.
3. **D$:** `response_valid` feeds the global stall (`returned`, in the LSU), so
   it is a flop. The hit is computed in the request cycle (LUT-RAM tags read
   asynchronously with the request address, then compared) into that flop. A
   miss drops `request_ready` from the same flop.
4. Tags go in LUT RAM, valid bits in flops (one-cycle flush), data in inferred
   BRAM. Both caches are direct-mapped. Hits run at one per cycle.
5. Crossbar grants come from registered requests.

## FENCE / FENCE.I

All crossings use a registered handshake:
- The serial lane's FENCE flag raises `drain_request`.
- The D$ empties its FIFO and raises `drain_done`.
- The serial lane holds the FENCE until then.
- For FENCE.I, the I$ is then flushed on the same edge as the refetch redirect.
- Because the D$ is write-through, an empty FIFO means memory is current, so
  the I$ refills correct code.

## LSU findings (LoadStoreUnit.sv)

- The bus is already valid/ready with in-order responses and an outstanding
  count. A late response or a dropped `request_ready` is handled by the
  protocol. Only `Crossbar.sv`'s fixed-latency assertion assumes otherwise.
- Every request needs a response, stores included: posted stores pop on their
  response.
- `response_valid` reaches the global stall through `returned`, so it must be
  a flop (timing rule 3).
- Direct send is to be disabled with caches. Its send decision reads the live
  `response_valid` and drives the request address mux, which would create a
  hit → address-select → cache-address path. Loads then take the queue path,
  one cycle later.

## Comparison with other implementations

- **MicroBlaze (UG984):** write-back or write-through by parameter. In
  write-through mode a store miss does not load the line, and a store hit
  also updates the cached word. This is the same policy as here, except that
  here a store miss invalidates. FENCE.I (MicroBlaze V) invalidates the I$
  and also cleans the D$.
- **VexRiscv:** a small write-through D$. The VexiiRiscv docs name
  write-through as a problem at higher clocks (DRAM can't keep up with the
  store stream), and that was one reason for VexiiRiscv's new LSU. This is
  the known ceiling of this design; write-back is the later upgrade if a
  board's memory needs it.
- **CVA6:** write-through, no write-allocate.
- **NEORV32:** moved its caches to write-through, then later added write-back
  and write-allocate options. The current default was not verified.

## Open questions

- An external device/flash range inside the device half. Today CLINT and UART
  alias across all of it.
- Fetch from `address[31] = 1` (flash XIP): not supported, since fetch PCs are
  trimmed to the RAM width.
- One line size, or separate ones per cache.
- Bus protocol: single-word transactions for now. Bursts would be an
  optimization, or the AXI adapter's job.
- A simulation external-memory model with configurable latency, for CoreMark,
  RISCOF and the sweep. Memory latency becomes a sweep axis.
