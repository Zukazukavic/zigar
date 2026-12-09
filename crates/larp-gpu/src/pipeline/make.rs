//! Host pipelines are made by workers, from the start on: every pipeline
//! the list of an earlier run names that an earlier run drew with ([`warm`];
//! `LARP_WARM=all`: every one) ([`listed`], `super::created`) and
//! every one the title creates is queued at once, and the title is kept at
//! its menu until the queue is empty ([`holding_input`]), with the count
//! across the top of the picture ([`progress`]). Translating a shader and
//! the host driver's compile take from milliseconds to seconds each, and
//! the title draws with any of its 84,000 pipelines with no word before:
//! made at the first draw, each held the title's thread for its making
//! (one run: 1,050 first uses in 19 minutes of driving, 809 made by
//! title threads).
//!
//! A draw or dispatch whose pipeline is still not made (a first run has no
//! list, and the title creates its second batch 23 s before its world)
//! asks for it ahead of the queue and waits ([`ready`]).
//!
//! A graphics pipeline made before any draw asked for it is released as
//! soon as it is made ([`Pending::make`]): what its making leaves is its
//! cached blob on disk (`super::blobs`), compiled if the host had none or
//! refused the one it had, and the first draw with it makes it again from
//! that blob on a worker when first requested. Kept
//! alive, each of the 95,000 held its own cache of the driver's code and
//! its SPIR-V in the host's memory for the whole run (11.7 GB resident in
//! one run, the size of the blobs on disk), for the few thousand a
//! session draws with.
//!
//! A compute pipeline is kept from its making on, as the title holds its
//! own: it creates each of its few thousand before its world. They are the
//! slowest to make again from a blob, and a dispatch dropped meanwhile loses what later
//! passes and frames read ([`Pending::lasting`]).

use std::collections::{HashMap, HashSet};
use std::sync::atomic::{AtomicBool, AtomicU64, AtomicUsize, Ordering};
use std::sync::{Arc, Condvar, Mutex, Once, OnceLock};
use std::time::{Duration, Instant};

use super::Shader;
use super::host::{GraphicsState, HostPipeline};

use std::ffi::c_void;
unsafe extern "C" {
    fn larp_pso_managed_create_configured(user: *mut c_void, compile: unsafe extern "C" fn(*mut c_void, usize, u64, u8, *mut usize) -> u8, dispose: unsafe extern "C" fn(*mut c_void, usize), release: unsafe extern "C" fn(*mut c_void, usize), publish: unsafe extern "C" fn(*mut c_void, usize, u64, usize, u8) -> u8, workers: usize, stack_size: usize) -> *mut c_void;
    fn larp_pso_managed_task_size() -> usize;
    fn larp_pso_managed_task_align() -> usize;
    fn larp_pso_managed_task_init(task: *mut c_void);
    fn larp_pso_managed_warm(pool: *mut c_void, task: *mut c_void, token: usize) -> u8;
    fn larp_pso_managed_request(pool: *mut c_void, task: *mut c_void, token: usize) -> u8;
    fn larp_pso_managed_bump(pool: *mut c_void, task: *mut c_void) -> u8;
    fn larp_pso_managed_wait(pool: *mut c_void, task: *mut c_void, timeout_ns: u64, result: *mut usize) -> u8;
}

// ABI storage, initialized only after Pending has a stable Arc
// address. The Zig-reported size and alignment are checked before use.
#[repr(C, align(16))]
struct ZigPsoTestNode(std::cell::UnsafeCell<[std::mem::MaybeUninit<u8>; 256]>);

impl ZigPsoTestNode {
    fn new() -> Self { Self(std::cell::UnsafeCell::new([std::mem::MaybeUninit::uninit(); 256])) }
}

/// What a host pipeline is made from, and the host pipeline once made.
pub(crate) struct Pending {
    shaders: Vec<Arc<Shader>>,
    pub(crate) graphics: Option<Box<GraphicsState>>,
    zig_task: ZigPsoTestNode,
    zig_task_init: Once,
    fallback_lock: Mutex<()>,
    #[cfg(test)]
    zig_test_node: ZigPsoTestNode,
    made: OnceLock<Option<Box<HostPipeline>>>,
    /// What identifies it across runs (shader containers and state).
    key: String,
    /// The frame a draw or dispatch first asked for it in ([`first_ask`]).
    asked: AtomicU64,
    /// It was made with nothing asking for it and released
    /// ([`Pending::make`]): the title's creation of it queues it no more
    /// ([`queue`]), the first draw or dispatch with it does.
    warmed: AtomicBool,
    /// A draw or dispatch of an earlier run used it ([`used`]): made before
    /// the title's world and kept, not released for its blob.
    used: AtomicBool,
    /// Draws and dispatches dropped while it was being made: how many, the
    /// first and the last frame ([`note_dropped`]).
    #[cfg(feature = "diagnostics")]
    dropped: Mutex<Option<(u64, u64, u64)>>,
    /// A budgeted wait already dropped a draw or dispatch with this
    /// pipeline: never budget-drop it again (`ready` waits in full), so a
    /// one-time draw unknown to [`Pending::lasting`] can only be lost once
    /// per pipeline, not forever (#335).
    dropped_once: AtomicBool,
    /// The quad mask variant of this one's pipeline ([`Pending::quad_of`]),
    /// made with its graphics state.
    base: Option<Arc<Pending>>,
}

// SAFETY: D3D12 objects are free-threaded; the graphics state (whose input
// elements point into its own names) is only read after creation.
unsafe impl Send for Pending {}
// SAFETY: as above.
unsafe impl Sync for Pending {}

impl Pending {
    pub(crate) fn new(shaders: Vec<Arc<Shader>>, graphics: Option<Box<GraphicsState>>) -> Pending {
        let key = key_of(shaders.iter().map(|s| (s.stage, s.hash.as_str())), graphics.as_deref());
        Pending {
            shaders,
            graphics,
            zig_task: ZigPsoTestNode::new(),
            zig_task_init: Once::new(),
            fallback_lock: Mutex::new(()),
            #[cfg(test)]
            zig_test_node: ZigPsoTestNode::new(),
            made: OnceLock::new(),
            key,
            asked: AtomicU64::new(u64::MAX),
            warmed: AtomicBool::new(false),
            used: AtomicBool::new(false),
            #[cfg(feature = "diagnostics")]
            dropped: Mutex::new(None),
            dropped_once: AtomicBool::new(false),
            base: None,
        }
    }

    /// What the quad mask variant of `base`'s host pipeline is made from
    /// (`super::quad_pipeline`): the same shaders and graphics state, and a key
    /// of its own.
    pub(crate) fn quad_of(base: &Arc<Pending>) -> Pending {
        Pending {
            shaders: base.shaders.clone(),
            graphics: None,
            zig_task: ZigPsoTestNode::new(),
            zig_task_init: Once::new(),
            fallback_lock: Mutex::new(()),
            #[cfg(test)]
            zig_test_node: ZigPsoTestNode::new(),
            made: OnceLock::new(),
            key: quad_key(&base.key),
            asked: AtomicU64::new(u64::MAX),
            warmed: AtomicBool::new(false),
            used: AtomicBool::new(false),
            #[cfg(feature = "diagnostics")]
            dropped: Mutex::new(None),
            dropped_once: AtomicBool::new(false),
            base: Some(base.clone()),
        }
    }

    /// What identifies it across runs ([`key_of`]).
    pub(crate) fn key(&self) -> &str {
        &self.key
    }

    /// The intrusive task is initialized only after the Pending is held in a
    /// stable Arc allocation. Callers retain their Arc across every ABI call.
    fn managed_task(&self) -> *mut std::ffi::c_void {
        let task = self.zig_task.0.get().cast::<std::ffi::c_void>();
        self.zig_task_init.call_once(|| unsafe { larp_pso_managed_task_init(task) });
        task
    }

    /// Compile without publishing the result to `made`. The returned COM
    /// objects remain owned by this invocation until its caller decides to
    /// publish or discard them. `passed` distinguishes the warm-blob shortcut
    /// from a real driver/translation failure.
    fn compile_staged(&self, warming: bool) -> (Option<HostPipeline>, bool) {
        super::blobs::unless_on_disk(warming, || self.compile_host())
    }

    fn compile_host(&self) -> Option<HostPipeline> {
        match &self.base {
            None => HostPipeline::new(&self.shaders, self.graphics.as_deref(), false),
            Some(base) => {
                let made = HostPipeline::new(&self.shaders, base.graphics.as_deref(), true);
                if let Some(p) = &made {
                    tracing::debug!(shaders = ?self.shaders, pixel_stage_added = p.quad_stage, "quad mask variant: made");
                    #[cfg(feature = "diagnostics")]
                    crate::draw::quad_variant_made(p.quad_stage);
                }
                made
            }
        }
    }

    /// Borrowed managed-ABI callback. The scheduler owns a separate Arc token
    /// until reclaim; the staged Box is either published or disposed by Zig.
    unsafe extern "C" fn zig_compile(_: *mut std::ffi::c_void, token: usize, _: u64, requested: u8, out: *mut usize) -> u8 {
        let pending = unsafe { &*(token as *const Pending) };
        thread_local! {
            static PRIORITY: () = {
                #[cfg(windows)]
                unsafe {
                    use windows::Win32::System::Threading::*;
                    let _ = SetThreadPriority(GetCurrentThread(), THREAD_PRIORITY_BELOW_NORMAL);
                }
            };
        }
        PRIORITY.with(|_| {});
        BUSY.fetch_add(1, Ordering::Relaxed);
        let began = Instant::now();
        // No Rust panic may cross the C ABI. A failed compile is retained as
        // failure, rather than misclassified as a discardable warmup.
        let status = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
            if let Some(why) = left_out(&pending.shaders) {
                tracing::info!(pipeline = %pending.key, reason = why, "pipeline: left out");
                return 0;
            }
            let discardable = requested == 0 && !pending.computes() && !pending.used.load(Ordering::Relaxed);
            let (made, passed) = pending.compile_staged(discardable);
            if passed { return 3; }
            let Some(made) = made else { return 0; };
            unsafe { *out = Box::into_raw(Box::new(made)) as usize; }
            if discardable { 2 } else { 1 }
        })).unwrap_or(0);
        BUSY.fetch_sub(1, Ordering::Relaxed);
        WORKER_NS[1].fetch_add(u64::try_from(began.elapsed().as_nanos()).unwrap_or(u64::MAX), Ordering::Relaxed);
        status
    }

    /// Runs under the Zig queue mutex: no driver call, COM release, blocking,
    /// pool reentry or unwinding. On rejection the original pointer remains
    /// owned by Zig so its dispose callback can release it outside the lock.
    unsafe extern "C" fn zig_publish(_: *mut std::ffi::c_void, token: usize, _: u64, result: usize, success: u8) -> u8 {
        let pending = unsafe { &*(token as *const Pending) };
        if success == 0 {
            return u8::from(pending.made.set(None).is_ok());
        }
        if result == 0 { return 0; }
        let pipeline = unsafe { Box::from_raw(result as *mut HostPipeline) };
        match pending.made.set(Some(pipeline)) {
            Ok(()) => {
                let counter = if pending.computes() { &KEPT_COMPUTE } else { &KEPT_FOR_DRAWS };
                counter.fetch_add(1, Ordering::Relaxed);
                1
            },
            Err(Some(pipeline)) => { let _ = Box::into_raw(pipeline); 0 },
            Err(None) => unreachable!(),
        }
    }

    unsafe extern "C" fn zig_dispose(_: *mut std::ffi::c_void, result: usize) {
        if result != 0 {
            RELEASED.fetch_add(1, Ordering::Relaxed);
            drop(unsafe { Box::from_raw(result as *mut HostPipeline) });
        }
    }

    unsafe extern "C" fn zig_reclaim(_: *mut std::ffi::c_void, token: usize) {
        let pending = unsafe { Arc::from_raw(token as *const Pending) };
        if pending.made.get().is_none() && pending.asked.load(Ordering::Relaxed) == u64::MAX
            && !pending.computes() && !pending.used.load(Ordering::Relaxed) {
            pending.warmed.store(true, Ordering::Relaxed);
        }
        drop(pending);
        finished();
    }

    /// Synchronous fallback used only when the managed pool cannot start or
    /// its generation space is exhausted. Requests set `asked` before taking
    /// this lock, so a request racing a discarded warmup compiles afterwards.
    pub(super) fn make(&self) {
        let _held = self.fallback_lock.lock().unwrap_or_else(|e| e.into_inner());
        if self.made.get().is_some() { return; }
        struct FallbackActivity;
        impl Drop for FallbackActivity {
            fn drop(&mut self) { HERE_NOW.fetch_sub(1, Ordering::Relaxed); }
        }
        HERE_NOW.fetch_add(1, Ordering::Relaxed);
        MADE_HERE.fetch_add(1, Ordering::Relaxed);
        let _activity = FallbackActivity;
        if let Some(why) = left_out(&self.shaders) {
            tracing::info!(pipeline = %self.key, reason = why, "pipeline: left out");
            let _ = self.made.set(None);
            return;
        }
        let warming = !self.computes() && !self.used.load(Ordering::Relaxed)
            && self.asked.load(Ordering::Relaxed) == u64::MAX;
        let (mut made, passed) = self.compile_staged(warming);
        if passed {
            if self.asked.load(Ordering::Relaxed) == u64::MAX {
                self.warmed.store(true, Ordering::Relaxed);
                return;
            }
            made = self.compile_host();
        }
        let compute = made.is_some() && self.computes();
        if made.is_none() || compute || self.used.load(Ordering::Relaxed) || self.asked.load(Ordering::Relaxed) != u64::MAX {
            let kept = if compute { &KEPT_COMPUTE } else { &KEPT_FOR_DRAWS };
            kept.fetch_add(u64::from(made.is_some()), Ordering::Relaxed);
            let _ = self.made.set(made.map(Box::new));
        } else {
            self.warmed.store(true, Ordering::Relaxed);
            RELEASED.fetch_add(1, Ordering::Relaxed);
            drop(made);
        }
    }

    /// Whether it is a compute pipeline.
    pub(super) fn computes(&self) -> bool {
        matches!(self.shaders.as_slice(), [only] if only.stage == "compute")
    }

    /// Whether what a draw or dispatch with it would have written can be
    /// lost for good when it is dropped ([`wait_lasting`]): a dispatch's
    /// results are read by later passes and frames, and the title's
    /// decoration bake draws its characters' skin once, while it loads.
    fn lasting(&self) -> bool {
        self.computes()
            || self.shaders.iter().any(|s| crate::draw::BAKE_PIXEL_SHADERS.contains(&s.hash.as_str()))
    }

    /// Its shaders with the title's names for them, from their containers
    /// (diagnostics).
    #[cfg(feature = "diagnostics")]
    fn named(&self) -> String {
        let named: Vec<String> = self
            .shaders
            .iter()
            .map(|s| format!("{} {} {}", s.stage, s.hash, entry_name(&s.container).unwrap_or("?")))
            .collect();
        named.join(", ")
    }
}

