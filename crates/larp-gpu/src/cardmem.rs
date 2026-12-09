//! The card's memory as one budget for the whole layer: what the system
//! allows, what the layer aims to stay under, and what each pool may be
//! asked to give up for it.
//!
//! The system accounts a budget of the card's own memory to the process and
//! does not refuse what goes past it: it moves the excess to the PC's
//! memory, the card then reads it from there, and frames take seconds until
//! the device is removed (two release runs on a card with a budget of
//! 7.1 GB, as a Series S: 11.8 and 13.6 GB in use at the removal). Nothing
//! of the title's sizes itself by the host's card (its budgets are constants
//! by console), so the bound is the layer's to keep. `crate::hostmem` is
//! the account of what each pool holds; this module is what is done with it.
//!
//! **The figures.** The system's budget and use ([`figures`]) are asked once
//! a frame and held: every reader in a frame goes by the same figures, and
//! a copy made on a title thread costs no call into the system. The launch
//! may name a lower budget (`larp run --card-budget`, [`ask`]): for a
//! card other programs share, and for a run on a large card that is to
//! behave as a small one.
//!
//! **The target** is a percentage of the live budget, capped by a 600 MiB
//! safety margin ([`Figures::target`]). This is an admission/retention target,
//! not a guarantee: mandatory allocations and the driver's changing budget
//! can put actual usage above it.
//!
//! **The classes.** A pool is of one class ([`Class`]), which says what is
//! done with it when the use nears the target, in this order:
//! - a cache is dropped (the kept mip textures, `crate::mips` `Store::trim`;
//!   free space of the layer's heaps);
//! - what can be placed in the PC's memory instead is placed there
//!   ([`may_place`], asked when a copy is made);
//! - the title's own demand is left to the title, which bounds it by its
//!   stream budget: that budget stepped down while the world ran had the
//!   title retry refused loads tens of thousands of times a frame and shed
//!   slowly, so nothing here moves it; the player can ask for coarser
//!   streamed textures (the texture detail, [`ask_texture_drop`]), which the
//!   title then streams by its own level choice;
//! - the rest is required and is never refused.
//!
//! What was given up is counted in every build and said with the account's
//! line ([`line`]).

use std::sync::Mutex;
use std::sync::atomic::{AtomicU64, Ordering::Relaxed};
use std::time::{Duration, Instant};

use crate::hostmem::Pool;

#[repr(C)]
struct VramBudget { capacity: u64, budget: u64, used: u64 }
#[repr(C)]
#[derive(Default)]
struct VramLimits { target: u64, pressure_enter: u64, pressure_exit: u64, high_capacity: u8, valid: u8 }
#[repr(C)]
#[derive(Default)]
struct VramStreaming { bias: f32, pressured: u8 }

// Squared-distance multiplier read by the title's streaming-band hook.
// This changes which mip levels are streamed; it does not rewrite samplers.
static STREAMING_SCALE: std::sync::atomic::AtomicU32 = std::sync::atomic::AtomicU32::new(1.0f32.to_bits());

unsafe extern "C" {
    fn larp_vram_can_grow(target: u64, used: u64, grown: u64, bytes: u64) -> u8;
    fn larp_vram_can_place(budget: u64, used: u64, reserved: u64, bytes: u64) -> u8;
    fn larp_vram_streaming_update(budget: *const VramBudget, state: *mut VramStreaming, elapsed_ns: u64) -> f32;
    fn larp_vram_limits(budget: *const VramBudget, out: *mut VramLimits);
    fn larp_vram_existing_reserve(budget: u64) -> u64;
    fn larp_vram_cache_trim_shortfall(used: u64, reserve: u64, target: u64, heaps: u64, taken: u64, going: u64) -> u64;
}

/// Cache-release planning only; this does not authorize pageable eviction.
pub(crate) fn cache_trim_shortfall(f: Figures, heaps: u64, taken: u64, going: u64) -> u64 {
    // SAFETY: scalar C ABI parameters and result match the Zig implementation.
    unsafe { larp_vram_cache_trim_shortfall(f.used, f.reserve(), f.target(), heaps, taken, going) }
}

