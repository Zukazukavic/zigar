# Targeted memory and hot-path review

This is a limited static review, not a full-project leak audit or a substitute
for long-running Windows, GPU, or sanitizer testing.

- BCPack BC6H previously converted all 255 dictionary entries to C-layout
  records for every Zig decode call. BC6H and BC7 now create these records once
  when `Tables` is parsed and retain them inside that `Tables` value. They are
  released with it. This removes per-call allocations and copying, at the cost
  of retaining both Rust and C-layout copies. Speed and peak memory were not
  benchmarked.
- `crates/larp-gpu/src/descriptor.rs` intentionally retains each published
  snapshot for the lifetime of the process, so lock-free readers cannot use
  freed memory. If heaps churn, memory usage can grow with the number and size
  of snapshots. This needs a concurrency-safe reclamation design and tests;
  replacing `Box::leak` with an immediate free would introduce a use-after-free.
- `crates/larp-game/src/prompts/hook.rs` retains redrawn movie bytes for the
  process because consumers use static references; a count limit is present.
- `crates/larp-gpu/src/mips.rs` converts boxed storage to a raw pointer, but the
  `Memory` destructor reconstructs and releases the allocation. This is not,
  by itself, evidence of a leak.
- `crates/larp-hle/src/modules/xasync.rs` converts queue references to raw
  handles; the close operation decrements the corresponding strong count.
  Correctness also depends on the caller closing those handles.
- `crates/larp-gpu/src/passes.rs` deliberately retains a copied method table.
  On the protection-change failure path the small allocation is also retained;
  installation is one-shot. Reclaiming it safely requires accounting for
  concurrent readers of `ORIGINAL`.

Searches for `Box::leak`, `Box::into_raw`, `Arc::into_raw`, `mem::forget`, and
`ManuallyDrop` identify review candidates, not proven bugs. Other allocation,
COM, GPU, callback and ownership paths have not been comprehensively checked.
No memory leak has been claimed fixed in this change.