/// Run an offline batch on a managed pool. `None` means pool
/// initialization failed, so the caller may use its existing synchronous
/// fallback. Accepted tasks keep their Arc token until release; the batch only
/// completes after every accepted callback and disposal have returned.
pub(super) fn precompile_managed(todo: &[Arc<Pending>], jobs: usize, progress: &AtomicUsize) -> Option<Result<(), String>> {
    use std::ffi::c_void;
    unsafe extern "C" {
        fn larp_pso_managed_task_size() -> usize;
        fn larp_pso_managed_task_align() -> usize;
        fn larp_pso_managed_task_init(task: *mut c_void);
        fn larp_pso_managed_warm(pool: *mut c_void, task: *mut c_void, token: usize) -> u8;
        fn larp_pso_managed_destroy(pool: *mut c_void);
    }
    struct Batch<'a> { remaining: Mutex<usize>, done: Condvar, progress: &'a AtomicUsize }
    unsafe extern "C" fn release(context: *mut c_void, token: usize) {
        // SAFETY: batch lives until destroy joins every worker; each accepted
        // token is exactly one Arc::into_raw and is returned once here.
        let batch = unsafe { &*context.cast::<Batch<'_>>() };
        drop(unsafe { Arc::from_raw(token as *const Pending) });
        batch.progress.fetch_add(1, Ordering::Relaxed);
        let mut remaining = batch.remaining.lock().unwrap_or_else(|e| e.into_inner());
        *remaining -= 1;
        if *remaining == 0 { batch.done.notify_all(); }
    }
    struct Pool(*mut c_void);
    impl Drop for Pool {
        fn drop(&mut self) { unsafe { larp_pso_managed_destroy(self.0) } }
    }
    if todo.is_empty() { return Some(Ok(())); }
    if unsafe { larp_pso_managed_task_size() } > std::mem::size_of::<ZigPsoTestNode>()
        || unsafe { larp_pso_managed_task_align() } > std::mem::align_of::<ZigPsoTestNode>() {
        return Some(Err("managed PSO task storage has an incompatible layout".into()));
    }
    let batch = Batch { remaining: Mutex::new(todo.len()), done: Condvar::new(), progress };
    let pool = unsafe { larp_pso_managed_create_configured(std::ptr::from_ref(&batch).cast_mut().cast(), Pending::zig_compile, Pending::zig_dispose, release, Pending::zig_publish, jobs.clamp(1, 32), worker_stack().unwrap_or(0)) };
    if pool.is_null() { return None; }
    let guard = Pool(pool);
    let mut submitted = 0usize;
    for pending in todo {
        // Each offline Pending is new and never submitted elsewhere. The Arc
        // keeps its embedded ABI storage stable until the pool is drained.
        let task = pending.managed_task();
        let token = Arc::into_raw(Arc::clone(pending)) as usize;
        if unsafe { larp_pso_managed_warm(pool, task, token) } != 1 {
            drop(unsafe { Arc::from_raw(token as *const Pending) });
            break;
        }
        submitted += 1;
    }
    let mut remaining = batch.remaining.lock().unwrap_or_else(|e| e.into_inner());
    *remaining -= todo.len() - submitted;
    while *remaining != 0 {
        remaining = batch.done.wait(remaining).unwrap_or_else(|e| e.into_inner());
    }
    drop(remaining);
    drop(guard);
    Some(if submitted == todo.len() { Ok(()) } else { Err("managed PSO precompile submission failed".into()) })
}

/// What identifies a title pipeline across runs: its shaders, by stage and
/// container hash, and all its graphics state holds.
pub(crate) fn key_of<'a>(shaders: impl Iterator<Item = (&'a str, &'a str)>, graphics: Option<&GraphicsState>) -> String {
    let mut key = blake3::Hasher::new();
    for (stage, hash) in shaders {
        key.update(stage.as_bytes());
        key.update(hash.as_bytes());
    }
    key.update(graphics.map(|g| g.describe()).unwrap_or_default().as_bytes());
    key.finalize().to_hex()[..32].to_owned()
}

/// The title's name of a shader (`PS_<name>_<hash>_Wrapped`), as its
/// container holds it.
pub(crate) fn entry_name(container: &[u8]) -> Option<&str> {
    const END: &[u8] = b"_Wrapped";
    let end = container.windows(END.len()).position(|w| w == END)? + END.len();
    let start = container[..end]
        .iter()
        .rposition(|b| !(b.is_ascii_alphanumeric() || *b == b'_'))
        .map_or(0, |i| i + 1);
    std::str::from_utf8(&container[start..end]).ok()
}

/// A draw or dispatch with `p` was dropped while it was being made
/// (diagnostics): its first such drop is said at once, with the shaders'
/// names; how many there were, and in which frames, when it is made. (The
/// frame lines' counts of drops by reason cover one second in five.)
#[cfg(feature = "diagnostics")]
pub(crate) fn note_dropped(p: &Pending) {
    let frame = crate::frame::current();
    let mut dropped = p.dropped.lock().unwrap_or_else(|e| e.into_inner());
    if let Some((count, _, last)) = dropped.as_mut() {
        *count += 1;
        *last = frame;
        return;
    }
    *dropped = Some((1, frame, frame));
    drop(dropped);
    tracing::debug!(
        frame,
        lasting = p.lasting(),
        shaders = %p.named(),
        "pipeline: a draw or dispatch dropped while it is being made (the first with this pipeline)"
    );
}

/// Whether the host refused `p` for good (or a shader of it does not translate): it was made
/// and has no host pipeline.
pub(crate) fn refused(p: &Pending) -> bool {
    matches!(p.made.get(), Some(None))
}

/// Why a pipeline has no host pipeline (diagnostics): its shaders that do
/// not translate, else "refused" or "being made"; `None` if it has one.
#[cfg(feature = "diagnostics")]
pub(crate) fn missing(p: &Pending) -> Option<String> {
    match p.made.get() {
        Some(Some(_)) => None,
        None => Some("being made".into()),
        Some(None) => {
            let failed: Vec<String> = p
                .shaders
                .iter()
                .filter(|s| matches!(s.translated.get(), Some(None)))
                .map(|s| format!("{} {}", s.stage, s.hash))
                .collect();
            Some(if failed.is_empty() {
                format!("refused {:?}", p.shaders)
            } else {
                failed.join(" + ")
            })
        }
    }
}

/// Graphics pipelines kept for the draws that asked for them, compute
/// pipelines (all kept), and the graphics pipelines released as soon as
/// made because nothing had asked ([`Pending::make`]).
static KEPT_FOR_DRAWS: AtomicU64 = AtomicU64::new(0);
static KEPT_COMPUTE: AtomicU64 = AtomicU64::new(0);
static RELEASED: AtomicU64 = AtomicU64::new(0);


/// Waiting allowed per title frame, over all threads.
const WAIT_BUDGET: Duration = Duration::from_millis(500);

/// Pipelines queued and not made yet.
static WAITING: AtomicU64 = AtomicU64::new(0);

/// Pipelines queued and not made yet (for the frame line).
pub(crate) fn waiting() -> u64 {
    WAITING.load(Ordering::Relaxed)
}

/// The host pipeline if it is made (or is made within the frame's budget);
/// queues it on first use.
pub(crate) fn ready(p: &Arc<Pending>) -> Option<&HostPipeline> {
    let frame = crate::frame::current();
    if p.asked.load(Ordering::Relaxed) == u64::MAX
        && p.asked.compare_exchange(u64::MAX, frame, Ordering::Relaxed, Ordering::Relaxed).is_ok()
    {
        match &p.base {
            // The next start makes the variant with its pipeline ([`listed`]).
            Some(base) => super::created::note_quad(&base.key),
            // And this one before the title's world, kept.
            None => super::created::note_used(&p.key),
        }
    }
    if p.made.get().is_none() {
        start(p, REQUESTED);
        let cull = p.shaders.iter().any(|s| s.cull) && crate::cullfirst::on();
        if skips_while_made(p, cull) {
            note_skip();
            return None;
        }
        // (`LARP_CULL_FIRST`) The culling chain waits however long, the title's watchdog fed or not.
        let full = waits_for_all() || cull;
        if !full
            && !p.lasting()
            && !p.dropped_once.load(Ordering::Relaxed)
            && let Some(budget) = pipeline_wait_budget()
        {
            wait_budgeted(p, frame, budget);
            if p.made.get().is_none() {
                // This pipeline has now lost a draw to the budget once;
                // the next ask waits in full (below), so an unknown
                // one-time draw can only be lost once, never forever.
                p.dropped_once.store(true, Ordering::Relaxed);
            }
        } else if full {
            wait_for(p, frame);
        } else {
            wait(p, frame);
            if p.made.get().is_none() && p.lasting() && p.asked.load(Ordering::Relaxed) == frame {
                wait_lasting(p, frame);
            }
        }
    }
    p.made.get()?.as_deref()
}

fn parse_wait_budget(raw: Option<&str>) -> Option<Duration> {
    let ms = raw?.trim().parse::<u64>().ok()?;
    (ms > 0).then(|| Duration::from_millis(ms))
}