/// What may be done with a pool's memory when the use nears the target
/// (module comment), in the order it is done.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
#[repr(usize)]
pub(crate) enum Class {
    /// Held to save work, made again from what the title or the layer still
    /// has: dropped first.
    Cache = 0,
    /// On the card for speed, with a variant in the PC's memory.
    Placeable,
    /// What the title streams, bounded by its own stream budget.
    TitleDemand,
    /// What the title's frame cannot do without.
    Required,
}

/// Every class, in [`Class`]'s order, with its name in the line.
pub(crate) const CLASSES: [(Class, &str); 4] = [
    (Class::Cache, "cache"),
    (Class::Placeable, "placeable"),
    (Class::TitleDemand, "the title's streaming"),
    (Class::Required, "required"),
];

/// The class of `pool`'s memory on the card. The streamed textures are two
/// classes in one pool: the kept ones are a cache, counted apart by the
/// caller (`crate::mips::kept_bytes`).
pub(crate) fn class(pool: Pool) -> Class {
    match pool {
        Pool::Streamed | Pool::Geometry => Class::TitleDemand,
        Pool::Copies | Pool::Bind => Class::Placeable,
        Pool::Textures
        | Pool::FedHeap
        | Pool::RayTracing
        | Pool::FrameGen
        | Pool::Sharpen
        | Pool::Upload
        | Pool::ReadBack
        | Pool::Diagnostics
        | Pool::AliasPool => Class::Required,
    }
}

/// The budget the launch asked for, in bytes; 0: the system's.
static ASKED: AtomicU64 = AtomicU64::new(0);

/// The launch names a budget of the card's memory (`larp run
/// --card-budget`), in bytes: it takes the place of the system's where it
/// is lower. Call before the title runs. `LARP_PRETEND_GPU=pascal` holds it
/// to an 11 GB card's (`crate::hostcaps`).
pub fn ask(budget: Option<u64>) {
    let pascal = crate::hostcaps::pretend_pascal().then_some(crate::hostcaps::PASCAL_BUDGET_MB << 20);
    let budget = budget.into_iter().chain(pascal).min();
    ASKED.store(budget.unwrap_or(0), Relaxed);
    if let Some(b) = budget {
        tracing::info!("card memory: budget {} MB (--card-budget); the lower of it and the system's holds", b >> 20);
    }
}

/// The card's memory as the layer goes by it, in bytes.
#[derive(Debug, Clone, Copy)]
pub(crate) struct Figures {
    /// The budget: the system's, or the launch's where that is lower.
    pub(crate) budget: u64,
    /// The system's own budget.
    pub(crate) system: u64,
    /// The card's own memory in use, by the system's count.
    pub(crate) used: u64,
    /// Adapter-reported dedicated bytes, or 0 when unavailable/UMA.
    pub(crate) capacity: u64,
}

impl Figures {
    /// Desired headroom for cache retention, relative to the live DXGI
    /// process budget. Unknown capacity uses the conservative profile.
    pub(crate) fn target(&self) -> u64 {
        let input = VramBudget { capacity: self.capacity, budget: self.budget, used: self.used };
        let mut limits = VramLimits::default();
        // SAFETY: both repr(C) values match the Zig ABI and live for the call.
        unsafe { larp_vram_limits(&input, &mut limits) };
        limits.target
    }

    /// The free space the streamed textures' heaps are held at while the
    /// use is near the target (`crate::mips` `Store::trim`): what the
    /// textures of the next frames take with no heap made. A sixteenth of
    /// the budget, between 256 MiB and 1 GiB.
    pub(crate) fn reserve(&self) -> u64 {
        unsafe { larp_vram_existing_reserve(self.budget) }
    }
}

/// How long figures are held when no frame begins (a load).
const HELD: Duration = Duration::from_millis(50);

/// The last look at the system: the frame and the time of it, what it
/// gave, and the bytes of the streamed textures' heaps then.
struct Look {
    frame: u64,
    at: Option<Instant>,
    figures: Option<Figures>,
    heaps: u64,
    /// Copy allocations admitted since this exact budget snapshot.
    placed: u64,
    streaming: VramStreaming,
}

impl Look {
    fn reserve_place(&mut self, bytes: u64) -> bool {
        let Some(f) = self.figures else { return true };
        // Both the snapshot and reservations are protected by LOOK; a reset
        // cannot interleave between the admission test and its reservation.
        let allowed = unsafe { larp_vram_can_place(f.budget, f.used, self.placed, bytes) != 0 };
        if allowed { self.placed += bytes; }
        allowed
    }
}

static LOOK: Mutex<Look> = Mutex::new(Look { frame: 0, at: None, figures: None, heaps: 0, placed: 0, streaming: VramStreaming { bias: 0.0, pressured: 0 } });

/// The figures of this frame and the streamed textures' heaps' bytes at the
/// look that gave them; the system is asked at the first call of a frame
/// (and after [`HELD`] where none begins). `None`: the system reports none.
fn with_look<R>(f: impl FnOnce(&mut Look) -> R) -> ((Option<Figures>, u64), R) {
    let frame = crate::frame::current();
    let mut l = LOOK.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
    let refresh = l.at.is_none_or(|at| l.frame != frame || at.elapsed() >= HELD);
    if refresh {
        let now = Instant::now();
        let elapsed_ns = l.at.map_or(0, |at| u64::try_from(now.duration_since(at).as_nanos()).unwrap_or(u64::MAX));
        let asked = ASKED.load(Relaxed);
        l.figures = crate::host::host().and_then(|h| {
            let [system, used, ..] = h.video_memory()?;
            Some(Figures {
                budget: if asked == 0 { system } else { system.min(asked) },
                system,
                used,
                capacity: h.dedicated_video_memory(),
            })
        });
        if let Some(figures) = l.figures {
            let input = VramBudget { capacity: figures.capacity, budget: figures.budget, used: figures.used };
            // SAFETY: repr(C) values remain valid and LOOK serializes state.
            let scale = unsafe { larp_vram_streaming_update(&input, &mut l.streaming, elapsed_ns) };
            STREAMING_SCALE.store(scale.to_bits(), Relaxed);
        }
        l.heaps = crate::texheap::bytes().map_or(0, |[heaps, _]| heaps);
        l.placed = 0;
        (l.frame, l.at) = (frame, Some(now));
        add(LOOKS, 1);
        if l.figures.is_some_and(|f| f.used > f.target()) { add(LOOKS_OVER, 1); }
    }
    let result = f(&mut l);
    let snapshot = (l.figures, l.heaps);
    drop(l);
    if refresh { crate::texheap::keep_spares(spare_blocks(snapshot.0)); }
    (snapshot, result)
}

fn look() -> (Option<Figures>, u64) {
    with_look(|_| ()).0
}

/// Empty heaps each of the streamed textures' pools keeps while the use is
/// at or under the target: 64 of them, 4 GiB of a pool.
pub(crate) const SPARES_ROOM: usize = 64;
/// The same while the use is over the target, or the system reports no
/// figures.
pub(crate) const SPARES_TIGHT: usize = 2;

/// How many empty heaps each of the streamed textures' pools keeps, by the
/// card's memory: [`SPARES_ROOM`] with the use at or under the target (the
/// kept heaps are in the use, so they go as soon as it passes), else
/// [`SPARES_TIGHT`]. Said to the allocator at each look (`crate::texheap`
/// `keep_spares`), the one place the layer reads the use against the
/// target once a frame.
pub(crate) fn spare_blocks(figures: Option<Figures>) -> usize {
    match figures {
        Some(f) if f.used <= f.target() => SPARES_ROOM,
        _ => SPARES_TIGHT,
    }
}