/// Opt-in per-frame wait budget (`LARP_PIPELINE_WAIT_MS=<ms>`) for
/// non-lasting graphics pipelines. Unset or 0 keeps the default wait path.
fn pipeline_wait_budget() -> Option<Duration> {
    static BUDGET: OnceLock<Option<Duration>> = OnceLock::new();
    *BUDGET.get_or_init(|| {
        let budget = parse_wait_budget(std::env::var("LARP_PIPELINE_WAIT_MS").ok().as_deref());
        if let Some(d) = budget {
            tracing::info!(
                budget_ms = d.as_millis() as u64,
                "pipelines: graphics pipelines use opt-in per-frame wait budget (LARP_PIPELINE_WAIT_MS)"
            );
        }
        budget
    })
}

/// `LARP_COMPILE_ASYNC` (on; `=0`: every draw waits as before): an ordinary
/// draw whose pipeline is not made yet is skipped while the workers make it
/// (asked for ahead of the queue, [`start`]), so no title thread compiles
/// at a first draw (a first start's world entry: a 7.7 s frame and 108
/// frames over 50 ms in its first five minutes, LP2). What would be lost
/// for good still waits: the culling chain (`cull`, `crate::cullfirst`:
/// trees and objects flicker without it), compute and bake draws
/// ([`Pending::lasting`]) and passes over the screen
/// (`GraphicsState::screen_pass`). A quad mask variant not made yet is
/// drawn whole meanwhile (`State::quad_pipeline`).
fn skips_while_made(p: &Pending, cull: bool) -> bool {
    static ON: OnceLock<bool> = OnceLock::new();
    let on = *ON.get_or_init(|| {
        let on = crate::switch_on("LARP_COMPILE_ASYNC");
        tracing::info!(on, "pipelines: a draw whose pipeline is not made yet is skipped while the workers make it (LARP_COMPILE_ASYNC)");
        on
    });
    let graphics = p.graphics.as_deref().or_else(|| p.base.as_ref().and_then(|b| b.graphics.as_deref()));
    on && !cull && !p.lasting() && graphics.is_some_and(|g| !g.screen_pass())
}

/// Draws skipped while their pipeline was made ([`skips_while_made`]);
/// said at the first and then every 1,000th (their frames' drops are in the
/// frame lines' "without a host pipeline" too).
static SKIPPED: AtomicU64 = AtomicU64::new(0);

fn note_skip() {
    let n = SKIPPED.fetch_add(1, Ordering::Relaxed) + 1;
    if n == 1 || n.is_multiple_of(1000) {
        tracing::info!(skipped = n, being_made = WAITING.load(Ordering::Relaxed), "pipelines: draws skipped while their pipeline is made on the workers");
    }
}

/// Whether a draw or dispatch whose pipeline is being made waits for it,
/// however long that takes: nothing is dropped for a pipeline that is
/// being made. On where the title's watchdog can be fed
/// ([`feed_watchdog_at`]: this build of the title); otherwise the frame's
/// budget ([`wait`]) and the waits past it ([`wait_lasting`]).
///
/// Two cold runs dropped the first frames of work the title
/// sets up once and then carries from frame to frame (hair strands, the
/// sky's and the lights' caches), and stayed wrong minutes after every
/// pipeline was made (hair broken, the scene darker); a warm run,
/// same build, dropped almost nothing and was right. A warm run's late
/// pipeline is rare (18 first drops in all of it) and costs one load or
/// compile (a tenth of a second mostly; graphics ones are made on the
/// waiting thread), so it is waited for too.
fn waits_for_all() -> bool {
    static ON: OnceLock<bool> = OnceLock::new();
    *ON.get_or_init(|| {
        let on = HEARTBEAT.load(Ordering::Relaxed) != 0;
        tracing::info!(
            on,
            "pipelines: draws and dispatches wait for every pipeline being made, however long (where the title's \
             watchdog is fed)"
        );
        on
    })
}

/// The title's watchdog heartbeat (0: not known for this build).
static HEARTBEAT: AtomicUsize = AtomicUsize::new(0);

/// The title's watchdog heartbeat is at `at` (`larp_loader::watchdog_heartbeat`).
pub(crate) fn feed_watchdog_at(at: usize) {
    HEARTBEAT.store(at, Ordering::Relaxed);
    feeder();
}

/// Whether the watchdog is fed for the whole run and not only while a title
/// thread waits for a pipeline: with GPU-based validation on
/// (`LARP_D3D12_GBV` with the debug layer; `crate::host`). Validation
/// patches every shader, a pipeline's first use then takes a third of a
/// second to a second with no title thread in [`wait_for`], and the
/// world's first frame outlasts the watchdog's 30 seconds (one run
/// was ended by the watchdog). A frame's time under validation
/// says nothing the watchdog should judge.
fn feeds_always() -> bool {
    static ON: OnceLock<bool> = OnceLock::new();
    *ON.get_or_init(|| {
        std::env::var_os("LARP_D3D12_DEBUG").is_some()
            && std::env::var_os("LARP_D3D12_GBV").is_some()
    })
}

/// Title threads waiting in [`wait_for`] now.
static IN_WAIT: AtomicU64 = AtomicU64::new(0);

/// A stretch of time in which title threads waited for pipelines
/// ([`wait_for`]), from the first wait to the last one's end with less
/// than a second between waits.
struct Episode {
    began: Instant,
    frame: u64,
    /// Library loads and compiles so far when it began, and those made by
    /// title threads ([`MADE_HERE`]).
    made: u64,
    here: u64,
    waits: u64,
    longest: Duration,
    /// When the last wait ended (`None` while one is under way).
    ended: Option<Instant>,
    /// When it was last said while under way ([`tell_episode`]).
    told: Option<Instant>,
}

static EPISODE: Mutex<Option<Episode>> = Mutex::new(None);

/// Library loads and compiles so far.
fn made_so_far() -> u64 {
    super::blobs::MADE.load(Ordering::Relaxed) + super::blobs::LOADED.load(Ordering::Relaxed)
}

/// Episodes under a second, and their milliseconds (said in the
/// "host pipelines: all made" line).
static SHORT: [AtomicU64; 2] = [const { AtomicU64::new(0) }; 2];

/// Waits for `p` until it is made: on this thread if no worker has taken
/// it, else until the worker is done. The watchdog is fed meanwhile
/// ([`feeder`]).
///
/// A compute pipeline is made here too, not put at the front of the queue
/// for a worker: in one cold run a thread that waited hid the title's next
/// dispatch, so one pipeline was made at a time (240 compute
/// pipelines, one or two in flight, 7 of the 8 workers idle). With every
/// pipeline queued at creation ([`created`]) the workers are all busy, and
/// a pipeline put at the front waited for one of them to come free; made
/// here, the title's next need is a compiler of its own beside the
/// workers. (The budgeted waits leave compute to the workers: a compile
/// can take many seconds, and those waits can end.)
fn wait_for(p: &Arc<Pending>, frame: u64) {
    let _zone = larp_tracy::zone!("pipeline: wait until made");
    feeder();
    if IN_WAIT.fetch_add(1, Ordering::Relaxed) == 0 {
        let mut episode = EPISODE.lock().unwrap_or_else(|e| e.into_inner());
        match episode.as_mut() {
            Some(e) => e.ended = None,
            None => {
                *episode = Some(Episode {
                    began: Instant::now(),
                    frame,
                    made: made_so_far(),
                    here: MADE_HERE.load(Ordering::Relaxed),
                    waits: 0,
                    longest: Duration::ZERO,
                    ended: None,
                    told: None,
                })
            }
        }
    }
    let started = Instant::now();
    {
        let _noted = crate::stall::doing(crate::stall::Doing::PipelineWait, frame);
        let mut said = Duration::from_secs(60);
        while p.made.get().is_none() {
            until_made(p, Duration::from_secs(1));
            if started.elapsed() >= said {
                said *= 2;
                tracing::warn!(
                    s = started.elapsed().as_secs(),
                    being_made = waiting(),
                    shaders = ?p.shaders,
                    "pipeline: a draw or dispatch is still waiting for it"
                );
            }
        }
    }
    let waited = started.elapsed();
    let mut episode = EPISODE.lock().unwrap_or_else(|e| e.into_inner());
    if let Some(e) = episode.as_mut() {
        e.waits += 1;
        e.longest = e.longest.max(waited);
        if IN_WAIT.fetch_sub(1, Ordering::Relaxed) == 1 {
            e.ended = Some(Instant::now());
        }
    } else {
        IN_WAIT.fetch_sub(1, Ordering::Relaxed);
    }
}

/// Ends the episode if no wait is under way and the last ended a second
/// ago or more: said in a line if it took a second or more.
fn end_episode() {
    let mut episode = EPISODE.lock().unwrap_or_else(|e| e.into_inner());
    let Some(e) = episode.as_ref() else { return };
    let Some(ended) = e.ended else { return };
    if IN_WAIT.load(Ordering::Relaxed) != 0 || ended.elapsed() < Duration::from_secs(1) {
        return;
    }
    let took = ended.duration_since(e.began);
    if took >= Duration::from_secs(1) {
        tracing::debug!(
            frames_begun_meanwhile = crate::frame::current().saturating_sub(e.frame),
            first_frame = e.frame,
            s = format_args!("{:.1}", took.as_secs_f64()),
            pipelines_made_meanwhile = made_so_far().saturating_sub(e.made),
            made_by_title_threads = MADE_HERE.load(Ordering::Relaxed).saturating_sub(e.here),
            waits = e.waits,
            longest_s = format_args!("{:.1}", e.longest.as_secs_f64()),
            still_being_made = waiting(),
            "pipelines: title threads waited for pipelines being made"
        );
    } else {
        SHORT[0].fetch_add(1, Ordering::Relaxed);
        SHORT[1].fetch_add(took.as_millis() as u64, Ordering::Relaxed);
    }
    *episode = None;
}

/// Says an episode under way every 30 s (its end is said by
/// [`end_episode`]; in one run it never ended, and no single wait reached
/// the minute that [`wait_for`] warns at): how long so far, the pipelines
/// made meanwhile (by anyone: loaded or compiled), and who is making what.
fn tell_episode() {
    const EVERY: Duration = Duration::from_secs(30);
    let mut episode = EPISODE.lock().unwrap_or_else(|e| e.into_inner());
    let Some(e) = episode.as_mut() else { return };
    if e.told.unwrap_or(e.began).elapsed() < EVERY {
        return;
    }
    e.told = Some(Instant::now());
    let workers = WORKERS.load(Ordering::Relaxed);
    let busy = BUSY.load(Ordering::Relaxed);
    tracing::debug!(
        s = e.began.elapsed().as_secs(),
        first_frame = e.frame,
        frames_begun_meanwhile = crate::frame::current().saturating_sub(e.frame),
        pipelines_made_meanwhile = made_so_far().saturating_sub(e.made),
        made_by_title_threads = MADE_HERE.load(Ordering::Relaxed).saturating_sub(e.here),
        waits_ended = e.waits,
        title_threads_waiting = IN_WAIT.load(Ordering::Relaxed),
        title_threads_making = HERE_NOW.load(Ordering::Relaxed),
        workers_making = busy,
        workers_idle = workers.saturating_sub(busy),
        being_made = waiting(),
        "pipelines: title threads are waiting for pipelines being made (every 30 s while it lasts)"
    );
}

/// Starts, once, the thread that feeds the title's watchdog twice a second
/// while pipelines are queued or being made ([`WAITING`]) or a title thread
/// waits for one, or all the time ([`feeds_always`]) (its heartbeat changes,
/// as when the title advances: the watchdog ends the title after 30 seconds
/// without a change), and ends the wait episodes ([`end_episode`]).
///
/// While the queue is not empty, and not only while a title thread waits
/// in here: at its start the title maps its memory pool for some hundred
/// frames' worth of time without ending a frame, in no call of ours, and
/// that stretch grows with what the workers compile beside it (2.3 s with
/// every pipeline loaded from its blob in one run; with the blobs refused
/// and compiled anew, 88 s in another, and three more were ended by
/// the watchdog 30 s into it with no wait of ours under way).
fn feeder() {
    static STARTED: std::sync::Once = std::sync::Once::new();
    STARTED.call_once(|| {
        let spawned = std::thread::Builder::new().name("larp-watchdog-feed".into()).spawn(|| {
            let mut fed = false;
            loop {
                std::thread::sleep(Duration::from_millis(500));
                let at = HEARTBEAT.load(Ordering::Relaxed);
                if at != 0
                    && (WAITING.load(Ordering::Relaxed) != 0
                        || IN_WAIT.load(Ordering::Relaxed) != 0
                        || AT_PHASES.load(Ordering::Relaxed)
                        || feeds_always())
                {
                    // SAFETY: the heartbeat of this build of the title
                    // (`larp_loader::watchdog_heartbeat`), an aligned
                    // 8-byte value in its mapped data; the title only
                    // stores times there and compares them.
                    unsafe { (*(at as *const AtomicU64)).fetch_add(1, Ordering::Relaxed) };
                    FEEDS.fetch_add(1, Ordering::Relaxed);
                    if !fed {
                        fed = true;
                        if feeds_always() {
                            tracing::info!("title's watchdog: fed for the whole run (GPU-based validation is on)");
                        } else {
                            tracing::info!("title's watchdog: fed while pipelines are being made");
                        }
                    }
                }
                end_episode();
                tell_episode();
            }
        });
        if let Err(e) = spawned {
            tracing::warn!(error = %e, "title's watchdog: no thread to feed it");
        }
    });
}