/// The card's memory as the layer goes by it this frame; `None`: the
/// system reports no figures.
pub(crate) fn figures() -> Option<Figures> {
    look().0
}

/// The texture detail the player asked for (`larp_game` `settings.rs`
/// `Target::TextureDetail`): how many levels below the title's choice every
/// streamed texture is asked for, 0 to 2. The title's own band choice is
/// replaced whole by one that takes this many bands off its answer
/// (`apps/larp` `hooks.rs` `stream_band`); the title then drops the
/// levels through its own jobs and sets its own views. Textures loaded
/// whole with their resource have no bands and keep every level.
static TEXTURE_DROP: AtomicU64 = AtomicU64::new(0);

/// Whether the title's band choice is the layer's (`stream_band` placed).
static TEXTURE_DROP_PLACED: std::sync::atomic::AtomicBool = std::sync::atomic::AtomicBool::new(false);

/// The player's texture detail: `levels` below the title's choice.
pub fn ask_texture_drop(levels: u32) {
    let levels = levels.min(MOST_TEXTURE_DROP);
    if TEXTURE_DROP.swap(u64::from(levels), Relaxed) != u64::from(levels) {
        tracing::info!("card memory: streamed textures {levels} levels below the title's choice");
    }
}

/// The most levels [`ask_texture_drop`] takes: the bands are four, and the
/// coarsest stays.
const MOST_TEXTURE_DROP: u32 = 2;

/// The levels below the title's choice; read at every band the title
/// chooses.
pub fn texture_drop() -> u32 {
    TEXTURE_DROP.load(Relaxed) as u32
}

/// The automatic squared-distance multiplier used by the streaming hook.
/// A value of one preserves the title's distances. Existing samplers and
/// already-loaded texture resources are not modified.
pub fn streaming_distance_scale() -> f32 {
    f32::from_bits(STREAMING_SCALE.load(Relaxed))
}

/// The title's band choice is the layer's: [`ask_texture_drop`] reaches it.
pub fn texture_drop_placed() {
    TEXTURE_DROP_PLACED.store(true, Relaxed);
}

/// The texture detail's line for the menu: empty when it takes effect.
pub fn texture_drop_status() -> String {
    if TEXTURE_DROP_PLACED.load(Relaxed) {
        String::new()
    } else {
        "not in effect: the title's band choice is not the layer's on this build".to_owned()
    }
}

/// Whether the streamed textures' heaps may grow by `bytes`: the use, with
/// what those heaps grew by since the frame's look, stays at or under the
/// target. With no figures, they may.
pub(crate) fn may_grow(bytes: u64) -> bool {
    let (Some(f), at_look) = look() else { return true };
    let grown = crate::texheap::bytes().map_or(0, |[heaps, _]| heaps.saturating_sub(at_look));
    // The Zig policy uses checked headroom instead of potentially overflowing
    // the aggregate. It does not own or evict any resource.
    unsafe { larp_vram_can_grow(f.target(), f.used, grown, bytes) != 0 }
}

/// Whether a copy of title memory of `bytes` may be made in the card's
/// memory instead of the PC's (`crate::shadow`): with it the use stays
/// under four fifths of the budget. Copies are made as the world loads,
/// before its textures and targets are on the card: the fifth is theirs.
/// With no figures, it may. What was allowed since the frame's look is
/// counted with the use: a load makes many copies between two looks.
pub(crate) fn may_place(bytes: u64) -> bool {
    with_look(|look| look.reserve_place(bytes)).1
}