/// Times the watchdog was fed ([`feeder`]).
static FEEDS: AtomicU64 = AtomicU64::new(0);

/// The waits past the frame's budget ([`wait_lasting`]) go only to work
/// the title asks for once (as first made they did not):
///
/// - Only in the frame a pipeline is first asked for. A program the title
///   runs every frame asks again in the next one and loses one frame's
///   output; one it runs once has no next frame. At world entry in one cold run
///   753 pipelines' lasting work and 562 others
///   were dropped in one frame; "made after drops" showed most of them
///   running every frame (CS_ComputeImposterTransform: 16,294 dispatches
///   dropped over 54 frames), and 15 of the 17 waits were lost, at
///   4 s a frame, until the 60 s the run had were gone.
/// - The pipeline waited for goes to the front of the queue: it waited
///   behind the 1,145 asked for before it, which a 4 s wait cannot outlast.
/// - In place of 60 s per run: waits bank a quarter of the time that
///   passes, up to this, so later once-work (a character baked as it
///   streams in) still finds some, and frames are held for no more than a
///   quarter of any long stretch.
const LASTING_BANK: Duration = Duration::from_secs(8);

/// Puts `p`, asked for and not taken by a worker yet, at the front of the queue.
fn bump(p: &Arc<Pending>) {
    if let Some(pool) = managed_pool() {
        unsafe { larp_pso_managed_bump(pool, p.managed_task()); }
    }
}

/// Pipelines made by the title's threads in the fallback path.
static MADE_HERE: AtomicU64 = AtomicU64::new(0);
/// Title threads making a fallback pipeline now, workers making one now,
/// and workers started.
static HERE_NOW: AtomicU64 = AtomicU64::new(0);
static BUSY: AtomicU64 = AtomicU64::new(0);
static WORKERS: AtomicU64 = AtomicU64::new(0);

/// Pipelines being made now, by workers and by title threads.
pub(crate) fn making_now() -> u64 {
    BUSY.load(Ordering::Relaxed) + HERE_NOW.load(Ordering::Relaxed)
}

/// What all of a frame's waits past its budget may take ([`wait_lasting`]).
const LASTING_FRAME: Duration = Duration::from_secs(4);

/// Waits on for `p` after the frame's budget ([`wait`]) when what its draw
/// or dispatch writes would be lost for good: up to [`LASTING_FRAME`] for
/// all of a frame's such waits together, and what is banked
/// ([`LASTING_BANK`]), so no frame is held anywhere near the title's watchdog (about 30 s
/// without its main thread advancing, `larp-loader` `hooks`). A compute
/// pipeline is waited for, not made here: one can take a driver many
/// seconds, and a wait can end.
fn wait_lasting(p: &Arc<Pending>, frame: u64) {
    let _zone = larp_tracy::zone!("pipeline: wait past the frame's budget");
    /// The frame `frame_spent` is of; what was taken of it; what is
    /// banked ([`LASTING_BANK`]) and when that was last counted.
    struct Spent {
        frame: u64,
        frame_spent: Duration,
        bank: Option<(Duration, Instant)>,
    }
    static SPENT: Mutex<Spent> = Mutex::new(Spent {
        frame: u64::MAX,
        frame_spent: Duration::ZERO,
        bank: None,
    });
    let left = {
        let mut spent = SPENT.lock().unwrap_or_else(|e| e.into_inner());
        if spent.frame != frame {
            (spent.frame, spent.frame_spent) = (frame, Duration::ZERO);
        }
        let now = Instant::now();
        let (banked, at) = spent.bank.unwrap_or((LASTING_BANK, now));
        let room = (banked + now.duration_since(at) / 4).min(LASTING_BANK);
        spent.bank = Some((room, now));
        let left = LASTING_FRAME.saturating_sub(spent.frame_spent).min(room);
        spent.frame_spent += left;
        if let Some((banked, _)) = spent.bank.as_mut() {
            *banked = banked.saturating_sub(left);
        }
        left
    };
    if left.is_zero() {
        return;
    }
    let started = Instant::now();
    bump(p);
    until_made(p, left);
    let waited = started.elapsed().min(left);
    {
        let mut spent = SPENT.lock().unwrap_or_else(|e| e.into_inner());
        if spent.frame == frame {
            spent.frame_spent = spent.frame_spent.saturating_sub(left - waited);
        }
        if let Some((banked, _)) = spent.bank.as_mut() {
            *banked = (*banked + (left - waited)).min(LASTING_BANK);
        }
    }
    let kept = p.made.get().is_some();
    static ONCE: std::sync::Once = std::sync::Once::new();
    ONCE.call_once(|| {
        tracing::debug!(
            frame,
            ms = waited.as_millis() as u64,
            kept,
            "pipeline: a draw or dispatch whose loss would last waited for it past the frame's budget (the first)"
        );
    });
    KEPT[usize::from(!kept)].fetch_add(1, Ordering::Relaxed);
    KEPT_MS.fetch_add(waited.as_millis() as u64, Ordering::Relaxed);
}

/// Waits past the frames' budgets ([`wait_lasting`]) that ended with the
/// pipeline made, and those that did not; and their milliseconds.
static KEPT: [AtomicU64; 2] = [const { AtomicU64::new(0) }; 2];
static KEPT_MS: AtomicU64 = AtomicU64::new(0);

/// Waits until `p` is made or `left` has passed.
fn until_made(p: &Pending, left: Duration) {
    if p.made.get().is_some() || left.is_zero() { return; }
    if let Some(pool) = managed_pool() {
        let mut result = 0usize;
        let timeout = u64::try_from(left.as_nanos()).unwrap_or(u64::MAX);
        unsafe { larp_pso_managed_wait(pool, p.managed_task(), timeout, &mut result); }
    }
}

/// The key of the quad mask variant of the pipeline with `key`.
fn quad_key(key: &str) -> String {
    blake3::hash(format!("{key} quad mask").as_bytes()).to_hex()[..32].to_owned()
}

/// Title pipelines by key: the title's creation of one the list named
/// gets the one queued or made already, and so does a second creation of
/// the same.
static SHARED: Mutex<Option<HashMap<String, Arc<Pending>>>> = Mutex::new(None);

/// The one pipeline with `p`'s key.
pub(crate) fn shared(p: Pending) -> Arc<Pending> {
    let mut shared = SHARED.lock().unwrap_or_else(|e| e.into_inner());
    shared.get_or_insert_with(HashMap::new).entry(p.key.clone()).or_insert_with(|| Arc::new(p)).clone()
}

/// Hands `p` to the workers unless it is queued or made, or one of its
/// shaders is skipped (`LARP_SKIP_PIPELINES`).
fn queue(p: &Arc<Pending>) {
    // One made and released already has its blob: its first draw makes it.
    if p.warmed.load(Ordering::Relaxed) {
        return;
    }
    // Only the used ones ([`warm`]): the rest are made at their first draw.
    if !p.computes() && p.base.is_none() && !is_used(p) {
        return;
    }
    if super::skipped_shader(&p.shaders).is_none() && !p.shaders.is_empty() {
        start(p, QUEUED);
    }
}

/// At the title's creation of a pipeline: the one with its key, queued for
/// the workers. The first creation starts the listed ones ([`listed`]).
// The catalog test registers synthetic, non-shader payloads through the real
// creation entry points. They must not be compiled on the global worker pool.
// The opt-out is scoped to that test thread, not shared with other tests.
#[cfg(test)]
thread_local! {
    static CATALOG_ONLY: std::cell::Cell<bool> = const { std::cell::Cell::new(false) };
}

#[cfg(test)]
pub(super) fn catalog_only<T>(f: impl FnOnce() -> T) -> T {
    struct Reset(bool);
    impl Drop for Reset {
        fn drop(&mut self) { CATALOG_ONLY.with(|v| v.set(self.0)); }
    }
    CATALOG_ONLY.with(|v| {
        let _reset = Reset(v.replace(true));
        f()
    })
}

pub(crate) fn created(p: Pending) -> Arc<Pending> {
    #[cfg(test)]
    if CATALOG_ONLY.with(|v| v.get()) { return shared(p); }
    static LISTED: std::sync::Once = std::sync::Once::new();
    LISTED.call_once(listed);
    CREATED[usize::from(p.computes())].fetch_add(1, Ordering::Relaxed);
    let p = shared(p);
    queue(&p);
    p
}

/// Queues every pipeline the list of earlier runs names
/// (`super::created`), on a thread of its own, and starts the progress
/// ([`progress`]). The title creates its first pipelines in its first
/// seconds, before its menu; from then the workers have the whole set, the
/// second batch included, which the title itself creates only when its
/// world loads.
///
/// Prewarm quad mask variants ([`Pending::quad_of`]) only for pipeline
/// keys a previous draw requested. Many pipelines share render targets
/// with fading draws but never use the mask. A first request for a new
/// variant is handled by [`ready`], including its usual cache lookup.
fn listed() {
    HOLD.store(true, Ordering::Relaxed);
    let spawned = std::thread::Builder::new().name("larp-pipelines-listed".into()).spawn(|| {
        let began = Instant::now();
        if warm() == Warm::Off {
            tracing::info!("pipelines: none of the listed ones made at the start (LARP_WARM=0)");
            LISTED_QUEUED.store(true, Ordering::Relaxed);
            return;
        }
        let mut list = super::created::list();
        // Compute pipelines first: the slowest to compile (up to 14 s each).
        // shortcut: by kind, not by each one's measured time; record make times if the tail still waits on one.
        list.sort_by_key(|listed| listed.graphics().is_some());
        let bytes = super::created::container_bytes();
        let mut stored = super::created::ListedShaders::new(&bytes);
        let with_variant = super::created::keys(super::created::QUAD);
        let [mut queued, mut variants, mut without_shader] = [0u64; 3];
        for listed in &list {
            let shaders: Option<Vec<Arc<Shader>>> = listed
                .shaders
                .iter()
                .map(|(stage, hash)| stored.resolve(stage, hash))
                .collect();
            let Some(shaders) = shaders else {
                without_shader += 1;
                continue;
            };
            let p = shared(Pending::new(shaders, listed.graphics()));
            queue(&p);
            if !p.computes() && used_keys().is_some() && !p.used.load(Ordering::Relaxed) {
                // Not used by any run: made at its first draw.
                continue;
            }
            queued += 1;
            if p.graphics.is_some() && with_variant.contains(p.key()) {
                queue(&shared(Pending::quad_of(&p)));
                variants += 1;
            }
        }
        tracing::info!(
            listed = list.len(),
            queued,
            warm = ?warm(),
            used_listed = used_keys().map_or(0, HashSet::len),
            quad_mask_variants = variants,
            without_a_stored_shader = without_shader,
            ms = began.elapsed().as_millis() as u64,
            "pipelines: those of the title's creations in earlier runs are queued"
        );
        LISTED_QUEUED.store(true, Ordering::Relaxed);
    });
    if let Err(e) = spawned {
        tracing::warn!(error = %e, "pipelines: no thread to queue the listed ones");
        LISTED_QUEUED.store(true, Ordering::Relaxed);
    }
    progress();
}