/// Whether the host copies of the title's alias pool share memory as the
/// title's resources share pages (`crate::poolheap`): on a card whose
/// budget is under [`SHARE_UNDER`]. Sharing saves memory and nothing else,
/// so a card with room keeps a host copy of its own for each resource.
/// `LARP_ALIAS_SHARE=1` or `0` says it for the run, whatever the card.
pub(crate) fn share_pool() -> bool {
    static ASKED: std::sync::LazyLock<Option<bool>> =
        std::sync::LazyLock::new(|| match std::env::var("LARP_ALIAS_SHARE").as_deref() {
            Ok("1") => Some(true),
            Ok("0") => Some(false),
            _ => None,
        });
    // By the first figures there are, and then for the run: the budget
    // moves while the title runs, and a pool laid out is not taken apart.
    static BY_BUDGET: std::sync::OnceLock<bool> = std::sync::OnceLock::new();
    ASKED.unwrap_or_else(|| match BY_BUDGET.get() {
        Some(&share) => share,
        None => figures().is_some_and(|f| *BY_BUDGET.get_or_init(|| f.budget < SHARE_UNDER)),
    })
}

/// The budget under which the alias pool's host copies share memory
/// ([`share_pool`]): as a Series S, with a host copy each, the layer held
/// 9.4 to 9.7 GB on the card. (The system's budget is under the card's
/// size: a card of 10 GB has about 9.)
const SHARE_UNDER: u64 = 10 << 30;

// What was given up and what went past the target, since the last line.
const LOOKS: usize = 0;
const LOOKS_OVER: usize = 1;
/// Kept textures dropped for the target, and their bytes.
pub(crate) const KEPT_DROPPED: usize = 2;
pub(crate) const KEPT_DROPPED_BYTES: usize = 3;
/// Textures placed in a heap made past the target (no room in the heaps
/// there were), and textures larger than a heap, given one of their own.
pub(crate) const PAST_TARGET: usize = 4;
pub(crate) const OWN_HEAP: usize = 5;
/// Streamed textures placed; those of them placed on 4 KiB, and the bytes
/// that took less than the default alignment would have
/// (`crate::texheap`).
pub(crate) const PLACED: usize = 6;
pub(crate) const PLACED_SMALL: usize = 7;
pub(crate) const PLACED_SMALL_SAVED: usize = 8;
const COUNTS: usize = 9;

static COUNT: [AtomicU64; COUNTS] = [const { AtomicU64::new(0) }; COUNTS];

/// Counts `n` of `what` (one of the constants above).
pub(crate) fn add(what: usize, n: u64) {
    COUNT[what].fetch_add(n, Relaxed);
}

/// The budget's part of the account's line (`crate::hostmem` `line`), with
/// `kept` bytes of kept textures and the account `a`; the counts are since
/// the last call.
pub(crate) fn line(a: &crate::hostmem::Account, kept: u64) -> String {
    let c: [u64; COUNTS] = std::array::from_fn(|i| COUNT[i].swap(0, Relaxed));
    let mb = |b: u64| b >> 20;
    let Some(f) = figures() else {
        return "; the card's budget: the system reports no figures, so nothing is bounded".to_owned();
    };
    let mut by = [0u64; CLASSES.len()];
    for (pool, bytes) in a.largest(crate::hostmem::Place::Card) {
        by[class(pool) as usize] += bytes;
    }
    // The kept textures are the streamed pool's cache; the heaps' free
    // space is nobody's.
    let kept = kept.min(by[Class::TitleDemand as usize]);
    by[Class::TitleDemand as usize] -= kept;
    by[Class::Cache as usize] += kept + a.free[crate::hostmem::Place::Card as usize];
    let named: u64 = by.iter().sum();
    by[Class::Required as usize] += f.used.saturating_sub(named);
    let classes = CLASSES.iter().map(|&(class, name)| format!("{name} {}", mb(by[class as usize]))).collect::<Vec<_>>().join(", ");
    let heaps = crate::texheap::blocks().map_or(String::new(), |[blocks, pooled, all, spare]| {
        format!(
            "; the streamed textures' heaps: {blocks} of {} MB, {spare} of them empty and kept, {} MB in heaps of one texture",
            mb(crate::texheap::BLOCK),
            mb(all.saturating_sub(pooled))
        )
    });
    format!(
        "; the card's budget: target {} of a budget of {}{}, the use {} it by {}; by class: {classes} (what no pool names \
         is with the required){heaps}; since the last line: {} of {} looks over the target, {} kept textures dropped for \
         it ({} MB), {} textures placed in a heap made past it, {} given a heap of their own; of {} streamed textures \
         placed {} on 4 KiB, {} MB less than at 64 KiB",
        mb(f.target()),
        mb(f.budget),
        if f.budget < f.system { " (--card-budget)" } else { "" },
        if f.used > f.target() { "over" } else { "under" },
        mb(f.used.abs_diff(f.target())),
        c[LOOKS_OVER],
        c[LOOKS],
        c[KEPT_DROPPED],
        mb(c[KEPT_DROPPED_BYTES]),
        c[PAST_TARGET],
        c[OWN_HEAP],
        c[PLACED],
        c[PLACED_SMALL],
        mb(c[PLACED_SMALL_SAVED]),
    )
}