/// What the start makes before the title's world (`LARP_WARM`), as DILIH's
/// `warm --used` did: unset, every compute pipeline and the graphics
/// pipelines a draw of an earlier run used (`used-pipelines.txt`), the
/// latter kept rather than released for their blobs, so the world's first
/// frames load none on the title's threads; the others are made at their
/// first draw, and listed as used from then on (a first run, with no list,
/// holds for the compute pipelines only and makes its world's at their
/// first draws). `all`: every listed one, released (as before). `0`: none.
///
/// With every listed one, a start after a translator switch held the menu
/// for some 40,000 new compiles (about an hour); runs draw with a few
/// thousand.
#[derive(Clone, Copy, Debug, PartialEq)]
enum Warm {
    Used,
    All,
    Off,
}

fn warm() -> Warm {
    static WARM: OnceLock<Warm> = OnceLock::new();
    *WARM.get_or_init(|| match std::env::var("LARP_WARM").unwrap_or_default().trim() {
        "0" | "off" => Warm::Off,
        "all" => Warm::All,
        _ => Warm::Used,
    })
}

/// The keys of the used list under [`Warm::Used`]; `None` (every pipeline
/// queued, as before) otherwise.
///
/// A first start held for every listed one when no list was written yet:
/// after a translator change, 39,000 translations at about 20 a second.
fn used_keys() -> Option<&'static HashSet<String>> {
    static USED: OnceLock<Option<HashSet<String>>> = OnceLock::new();
    USED.get_or_init(|| (warm() == Warm::Used).then(|| super::created::keys(super::created::USED))).as_ref()
}

/// Whether `p` is to be queued under the used list ([`used_keys`]), and
/// marks it used if so.
fn is_used(p: &Pending) -> bool {
    used_keys().is_none_or(|keys| {
        let used = keys.contains(&p.key);
        if used {
            p.used.store(true, Ordering::Relaxed);
        }
        used
    })
}

/// Whether [`listed`] has queued all it had.
static LISTED_QUEUED: AtomicBool = AtomicBool::new(false);

/// Whether the title is kept at its menu ([`holding_input`]).
static HOLD: AtomicBool = AtomicBool::new(false);

/// Whether the title gets no input yet: from its first creation of a
/// pipeline until the workers' queue has been empty for [`HOLD_EMPTY`]
/// with the listed pipelines queued. The title's menu shows and its world
/// does not start; the menu's own first batch is created within 4 s of
/// the first creation (58,003 graphics pipelines), far
/// faster than the workers make it, so a queue that long empty has no
/// more coming before a button is pressed. Held once: the pipelines the title creates
/// later (the second batch of a first run, with no list; tens in play)
/// are made beside the title.
pub fn holding_input() -> bool {
    HOLD.load(Ordering::Relaxed)
}

const HOLD_EMPTY: Duration = Duration::from_secs(3);

/// Whether the title stands in [`wait_until_all_made`] (its watchdog is
/// fed meanwhile, [`feeder`]).
static AT_PHASES: AtomicBool = AtomicBool::new(false);

/// Returns when no pipeline is queued or being made: called on the
/// title's thread where the title itself waits for all its pipeline jobs,
/// at the end of the routine that builds its render phases
/// (`frame_render_phases_create`).
/// That routine's constructors create the
/// title's second batch, some 23,500 pipelines, after the start is
/// pressed, and then wait with no limit for the console's compiles; here
/// a creation returns at once, so that wait is over at once and the world
/// started 23 s later with the batch still being made. In a run whose
/// list named the batch ([`listed`]) the queue is empty by then, and this
/// returns at once; in a first run the title stands on its loading screen
/// until the batch is made, the count at the top ([`progress`]).
pub fn wait_until_all_made() {
    let began = Instant::now();
    let waiting = WAITING.load(Ordering::Relaxed);
    feeder();
    AT_PHASES.store(true, Ordering::Relaxed);
    while WAITING.load(Ordering::Relaxed) > 0 {
        std::thread::sleep(Duration::from_millis(50));
    }
    AT_PHASES.store(false, Ordering::Relaxed);
    tracing::info!(
        queued_at_its_start = waiting,
        ms = began.elapsed().as_millis() as u64,
        "pipelines: the title's render phases are built, it was held until every queued pipeline was made"
    );
}

/// Pipelines made of those ever queued (by workers and by title threads).
static FINISHED: AtomicU64 = AtomicU64::new(0);

/// One left the queue made.
fn finished() {
    FINISHED.fetch_add(1, Ordering::Relaxed);
    if WAITING.fetch_sub(1, Ordering::Relaxed) == 1 {
        say_drained();
    }
}

/// Starts the thread that shows the queue's progress across the top of
/// the picture while pipelines are being made, a bar and "made / of" for
/// the batch since the queue was last empty (while the title is held, and
/// later for a batch of [`SHOWN_FROM`] or more), and that ends the hold.
fn progress() {
    /// A batch smaller than this after the hold is not shown: a handful
    /// made in play would flash the bar.
    const SHOWN_FROM: u64 = 10;
    let spawned = std::thread::Builder::new().name("larp-pipelines-progress".into()).spawn(|| {
        // What was finished when the batch began, and since when the queue is empty.
        let mut batch_from = FINISHED.load(Ordering::Relaxed);
        let mut batch_made_from = super::blobs::MADE.load(Ordering::Relaxed);
        let mut batch_loaded_from = super::blobs::LOADED.load(Ordering::Relaxed);
        let mut empty_since: Option<Instant> = None;
        let mut shown: Option<(u64, u64, bool)> = None;
        loop {
            std::thread::sleep(Duration::from_millis(250));
            let waiting = WAITING.load(Ordering::Relaxed);
            let made = FINISHED.load(Ordering::Relaxed).saturating_sub(batch_from);
            let of = made + waiting;
            // Mostly read from the driver's cache, not compiled: said so.
            let compiled = super::blobs::MADE.load(Ordering::Relaxed).saturating_sub(batch_made_from);
            let loaded = super::blobs::LOADED.load(Ordering::Relaxed).saturating_sub(batch_loaded_from);
            let loading_cache = loaded > 0 && loaded >= compiled;
            let hold = HOLD.load(Ordering::Relaxed);
            if waiting == 0 {
                let since = *empty_since.get_or_insert_with(Instant::now);
                if hold && LISTED_QUEUED.load(Ordering::Relaxed) && since.elapsed() >= HOLD_EMPTY {
                    HOLD.store(false, Ordering::Relaxed);
                    tracing::info!(made, "pipelines: every queued one is made, the title gets its input");
                    if std::env::var_os("LARP_PRELOAD").is_some_and(|v| v != "0") {
                        preload_done(made);
                    }
                }
                if !HOLD.load(Ordering::Relaxed) {
                    batch_from = FINISHED.load(Ordering::Relaxed);
                    batch_made_from = super::blobs::MADE.load(Ordering::Relaxed);
                    batch_loaded_from = super::blobs::LOADED.load(Ordering::Relaxed);
                    if shown.take().is_some() {
                        crate::overlay::hide_top();
                    }
                    continue;
                }
            } else {
                empty_since = None;
            }
            if (hold || of >= SHOWN_FROM) && shown != Some((made, of, loading_cache)) {
                shown = Some((made, of, loading_cache));
                crate::overlay::show_at_top(progress_panel(made, of, loading_cache));
            }
        }
    });
    if let Err(e) = spawned {
        tracing::warn!(error = %e, "pipelines: no thread for their progress, the title is not held at its menu");
        HOLD.store(false, Ordering::Relaxed);
    }
}

/// The progress panel: the count, and a bar under it.
fn progress_panel(made: u64, of: u64, loading_cache: bool) -> crate::overlay::Panel {
    use crate::overlay::{Band, Panel, Row, Span, Tone};
    const COLUMNS: u16 = 40;
    let count = format!("{made} / {of}");
    let filled = if of == 0 { u16::MAX } else { (made * u64::from(u16::MAX) / of) as u16 };
    Panel {
        columns: COLUMNS,
        rows: vec![
            Row {
                band: Band::Plain,
                spans: vec![
                    Span {
                        column: 0,
                        text: if loading_cache { "Loading cached pipelines" } else { "Compiling pipelines" }.into(),
                        tone: Tone::Text,
                    },
                    Span { column: COLUMNS - count.len() as u16, text: count, tone: Tone::Value },
                ],
            },
            Row { band: Band::Meter { parts: vec![(filled, [120, 170, 255])], mark: None, thick: 4 }, spans: Vec::new() },
        ],
    }
}

/// Title pipelines created (with shaders): graphics and mesh, compute.
static CREATED: [AtomicU64; 2] = [const { AtomicU64::new(0) }; 2];

/// Waits for `p` while frame `frame` has budget left ([`WAIT_BUDGET`]).
///
/// The frame's budget is one for all threads together: a thread that
/// waits takes what is left of it and gives back what it did not use.
/// Counted only when a wait had ended, the budget was one per thread: each
/// of the title's five recording threads began its first wait of a frame
/// with nothing counted yet and waited the whole half second, 2.5 s of
/// waiting in every frame in which pipelines were being made (several runs:
/// "2504 ms waiting for pipelines" in each such frame).
fn run_with_frame_budget(
    spent_lock: &Mutex<(u64, Duration)>,
    budget: Duration,
    frame: u64,
    f: impl FnOnce(Duration),
) {
    let left = {
        let mut spent = spent_lock.lock().unwrap_or_else(|e| e.into_inner());
        if spent.0 != frame {
            *spent = (frame, Duration::ZERO);
        }
        let left = budget.saturating_sub(spent.1);
        spent.1 += left;
        left
    };
    if left.is_zero() {
        return;
    }
    let started = Instant::now();
    f(left);
    let waited = started.elapsed().min(left);
    {
        let mut spent = spent_lock.lock().unwrap_or_else(|e| e.into_inner());
        // A frame that began meanwhile has its own budget.
        if spent.0 == frame {
            spent.1 = spent.1.saturating_sub(left - waited);
        }
    }
    #[cfg(feature = "diagnostics")]
    crate::copystat::add(
        crate::copystat::C::PipelineWaitUs,
        started.elapsed().as_micros() as u64,
    );
}

fn wait(p: &Pending, frame: u64) {
    let _zone = larp_tracy::zone!("pipeline: wait in the frame's budget");
    // The frame the budget belongs to, and what was waited of it (or is
    // taken by a thread waiting now).
    static SPENT: Mutex<(u64, Duration)> = Mutex::new((u64::MAX, Duration::ZERO));
    run_with_frame_budget(&SPENT, WAIT_BUDGET, frame, |left| {
        until_made(p, left);
    });
}

/// Waits up to `budget` per title frame (shared across all threads) for a
/// worker to finish `p`, without compiling on the title thread.
fn wait_budgeted(p: &Pending, frame: u64, budget: Duration) {
    let _zone = larp_tracy::zone!("pipeline: budgeted worker wait");
    static SPENT: Mutex<(u64, Duration)> = Mutex::new((u64::MAX, Duration::ZERO));
    run_with_frame_budget(&SPENT, budget, frame, |left| {
        until_made(p, left);
    });
}

/// Where a pipeline stands with the makers.
/// Listed, or created by the title, and asked for by nothing yet.
const QUEUED: u8 = 1;
/// A draw or dispatch asks for it now.
const REQUESTED: u8 = 2;

/// The pool is intentionally process-lifetime: Pending references and in-flight
/// callbacks can outlive any individual title pipeline wrapper.
fn managed_pool() -> Option<*mut c_void> {
    static POOL: OnceLock<usize> = OnceLock::new();
    let raw = *POOL.get_or_init(|| {
        if unsafe { larp_pso_managed_task_size() } > std::mem::size_of::<ZigPsoTestNode>()
            || unsafe { larp_pso_managed_task_align() } > std::mem::align_of::<ZigPsoTestNode>() { return 0; }
        let count = worker_count();
        let pool = unsafe { larp_pso_managed_create_configured(std::ptr::null_mut(), Pending::zig_compile, Pending::zig_dispose, Pending::zig_reclaim, Pending::zig_publish, count, worker_stack().unwrap_or(0)) };
        if !pool.is_null() { WORKERS.store(count as u64, Ordering::Relaxed); }
        pool as usize
    });
    (raw != 0).then_some(raw as *mut c_void)
}