#[cfg(test)]
mod tests {
    use super::{Figures, Look, SPARES_ROOM, SPARES_TIGHT, VramBudget, VramStreaming, cache_trim_shortfall, larp_vram_cache_trim_shortfall, larp_vram_can_grow, larp_vram_streaming_update, spare_blocks};

    const GB: u64 = 1 << 30;

    #[repr(C)]
    struct QueueFences { graphics: u64, compute: u64, copy: u64 }
    unsafe extern "C" {
        fn larp_residency_id_create(evictable: u8) -> u64;
        fn larp_residency_id_destroy(id: u64) -> u8;
        fn larp_residency_id_add(id: u64, eligible: u8) -> u8;
        fn larp_residency_id_remove(id: u64, done: *const QueueFences) -> u8;
        fn larp_residency_id_lease_acquire(id: u64) -> u64;
        fn larp_residency_id_lease_submit(lease: u64, submitted: *const QueueFences) -> u8;
        fn larp_residency_id_lease_release(lease: u64, submitted: *const QueueFences) -> u8;
        fn larp_residency_id_begin_evict(id: u64) -> u64;
        fn larp_residency_id_claim_evict(id: u64, generation: u64, done: *const QueueFences) -> u8;
        fn larp_residency_id_finish_evict(id: u64, generation: u64, success: u8) -> u8;
        fn larp_residency_id_begin_resident(id: u64) -> u64;
        fn larp_residency_id_finish_resident(id: u64, generation: u64, success: u8) -> u8;
        fn larp_upload_ring_create(bytes: u64) -> *mut std::ffi::c_void;
        fn larp_upload_ring_destroy(ring: *mut std::ffi::c_void);
        fn larp_upload_ring_reserve(ring: *mut std::ffi::c_void, bytes: u64, offset: *mut u64) -> u64;
        fn larp_upload_ring_release(ring: *mut std::ffi::c_void, id: u64) -> u8;
    }

    #[test]
    fn upload_ring_exhaustion_and_stale_lease() {
        // The production ring is one 64 MiB buffer. Exhaustion must return
        // immediately even if the owner of the range has not submitted.
        unsafe {
            let ring = larp_upload_ring_create(64 << 20);
            assert!(!ring.is_null());
            let mut offset = u64::MAX;
            let first = larp_upload_ring_reserve(ring, 64 << 20, &mut offset);
            assert_ne!(first, 0);
            assert_eq!(offset, 0);
            assert_eq!(larp_upload_ring_reserve(ring, 1, &mut offset), 0);
            // A new generation can be used without invalidating the old one.
            let grown = larp_upload_ring_create(128 << 20);
            assert!(!grown.is_null());
            let other = larp_upload_ring_reserve(grown, 128 << 20, &mut offset);
            assert_ne!(other, 0);
            assert_eq!(larp_upload_ring_release(ring, first), 1);
            let next = larp_upload_ring_reserve(ring, 512, &mut offset);
            assert_ne!(next, 0);
            assert_eq!(offset % 512, 0);
            assert_ne!(next, first);
            assert_eq!(larp_upload_ring_release(ring, first), 0);
            assert_eq!(larp_upload_ring_release(ring, next), 1);
            assert_eq!(larp_upload_ring_release(grown, other), 1);
            larp_upload_ring_destroy(ring);
            larp_upload_ring_destroy(grown);
        }
    }