fn start(p: &Arc<Pending>, priority: u8) {
    let Some(pool) = managed_pool() else {
        // Only pool initialization failure runs the synchronous fallback.
        p.make();
        return;
    };
    let task = p.managed_task();
    let token = Arc::into_raw(Arc::clone(p)) as usize;
    // Reserve before publication: a worker may finish before submit returns.
    PEAK.fetch_max(WAITING.fetch_add(1, Ordering::Relaxed) + 1, Ordering::Relaxed);
    let status = unsafe {
        if priority == REQUESTED { larp_pso_managed_request(pool, task, token) }
        else { larp_pso_managed_warm(pool, task, token) }
    };
    if status != 1 {
        drop(unsafe { Arc::from_raw(token as *const Pending) });
        if WAITING.fetch_sub(1, Ordering::Relaxed) == 1 { say_drained(); }
        // The process-lifetime pool is never stopped. A requested rejection
        // here is the explicitly allowed generation/order exhaustion fallback.
        if priority == REQUESTED && status == 0 { p.make(); }
    }
}

/// How many workers make pipelines: three quarters of the logical
/// processors the process may run on ([`crate::cpus`]), 2 to
/// 24. A worker is busy for the whole of a compile (the driver's compiler
/// runs on the calling thread), and the whole set is
/// made while the title stands at its menu ([`holding_input`]), where it
/// has little to do itself. On a 32-thread PC (16 cores) the
/// driver's compiles run side by side, at a cost each: the 176 compute
/// pipelines over 0.2 s that one run made one or two at a time took 344 s
/// there, 427 s with eight in flight (1.24 times as long each)
/// and 710 s with 24 (an offline warm of that time on an empty cache, our
/// translation on the same threads, 2.06 times): 8 / 1.24 = 6.5 and
/// 24 / 2.06 = 11.7 compiles' worth at once. Offline, 32 threads made the
/// 83,579 listed pipelines anew in 253 s.
fn worker_count() -> usize {
    // `LARP_PRELOAD_THREADS` (a count or low/medium/high/max of the process's processors)
    // wins; else the pool's size from `cpus` (`LARP_THREADS_AUTO`).
    let logical = crate::cpus::usable();
    let auto = || crate::cpus::threads(crate::cpus::Pool::Pipelines);
    let env_val = std::env::var("LARP_PRELOAD_THREADS")
        .or_else(|_| std::env::var("LARP_PRELOAD_CPU"))
        .ok();
    let workers = match env_val.as_deref().map(|s| s.trim().to_ascii_lowercase()).as_deref() {
        Some("low") => (logical / 4).max(1),
        Some("medium" | "med") => (logical / 2).max(2),
        Some("high") => (logical * 3 / 4).clamp(2, 24),
        Some("max" | "full") => logical.clamp(2, 32),
        Some(n) => n.parse::<usize>().ok().map(|v| v.clamp(1, 32)).unwrap_or_else(auto),
        None => auto(),
    };
    tracing::info!(workers, "host pipeline workers: started");
    workers
}

/// The pipeline workers' stack size, if not the default (2 MiB).
///
/// The host driver compiles on these threads: under Wine, vkd3d-proton's
/// DXIL to SPIR-V translation recurses deep enough to pass 2 MiB on some of
/// the title's programs (taken from the Darner fork, `0a7cc751e`).
/// `LARP_WORKER_STACK_MB=<n>` sets it (`0`: the default); unset, 64 MiB
/// under Wine, the default elsewhere. Reserved, not committed: it costs
/// address space, not memory.
fn worker_stack() -> Option<usize> {
    let mb = std::env::var("LARP_WORKER_STACK_MB").ok().and_then(|v| v.trim().parse::<usize>().ok());
    match mb {
        Some(0) => None,
        Some(mb) => Some(mb.min(1024) << 20),
        None => crate::host::on_wine().then_some(64 << 20),
    }
}

/// The workers' time since the start, in ns: waiting for a pipeline to
/// make, and making them (of which the translations' and the host's are
/// `TRANSLATION_NS` and the blobs' counts). Read by [`say_drained`].
static WORKER_NS: [AtomicU64; 2] = [const { AtomicU64::new(0) }; 2];

/// The most pipelines waiting at once since the workers last ran out.
static PEAK: AtomicU64 = AtomicU64::new(0);

/// The workers ran out of work: the "host pipelines: all made" line, after
/// a batch of 10 or more.
fn say_drained() {
    use super::blobs::{LOADED, MADE};
    if PEAK.swap(0, Ordering::Relaxed) >= 10 {
        tracing::debug!(
            made = MADE.load(Ordering::Relaxed),
            loaded = LOADED.load(Ordering::Relaxed),
            made_by_title_threads = MADE_HERE.load(Ordering::Relaxed),
            kept_for_draws = KEPT_FOR_DRAWS.load(Ordering::Relaxed),
            kept_compute = KEPT_COMPUTE.load(Ordering::Relaxed),
            released_unasked = RELEASED.load(Ordering::Relaxed),
            not_made_blob_on_disk = super::blobs::PASSED_OVER.load(Ordering::Relaxed),
            lasting_waits_kept = KEPT[0].load(Ordering::Relaxed),
            lasting_waits_lost = KEPT[1].load(Ordering::Relaxed),
            lasting_wait_ms = KEPT_MS.load(Ordering::Relaxed),
            created_graphics = CREATED[0].load(Ordering::Relaxed),
            created_compute = CREATED[1].load(Ordering::Relaxed),
            short_wait_episodes = SHORT[0].load(Ordering::Relaxed),
            short_wait_episode_ms = SHORT[1].load(Ordering::Relaxed),
            watchdog_feeds = FEEDS.load(Ordering::Relaxed),
            resident_gb = format_args!("{:.1}", crate::host::private_resident() as f64 / 1e9),
            workers_waiting_s = WORKER_NS[0].load(Ordering::Relaxed) / 1_000_000_000,
            workers_making_s = WORKER_NS[1].load(Ordering::Relaxed) / 1_000_000_000,
            translating_s = super::TRANSLATION_NS[0].load(Ordering::Relaxed) / 1_000_000_000,
            waiting_for_translations_s =
                super::TRANSLATION_NS[1].load(Ordering::Relaxed) / 1_000_000_000,
            "host pipelines: all made"
        );
    }
}

/// Breakable-glass alpha prepass pixel shader that crashes AMD's `amdxc64`
/// shader compiler on RX 9060 XT / 9070 XT (RDNA 3/4). Skipped automatically
/// on AMD GPUs unless `LARP_AMD_GLASS_PREPASS=1`.
const AMD_GLASS_PREPASS: &str = "cad3ecfdcdcf2a7d";

/// Shader hashes whose pipelines are skipped via `LARP_LEAVE_OUT=<hash>[,...]`.
fn leave_out() -> &'static [String] {
    static HASHES: OnceLock<Vec<String>> = OnceLock::new();
    HASHES.get_or_init(|| {
        std::env::var("LARP_LEAVE_OUT")
            .unwrap_or_default()
            .split(',')
            .map(|h| h.trim().to_ascii_lowercase())
            .filter(|h| h.len() == 16 && h.bytes().all(|b| b.is_ascii_hexdigit()))
            .collect()
    })
}

fn amd_glass_left_out(shaders: &[Arc<Shader>]) -> bool {
    static KEEP: OnceLock<bool> = OnceLock::new();
    if *KEEP.get_or_init(|| std::env::var_os("LARP_AMD_GLASS_PREPASS").is_some_and(|v| v == "1")) {
        return false;
    }
    static IS_AMD: OnceLock<bool> = OnceLock::new();
    let is_amd = *IS_AMD.get_or_init(|| crate::host::host().is_some_and(|h| h.is_amd()));
    is_amd && shaders.iter().any(|s| s.hash.eq_ignore_ascii_case(AMD_GLASS_PREPASS))
}

fn left_out(shaders: &[Arc<Shader>]) -> Option<&'static str> {
    if !leave_out().is_empty() && shaders.iter().any(|s| leave_out().contains(&s.hash)) {
        return Some("named in LARP_LEAVE_OUT");
    }
    if amd_glass_left_out(shaders) {
        return Some("AMD amdxc64 breakable-glass prepass crash workaround (LARP_AMD_GLASS_PREPASS=1 keeps it)");
    }
    None
}

/// `LARP_PRELOAD=1` (off unless set): the run only makes the pipelines the
/// list of earlier runs names, then leaves before any input, once the
/// list and the blobs are on disk; the next start finds them all and its
/// hold at the menu is short. `LARP_PRELOAD_FLUSH_S` (default 10): how long
/// it waits for the blob writer before leaving.
fn preload_done(made: u64) {
    super::blobs::save_created();
    // The blobs are written by their own thread: give it time to drain.
    std::thread::sleep(Duration::from_secs(
        std::env::var("LARP_PRELOAD_FLUSH_S").ok().and_then(|s| s.parse().ok()).unwrap_or(10),
    ));
    tracing::info!(made, "pipelines: preload done, leaving");
    std::process::exit(0);
}

#[cfg(test)]
mod tests {
    use super::*;