    #[test]
    fn zig_residency_id_lease_and_queue_fences_ffi() {
        // Model the lifecycle only: this is not a real ID3D12Pageable.
        unsafe {
            let zero = QueueFences { graphics: 0, compute: 0, copy: 0 };
            let submitted = QueueFences { graphics: 4, compute: 5, copy: 6 };
            let heap = larp_residency_id_create(1);
            assert_ne!(heap, 0);
            assert_eq!(larp_residency_id_add(heap, 1), 1);
            let lease = larp_residency_id_lease_acquire(heap);
            assert_ne!(lease, 0);
            assert_eq!(larp_residency_id_lease_submit(lease, &QueueFences { graphics: 2, compute: 5, copy: 3 }), 1);
            assert_eq!(larp_residency_id_lease_submit(lease, &submitted), 1);
            let generation = larp_residency_id_begin_evict(heap);
            assert_ne!(generation, 0);
            assert_eq!(larp_residency_id_claim_evict(heap, generation, &submitted), 0);
            assert_eq!(larp_residency_id_lease_release(lease, &zero), 1);
            assert_eq!(larp_residency_id_lease_submit(lease, &submitted), 0);
            assert_eq!(larp_residency_id_claim_evict(heap, generation, &QueueFences { graphics: 4, compute: 5, copy: 5 }), 0);
            assert_eq!(larp_residency_id_claim_evict(heap, generation, &submitted), 1);
            assert_eq!(larp_residency_id_finish_evict(heap, generation, 1), 1);
            let restore = larp_residency_id_begin_resident(heap);
            assert_ne!(restore, 0);
            assert_eq!(larp_residency_id_finish_resident(heap, restore, 1), 1);
            assert_eq!(larp_residency_id_remove(heap, &submitted), 1);
            assert_eq!(larp_residency_id_destroy(heap), 1);
            assert_eq!(larp_residency_id_lease_acquire(heap), 0);
        }
    }

    #[test]
    fn zig_growth_admission_handles_boundaries_and_overflow() {
        unsafe {
            assert_eq!(larp_vram_can_grow(100, 80, 10, 10), 1);
            assert_eq!(larp_vram_can_grow(100, 80, 10, 11), 0);
            assert_eq!(larp_vram_can_grow(100, 101, 0, 0), 0);
            assert_eq!(larp_vram_can_grow(u64::MAX, u64::MAX - 2, 1, u64::MAX), 0);
        }
    }

    fn figures(budget: u64, used: u64) -> Option<Figures> {
        Some(Figures { budget, system: budget, used, capacity: budget })
    }

    #[test]
    fn zig_streaming_abi_ramps_for_pressure_and_restores_high_capacity() {
        let mut state = VramStreaming::default();
        let small = VramBudget { capacity: 8 * GB, budget: 8 * GB, used: 7 * GB };
        let scale = unsafe { larp_vram_streaming_update(&small, &mut state, 250_000_000) };
        assert!(scale > 1.0 && state.bias > 0.0 && state.bias < 0.5);
        let big = VramBudget { capacity: 16 * GB, budget: 16 * GB, used: 15 * GB };
        let scale = unsafe { larp_vram_streaming_update(&big, &mut state, 250_000_000) };
        assert_eq!(scale, 1.0);
        assert_eq!(state.bias, 0.0);
    }

    #[test]
    fn zig_cache_trim_abi_tracks_profiles_free_space_and_overflow() {
        for capacity in [8 * GB, 16 * GB] {
            let f = Figures { capacity, budget: capacity, system: capacity, used: capacity };
            let demand = u128::from(f.used) + u128::from(f.reserve()) - u128::from(f.target());
            let free = GB / 2;
            let pending = GB / 4;
            assert_eq!(cache_trim_shortfall(f, GB, GB - free, pending), (demand - u128::from(free + pending)) as u64);
            assert_eq!(cache_trim_shortfall(f, 4 * GB, 0, 0), 0);
        }
        // The scalar ABI also accepts adversarial counters without wrapping.
        assert_eq!(unsafe { larp_vram_cache_trim_shortfall(u64::MAX, u64::MAX, u64::MAX, 0, 0, 1) }, u64::MAX - 1);
    }

    #[test]
    fn concurrent_copy_reservations_do_not_oversubscribe_one_snapshot() {
        let look = std::sync::Mutex::new(Look {
            frame: 0, at: None, figures: figures(100, 60), heaps: 0, placed: 0, streaming: Default::default(),
        });
        let accepted = std::sync::atomic::AtomicUsize::new(0);
        std::thread::scope(|scope| {
            for _ in 0..32 {
                let (look, accepted) = (&look, &accepted);
                scope.spawn(move || {
                    if look.lock().unwrap().reserve_place(5) {
                        accepted.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
                    }
                });
            }
        });
        assert_eq!(accepted.load(std::sync::atomic::Ordering::Relaxed), 4);
        assert_eq!(look.lock().unwrap().placed, 20);
    }

    #[test]
    fn adaptive_target_uses_capacity_and_live_budget() {
        let small = Figures { capacity: 8 * GB, budget: 8 * GB, system: 8 * GB, used: 0 };
        let large = Figures { capacity: 16 * GB, budget: 16 * GB, system: 16 * GB, used: 0 };
        assert_eq!(small.target(), 8 * GB / 100 * 82 + (8 * GB % 100) * 82 / 100);
        assert_eq!(large.target(), 16 * GB / 100 * 90 + (16 * GB % 100) * 90 / 100);
        let constrained = Figures { budget: 4 * GB, system: 4 * GB, ..large };
        assert_eq!(constrained.target(), 4 * GB - (600 << 20));
    }

    #[test]
    fn heaps_are_kept_while_the_use_is_under_the_target() {
        let f = figures(16 * GB, 8 * GB);
        assert!(8 * GB < f.unwrap().target());
        assert_eq!(spare_blocks(f), SPARES_ROOM);
    }

    #[test]
    fn heaps_are_kept_with_the_use_at_the_target() {
        let target = figures(16 * GB, 0).unwrap().target();
        assert_eq!(spare_blocks(figures(16 * GB, target)), SPARES_ROOM);
    }

    #[test]
    fn few_heaps_are_kept_once_the_use_passes_the_target() {
        let target = figures(16 * GB, 0).unwrap().target();
        assert_eq!(spare_blocks(figures(16 * GB, target + 1)), SPARES_TIGHT);
        assert_eq!(spare_blocks(figures(16 * GB, 16 * GB)), SPARES_TIGHT);
    }

    #[test]
    fn the_count_drops_when_the_use_rises_and_returns_when_it_falls() {
        let counts = [8 * GB, 15 * GB + GB / 2, 9 * GB].map(|used| spare_blocks(figures(16 * GB, used)));
        assert_eq!(counts, [SPARES_ROOM, SPARES_TIGHT, SPARES_ROOM]);
    }

    #[test]
    fn few_heaps_are_kept_with_no_figures() {
        assert_eq!(spare_blocks(None), SPARES_TIGHT);
    }

    #[test]
    fn a_small_card_follows_its_own_target() {
        let f = figures(4 * GB, 3 * GB);
        assert!(3 * GB < f.unwrap().target());
        assert_eq!(spare_blocks(f), SPARES_ROOM);
        assert_eq!(spare_blocks(figures(4 * GB, 4 * GB - (200 << 20))), SPARES_TIGHT);
    }
}