    /// Exercises the actual Pending ownership layout through the prototype
    /// Zig pool. COM objects below are test doubles, never a driver PSO.
    #[cfg(feature = "zig-pso-prototype")]
    #[test]
    fn zig_pso_ffi_real_pending_and_mock_com_release() {
        use std::ffi::c_void;
        use std::sync::atomic::{AtomicBool, AtomicU32, AtomicUsize, Ordering};
        use std::time::{Duration, Instant};
        use windows::core::Interface;
        use windows::Win32::Graphics::Direct3D12::{ID3D12PipelineState, ID3D12RootSignature};

        unsafe extern "C" {
            fn larp_pso_pool_create_v3(user: *mut c_void, callback: unsafe extern "C" fn(*mut c_void, usize, usize, u64, u8, u8) -> u8, finalize: unsafe extern "C" fn(*mut c_void, usize, u64, u8), release: unsafe extern "C" fn(*mut c_void, usize), workers: usize) -> *mut c_void;
            fn larp_pso_node_size() -> usize;
            fn larp_pso_node_align() -> usize;
            fn larp_pso_node_init(node: *mut c_void);
            fn larp_pso_pool_submit_node(pool: *mut c_void, node: *mut c_void, token: usize, epoch: usize, generation: *mut u64) -> u8;
            fn larp_pso_pool_bump_node(pool: *mut c_void, node: *mut c_void, generation: u64) -> u8;
            fn larp_pso_pool_submit_warm_node(pool: *mut c_void, node: *mut c_void, token: usize, epoch: usize, generation: *mut u64) -> u8;
            fn larp_pso_pool_request_warm_node(pool: *mut c_void, node: *mut c_void, generation: u64) -> u8;
            fn larp_pso_node_wait(node: *mut c_void, generation: u64, timeout_ns: u64) -> u8;
            fn larp_pso_pool_submit(pool: *mut c_void, token: usize, epoch: usize, priority: u8) -> u8;
            fn larp_pso_pool_destroy(pool: *mut c_void);
            fn larp_pso_managed_create(user: *mut c_void, compile: unsafe extern "C" fn(*mut c_void, usize, u64, u8, *mut usize) -> u8, dispose: unsafe extern "C" fn(*mut c_void, usize), release: unsafe extern "C" fn(*mut c_void, usize), workers: usize) -> *mut c_void;
            fn larp_pso_managed_create_published(user: *mut c_void, compile: unsafe extern "C" fn(*mut c_void, usize, u64, u8, *mut usize) -> u8, dispose: unsafe extern "C" fn(*mut c_void, usize), release: unsafe extern "C" fn(*mut c_void, usize), publish: unsafe extern "C" fn(*mut c_void, usize, u64, usize, u8) -> u8, workers: usize) -> *mut c_void;
            fn larp_pso_managed_task_size() -> usize;
            fn larp_pso_managed_task_align() -> usize;
            fn larp_pso_managed_task_init(task: *mut c_void);
            fn larp_pso_managed_warm(pool: *mut c_void, task: *mut c_void, token: usize) -> u8;
            fn larp_pso_managed_request(pool: *mut c_void, task: *mut c_void, token: usize) -> u8;
            fn larp_pso_managed_wait(pool: *mut c_void, task: *mut c_void, timeout_ns: u64, result: *mut usize) -> u8;
            fn larp_pso_managed_take_result(pool: *mut c_void, task: *mut c_void) -> usize;
            fn larp_pso_managed_destroy(pool: *mut c_void);
        }

        // Only IUnknown::Release is called by this test. This object is not
        // a functional D3D12 implementation and must never reach a driver.
        #[repr(C)]
        struct VTable {
            query: unsafe extern "system" fn(*mut c_void, *const c_void, *mut *mut c_void) -> i32,
            add_ref: unsafe extern "system" fn(*mut c_void) -> u32,
            release: unsafe extern "system" fn(*mut c_void) -> u32,
        }
        #[repr(C)]
        struct FakeCom {
            vtable: *const VTable,
            refs: AtomicU32,
            releases: Arc<AtomicUsize>,
        }
        unsafe extern "system" fn query(_: *mut c_void, _: *const c_void, out: *mut *mut c_void) -> i32 {
            if !out.is_null() { unsafe { *out = std::ptr::null_mut() }; }
            0x8000_4002u32 as i32
        }
        unsafe extern "system" fn add_ref(ptr: *mut c_void) -> u32 {
            unsafe { &*ptr.cast::<FakeCom>() }.refs.fetch_add(1, Ordering::SeqCst) + 1
        }
        unsafe extern "system" fn release(ptr: *mut c_void) -> u32 {
            let obj = unsafe { &*ptr.cast::<FakeCom>() };
            let left = obj.refs.fetch_sub(1, Ordering::SeqCst) - 1;
            if left == 0 {
                obj.releases.fetch_add(1, Ordering::SeqCst);
                drop(unsafe { Box::from_raw(ptr.cast::<FakeCom>()) });
            }
            left
        }
        static VTABLE: VTable = VTable { query, add_ref, release };
        fn fake(releases: &Arc<AtomicUsize>) -> *mut c_void {
            Box::into_raw(Box::new(FakeCom { vtable: &VTABLE, refs: AtomicU32::new(1), releases: Arc::clone(releases) })).cast()
        }
        struct Hooks {
            allow: AtomicBool,
            started: AtomicBool,
            warm_started: AtomicBool,
            completed: AtomicUsize,
            borrowed: AtomicUsize,
            reclaimed: AtomicUsize,
            first_borrowed: AtomicUsize,
            second_borrowed: AtomicUsize,
            staged_owner: AtomicUsize,
            staged: Mutex<Option<super::super::host::HostPipeline>>,
            discard_entered: AtomicBool,
            hold_discard: AtomicBool,
        }
        impl Hooks {
            fn new() -> Self {
                Self {
                    allow: AtomicBool::new(false), started: AtomicBool::new(false),
                    warm_started: AtomicBool::new(false), completed: AtomicUsize::new(0),
                    borrowed: AtomicUsize::new(0), reclaimed: AtomicUsize::new(0),
                    first_borrowed: AtomicUsize::new(0), second_borrowed: AtomicUsize::new(0),
                    staged_owner: AtomicUsize::new(0), staged: Mutex::new(None),
                    discard_entered: AtomicBool::new(false), hold_discard: AtomicBool::new(false),
                }
            }
        }
        struct Pool<'a> { raw: *mut c_void, hooks: &'a Hooks }
        impl Drop for Pool<'_> {
            fn drop(&mut self) {
                self.hooks.allow.store(true, Ordering::Release);
                self.hooks.hold_discard.store(false, Ordering::Release);
                unsafe { larp_pso_pool_destroy(self.raw) };
            }
        }
        unsafe extern "C" fn process(context: *mut c_void, token: usize, _: usize, _: u64, requested: u8, borrowed: u8) -> u8 {
            let hooks = unsafe { &*context.cast::<Hooks>() };
            if borrowed != 0 && requested == 0 { hooks.warm_started.store(true, Ordering::Relaxed); }
            hooks.started.store(true, Ordering::Release);
            while !hooks.allow.load(Ordering::Acquire) { std::thread::yield_now(); }
            let success = if borrowed != 0 {
                // The managed link retains the Arc until reclaim, after both
                // ring/overflow links and their hazard scans have completed.
                let pending = unsafe { &*(token as *const Pending) };
                let staged = hooks.staged_owner.load(Ordering::Acquire) == token;
                if !staged { assert!(pending.made.get().is_some()); }
                match hooks.borrowed.fetch_add(1, Ordering::SeqCst) {
                    0 => hooks.first_borrowed.store(token, Ordering::SeqCst),
                    1 => hooks.second_borrowed.store(token, Ordering::SeqCst),
                    _ => {},
                }
                if staged { 2 } else { u8::from(pending.made.get().is_some_and(|pipeline| pipeline.is_some())) }
            } else {
                drop(unsafe { Arc::from_raw(token as *const Pending) });
                1
            };
            hooks.completed.fetch_add(1, Ordering::SeqCst);
            success
        }
        // Test-only staged result; production has not adopted this protocol.
        unsafe extern "C" fn finalize(context: *mut c_void, token: usize, _: u64, keep: u8) {
            let hooks = unsafe { &*context.cast::<Hooks>() };
            if hooks.staged_owner.load(Ordering::Acquire) != token { return; }
            let pipeline = hooks.staged.lock().unwrap().take();
            if keep != 0 {
                let pending = unsafe { &*(token as *const Pending) };
                assert!(pending.made.set(pipeline.map(Box::new)).is_ok());
            } else {
                hooks.discard_entered.store(true, Ordering::Release);
                while hooks.hold_discard.load(Ordering::Acquire) { std::thread::yield_now(); }
                drop(pipeline);
            }
        }
        unsafe extern "C" fn reclaim(context: *mut c_void, token: usize) {
            let hooks = unsafe { &*context.cast::<Hooks>() };
            hooks.reclaimed.fetch_add(1, Ordering::SeqCst);
            drop(unsafe { Arc::from_raw(token as *const Pending) });
        }
        let releases = Arc::new(AtomicUsize::new(0));
        fn fake_pipeline(releases: &Arc<AtomicUsize>) -> super::super::host::HostPipeline {
            // Only IUnknown::Release is invoked on these test doubles.
            let pso = unsafe { ID3D12PipelineState::from_raw(fake(releases)) };
            let root = unsafe { ID3D12RootSignature::from_raw(fake(releases)) };
            super::super::host::HostPipeline {
                compute: false, mesh: false, pso, root, stages: Vec::new(),
                slots: 0, inputs: Vec::new(), rects: false, name: String::new(),
                state: String::new(), samples: 1, sample_mask: u32::MAX,
                quad_stage: false, card_name: std::sync::OnceLock::new(),
            }
        }
        let pending = Arc::new(Pending::new(Vec::new(), None));
        assert!(pending.made.set(Some(Box::new(fake_pipeline(&releases)))).is_ok());
        let weak = Arc::downgrade(&pending);
        let ring_pending = Arc::new(Pending::new(Vec::new(), None));
        assert!(ring_pending.made.set(None).is_ok());
        let ring_weak = Arc::downgrade(&ring_pending);
        let node = pending.zig_test_node.0.get().cast::<c_void>();
        let ring_node = ring_pending.zig_test_node.0.get().cast::<c_void>();
        assert!(unsafe { larp_pso_node_size() } <= std::mem::size_of::<ZigPsoTestNode>());
        assert!(unsafe { larp_pso_node_align() } <= std::mem::align_of::<ZigPsoTestNode>());
        // The allocation is now stable inside Arc and is unpublished.
        unsafe { larp_pso_node_init(node); larp_pso_node_init(ring_node); }
        let hooks = Hooks::new();
        let pool = unsafe { larp_pso_pool_create_v3(std::ptr::from_ref(&hooks).cast_mut().cast(), process, finalize, reclaim, 1) };
        assert!(!pool.is_null());
        let guard = Pool { raw: pool, hooks: &hooks };
        let submit = |epoch: usize| {
            let raw = Arc::into_raw(Arc::clone(&pending)) as usize;
            let status = unsafe { larp_pso_pool_submit(pool, raw, epoch, 1) };
            if status != 1 { drop(unsafe { Arc::from_raw(raw as *const Pending) }); }
            status
        };
        assert_eq!(submit(0), 1);
        let limit = Instant::now() + Duration::from_secs(10);
        while !hooks.started.load(Ordering::Acquire) {
            assert!(Instant::now() < limit, "prototype worker did not start");
            std::thread::yield_now();
        }
        // Put an independently owned, real Pending into the FIFO ring, then
        // bump its embedded node while the only worker is still blocked.
        let ring_raw = Arc::into_raw(Arc::clone(&ring_pending)) as usize;
        let mut ring_generation = 0;
        let ring_status = unsafe { larp_pso_pool_submit_node(pool, ring_node, ring_raw, 1, &mut ring_generation) };
        if ring_status != 1 && ring_status != 2 { drop(unsafe { Arc::from_raw(ring_raw as *const Pending) }); }
        assert_eq!(ring_status, 1);
        assert_eq!(unsafe { larp_pso_pool_bump_node(pool, ring_node, ring_generation) }, 1);
        for epoch in 2..=4096 { assert_eq!(submit(epoch), 1); }
        let raw = Arc::into_raw(Arc::clone(&pending)) as usize;
        let mut generation = 0;
        let status = unsafe { larp_pso_pool_submit_node(pool, node, raw, 4097, &mut generation) };
        if status != 1 && status != 2 { drop(unsafe { Arc::from_raw(raw as *const Pending) }); }
        assert_eq!(status, 2, "full requested ring must spill into Pending node");
        assert_eq!(unsafe { larp_pso_pool_bump_node(pool, node, generation) }, 1);
        assert_eq!(unsafe { larp_pso_pool_bump_node(pool, node, generation) }, 2);
        drop(submit);
        hooks.allow.store(true, Ordering::Release);
        // Each caller retains its own Arc while waiting; the scheduler's
        // ownership may be reclaimed immediately after the callback finishes.
        assert_eq!(unsafe { larp_pso_node_wait(node, generation, 10_000_000_000) }, 1);
        assert_eq!(unsafe { larp_pso_node_wait(ring_node, ring_generation, 10_000_000_000) }, 2);
        assert_eq!(releases.load(Ordering::SeqCst), 0);
        drop(guard);
        drop(pending);
        drop(ring_pending);
        assert_eq!(hooks.completed.load(Ordering::SeqCst), 4098);
        assert_eq!(hooks.borrowed.load(Ordering::SeqCst), 2);
        assert_eq!(hooks.reclaimed.load(Ordering::SeqCst), 2);
        // The overflow bump was published last; the one-worker pool must
        // observe it before the earlier ring bump, both ahead of FIFO work.
        assert_eq!(hooks.first_borrowed.load(Ordering::SeqCst), raw);
        assert_eq!(hooks.second_borrowed.load(Ordering::SeqCst), ring_raw);
        assert!(weak.upgrade().is_none());
        assert!(ring_weak.upgrade().is_none());
        assert_eq!(releases.load(Ordering::SeqCst), 2);

        // A real Pending begins as warm work; a request made while its worker
        // callback is blocked must promote the in-flight generation.
        let warm = Arc::new(Pending::new(Vec::new(), None));
        assert!(warm.made.set(None).is_ok());
        let warm_weak = Arc::downgrade(&warm);
        let warm_node = warm.zig_test_node.0.get().cast::<c_void>();
        unsafe { larp_pso_node_init(warm_node) };
        let warm_hooks = Hooks::new();
        let warm_pool = unsafe { larp_pso_pool_create_v3(std::ptr::from_ref(&warm_hooks).cast_mut().cast(), process, finalize, reclaim, 1) };
        assert!(!warm_pool.is_null());
        let warm_guard = Pool { raw: warm_pool, hooks: &warm_hooks };
        let warm_raw = Arc::into_raw(Arc::clone(&warm)) as usize;
        let mut warm_generation = 0;
        let status = unsafe { larp_pso_pool_submit_warm_node(warm_pool, warm_node, warm_raw, 0, &mut warm_generation) };
        if status != 1 { drop(unsafe { Arc::from_raw(warm_raw as *const Pending) }); }
        assert_eq!(status, 1);
        let deadline = Instant::now() + Duration::from_secs(10);
        while !warm_hooks.started.load(Ordering::Acquire) {
            assert!(Instant::now() < deadline, "warm callback did not start");
            std::thread::yield_now();
        }
        assert!(warm_hooks.warm_started.load(Ordering::Relaxed));
        assert_eq!(unsafe { larp_pso_pool_request_warm_node(warm_pool, warm_node, warm_generation) }, 2);
        warm_hooks.allow.store(true, Ordering::Release);
        assert_eq!(unsafe { larp_pso_node_wait(warm_node, warm_generation, 10_000_000_000) }, 2);
        drop(warm_guard);
        assert_eq!(warm_hooks.borrowed.load(Ordering::SeqCst), 1);
        assert_eq!(warm_hooks.reclaimed.load(Ordering::SeqCst), 1);
        drop(warm);
        assert!(warm_weak.upgrade().is_none());

        // Hold discard finalization while a distinct Pending is requested.
        // The first node stays live and cannot be reused during retirement.
        let discarded = Arc::new(Pending::new(Vec::new(), None));
        let discarded_weak = Arc::downgrade(&discarded);
        let discarded_node = discarded.zig_test_node.0.get().cast::<c_void>();
        unsafe { larp_pso_node_init(discarded_node) };
        let discard_hooks = Hooks::new();
        *discard_hooks.staged.lock().unwrap() = Some(fake_pipeline(&releases));
        discard_hooks.staged_owner.store(Arc::as_ptr(&discarded) as usize, Ordering::Release);
        discard_hooks.allow.store(true, Ordering::Release);
        discard_hooks.hold_discard.store(true, Ordering::Release);
        let discard_pool = unsafe { larp_pso_pool_create_v3(std::ptr::from_ref(&discard_hooks).cast_mut().cast(), process, finalize, reclaim, 2) };
        assert!(!discard_pool.is_null());
        let discard_guard = Pool { raw: discard_pool, hooks: &discard_hooks };
        let discarded_raw = Arc::into_raw(Arc::clone(&discarded)) as usize;
        let mut discarded_generation = 0;
        let status = unsafe { larp_pso_pool_submit_warm_node(discard_pool, discarded_node, discarded_raw, 0, &mut discarded_generation) };
        if status != 1 { drop(unsafe { Arc::from_raw(discarded_raw as *const Pending) }); }
        assert_eq!(status, 1);
        let deadline = Instant::now() + Duration::from_secs(10);
        while !discard_hooks.discard_entered.load(Ordering::Acquire) {
            assert!(Instant::now() < deadline, "discard finalizer did not start");
            std::thread::yield_now();
        }
        assert_eq!(unsafe { larp_pso_node_wait(discarded_node, discarded_generation, 10_000_000) }, 3);
        assert_eq!(releases.load(Ordering::SeqCst), 2);
        let fresh = Arc::new(Pending::new(Vec::new(), None));
        assert!(fresh.made.set(None).is_ok());
        let fresh_node = fresh.zig_test_node.0.get().cast::<c_void>();
        unsafe { larp_pso_node_init(fresh_node) };
        let fresh_raw = Arc::into_raw(Arc::clone(&fresh)) as usize;
        let mut fresh_generation = 0;
        let status = unsafe { larp_pso_pool_submit_node(discard_pool, fresh_node, fresh_raw, 0, &mut fresh_generation) };
        if status != 1 && status != 2 { drop(unsafe { Arc::from_raw(fresh_raw as *const Pending) }); }
        assert!(status == 1 || status == 2);
        assert_eq!(unsafe { larp_pso_node_wait(fresh_node, fresh_generation, 10_000_000_000) }, 2);
        discard_hooks.hold_discard.store(false, Ordering::Release);
        drop(discard_guard);
        assert_eq!(releases.load(Ordering::SeqCst), 4);
        drop(discarded);
        drop(fresh);
        assert!(discarded_weak.upgrade().is_none());

        // Exercise the newer managed ABI with the same real Pending across a
        // discarded warmup and a requested retry. This is still a feature-gated
        // ownership test, not the production scheduler path.
        struct ManagedHooks {
            releases: Arc<AtomicUsize>,
            in_dispose: AtomicBool,
            allow_dispose: AtomicBool,
            reclaimed: AtomicUsize,
        }
        struct ManagedGuard<'a> { pool: *mut c_void, hooks: &'a ManagedHooks }
        impl Drop for ManagedGuard<'_> {
            fn drop(&mut self) {
                self.hooks.allow_dispose.store(true, Ordering::Release);
                unsafe { larp_pso_managed_destroy(self.pool) };
            }
        }
        unsafe extern "C" fn managed_compile(context: *mut c_void, _: usize, _: u64, requested: u8, out: *mut usize) -> u8 {
            let h = unsafe { &*context.cast::<ManagedHooks>() };
            let result = Box::new(fake_pipeline(&h.releases));
            unsafe { *out = Box::into_raw(result) as usize; }
            if requested == 0 { 2 } else { 1 }
        }
        unsafe extern "C" fn managed_dispose(context: *mut c_void, result: usize) {
            let h = unsafe { &*context.cast::<ManagedHooks>() };
            h.in_dispose.store(true, Ordering::Release);
            while !h.allow_dispose.load(Ordering::Acquire) { std::thread::yield_now(); }
            drop(unsafe { Box::from_raw(result as *mut super::super::host::HostPipeline) });
        }
        unsafe extern "C" fn managed_reclaim(context: *mut c_void, token: usize) {
            let h = unsafe { &*context.cast::<ManagedHooks>() };
            drop(unsafe { Arc::from_raw(token as *const Pending) });
            h.reclaimed.fetch_add(1, Ordering::Release);
        }
        let same = Arc::new(Pending::new(Vec::new(), None));
        let same_weak = Arc::downgrade(&same);
        let task = same.zig_test_node.0.get().cast::<c_void>();
        assert!(unsafe { larp_pso_managed_task_size() } <= std::mem::size_of::<ZigPsoTestNode>());
        assert!(unsafe { larp_pso_managed_task_align() } <= std::mem::align_of::<ZigPsoTestNode>());
        unsafe { larp_pso_managed_task_init(task) };
        let managed_hooks = ManagedHooks {
            releases: Arc::new(AtomicUsize::new(0)), in_dispose: AtomicBool::new(false),
            allow_dispose: AtomicBool::new(false), reclaimed: AtomicUsize::new(0),
        };
        let managed_pool = unsafe { larp_pso_managed_create(std::ptr::from_ref(&managed_hooks).cast_mut().cast(), managed_compile, managed_dispose, managed_reclaim, 2) };
        assert!(!managed_pool.is_null());
        let managed_guard = ManagedGuard { pool: managed_pool, hooks: &managed_hooks };
        let warm_raw = Arc::into_raw(Arc::clone(&same)) as usize;
        let status = unsafe { larp_pso_managed_warm(managed_pool, task, warm_raw) };
        if status != 1 { drop(unsafe { Arc::from_raw(warm_raw as *const Pending) }); }
        assert_eq!(status, 1);
        let deadline = Instant::now() + Duration::from_secs(10);
        while !managed_hooks.in_dispose.load(Ordering::Acquire) {
            assert!(Instant::now() < deadline, "managed warm discard did not begin");
            std::thread::yield_now();
        }
        let mut handle = 0;
        assert_eq!(unsafe { larp_pso_managed_wait(managed_pool, task, 1_000_000_000, &mut handle) }, 3);
        assert_eq!(managed_hooks.releases.load(Ordering::SeqCst), 0);
        let request_raw = Arc::into_raw(Arc::clone(&same)) as usize;
        assert_eq!(request_raw, warm_raw);
        let status = unsafe { larp_pso_managed_request(managed_pool, task, request_raw) };
        if status != 1 { drop(unsafe { Arc::from_raw(request_raw as *const Pending) }); }
        assert_eq!(status, 1);
        assert_eq!(unsafe { larp_pso_managed_wait(managed_pool, task, 10_000_000_000, &mut handle) }, 1);
        assert_ne!(handle, 0);
        assert_eq!(managed_hooks.releases.load(Ordering::SeqCst), 0);
        managed_hooks.allow_dispose.store(true, Ordering::Release);
        let deadline = Instant::now() + Duration::from_secs(10);
        while managed_hooks.reclaimed.load(Ordering::Acquire) != 2 {
            assert!(Instant::now() < deadline, "managed tokens were not reclaimed");
            std::thread::yield_now();
        }
        assert_eq!(managed_hooks.releases.load(Ordering::SeqCst), 2);
        let retained = unsafe { larp_pso_managed_take_result(managed_pool, task) };
        assert_eq!(retained, handle);
        drop(unsafe { Box::from_raw(retained as *mut super::super::host::HostPipeline) });
        assert_eq!(managed_hooks.releases.load(Ordering::SeqCst), 4);
        drop(managed_guard);
        drop(same);
        assert!(same_weak.upgrade().is_none());

        // The real Pending write-once slot owns the published test COM
        // objects before the managed ABI reports Ready.
        let published = Arc::new(Pending::new(Vec::new(), None));
        let published_weak = Arc::downgrade(&published);
        let published_task = published.zig_test_node.0.get().cast::<c_void>();
        unsafe { larp_pso_managed_task_init(published_task) };
        let published_hooks = ManagedHooks {
            releases: Arc::new(AtomicUsize::new(0)), in_dispose: AtomicBool::new(false),
            allow_dispose: AtomicBool::new(true), reclaimed: AtomicUsize::new(0),
        };
        let published_pool = unsafe { larp_pso_managed_create_published(std::ptr::from_ref(&published_hooks).cast_mut().cast(), managed_compile, Pending::zig_dispose, managed_reclaim, Pending::zig_publish, 1) };
        assert!(!published_pool.is_null());
        let published_guard = ManagedGuard { pool: published_pool, hooks: &published_hooks };
        let published_raw = Arc::into_raw(Arc::clone(&published)) as usize;
        let status = unsafe { larp_pso_managed_request(published_pool, published_task, published_raw) };
        if status != 1 { drop(unsafe { Arc::from_raw(published_raw as *const Pending) }); }
        assert_eq!(status, 1);
        let mut published_handle = usize::MAX;
        assert_eq!(unsafe { larp_pso_managed_wait(published_pool, published_task, 10_000_000_000, &mut published_handle) }, 1);
        assert_eq!(published_handle, 0, "the Pending slot owns the result");
        assert!(matches!(published.made.get(), Some(Some(_))));
        assert_eq!(published_hooks.releases.load(Ordering::SeqCst), 0);
        drop(published_guard);
        assert_eq!(published_hooks.reclaimed.load(Ordering::Acquire), 1);
        drop(published);
        assert!(published_weak.upgrade().is_none());
        assert_eq!(published_hooks.releases.load(Ordering::SeqCst), 2);

        // Exercise the actual precompile batch adapter without a GPU. Empty
        // shader lists are refused by HostPipeline::new and must publish the
        // failure to each real Pending before the batch returns.
        let batch: Vec<_> = (0..5).map(|_| Arc::new(Pending::new(Vec::new(), None))).collect();
        let batch_progress = AtomicUsize::new(0);
        precompile_managed(&batch, 2, &batch_progress).expect("managed pool creation").expect("managed batch");
        assert_eq!(batch_progress.load(Ordering::Relaxed), batch.len());
        assert!(batch.iter().all(|p| matches!(p.made.get(), Some(None))));
        assert!(batch.iter().all(|p| Arc::strong_count(p) == 1));
    }

    #[test]
    fn parse_wait_budget_handles_opt_in_values() {
        assert_eq!(parse_wait_budget(None), None);
        assert_eq!(parse_wait_budget(Some("")), None);
        assert_eq!(parse_wait_budget(Some("0")), None);
        assert_eq!(parse_wait_budget(Some(" 0 ")), None);
        assert_eq!(parse_wait_budget(Some("-5")), None);
        assert_eq!(parse_wait_budget(Some("invalid")), None);
        assert_eq!(parse_wait_budget(Some("8")), Some(Duration::from_millis(8)));
        assert_eq!(parse_wait_budget(Some(" 12 ")), Some(Duration::from_millis(12)));
    }
}
