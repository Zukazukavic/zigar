//! Standalone experimental C ABI ownership test; not linked into larp-gpu.
//! Build src/pso_scheduler.zig as a static library with Zig -lc (required
//! for pthread-compatible callbacks on Linux), then compile this file with
//! rustc --test and -L/-l pointing to that library.
use std::{ffi::c_void, ptr, sync::{Arc, atomic::{AtomicBool, AtomicUsize, Ordering}}, thread, time::{Duration, Instant}};

unsafe extern "C" {
    fn larp_pso_pool_create(user: *mut c_void, callback: unsafe extern "C" fn(*mut c_void, usize, usize, u8), workers: usize) -> *mut c_void;
    fn larp_pso_pool_submit(pool: *mut c_void, token: usize, epoch: usize, priority: u8) -> u8;
    fn larp_pso_pool_destroy(pool: *mut c_void);
}

struct ProxyPending { drops: Arc<AtomicUsize> }
impl Drop for ProxyPending {
    fn drop(&mut self) { self.drops.fetch_add(1, Ordering::SeqCst); }
}
struct Hooks { entered: AtomicBool, allow: AtomicBool, completed: AtomicUsize }

struct PoolGuard<'a> { pool: *mut c_void, hooks: &'a Hooks }
impl Drop for PoolGuard<'_> {
    fn drop(&mut self) {
        self.hooks.allow.store(true, Ordering::Release);
        // SAFETY: guard owns the pool and Hooks remains alive until join.
        unsafe { larp_pso_pool_destroy(self.pool) };
    }
}

unsafe extern "C" fn process(user: *mut c_void, token: usize, _epoch: usize, _requested: u8) {
    // SAFETY: the caller keeps Hooks alive through destroy, and each accepted
    // token is precisely one Arc::into_raw reference transferred to this call.
    let hooks = unsafe { &*(user as *const Hooks) };
    hooks.entered.store(true, Ordering::Release);
    while !hooks.allow.load(Ordering::Acquire) { thread::yield_now(); }
    let pending = unsafe { Arc::from_raw(token as *const ProxyPending) };
    hooks.completed.fetch_add(1, Ordering::SeqCst);
    drop(pending);
}

#[test]
fn arc_tokens_are_reclaimed_on_callback_and_deferred_submission() {
    let drops = Arc::new(AtomicUsize::new(0));
    let pending = Arc::new(ProxyPending { drops: Arc::clone(&drops) });
    let hooks = Hooks { entered: AtomicBool::new(false), allow: AtomicBool::new(false), completed: AtomicUsize::new(0) };
    let pool = unsafe { larp_pso_pool_create(ptr::from_ref(&hooks).cast_mut().cast(), process, 1) };
    assert!(!pool.is_null());
    let guard = PoolGuard { pool, hooks: &hooks };
    let first = Arc::into_raw(Arc::clone(&pending)) as usize;
    let status = unsafe { larp_pso_pool_submit(pool, first, 1, 1) };
    if status != 1 { drop(unsafe { Arc::from_raw(first as *const ProxyPending) }); }
    assert_eq!(status, 1);
    let limit = Instant::now() + Duration::from_secs(10);
    while !hooks.entered.load(Ordering::Acquire) {
        assert!(Instant::now() < limit, "worker did not start");
        thread::yield_now();
    }
    // The single worker is inside the callback. Fill the bounded high deque,
    // then verify that a rejected token stays owned by the submitter.
    for i in 0..4096 {
        let raw = Arc::into_raw(Arc::clone(&pending)) as usize;
        let status = unsafe { larp_pso_pool_submit(pool, raw, i, 1) };
        if status != 1 { drop(unsafe { Arc::from_raw(raw as *const ProxyPending) }); }
        assert_eq!(status, 1);
    }
    let rejected = Arc::into_raw(Arc::clone(&pending)) as usize;
    let status = unsafe { larp_pso_pool_submit(pool, rejected, 0, 1) };
    if status != 1 { drop(unsafe { Arc::from_raw(rejected as *const ProxyPending) }); }
    assert_eq!(status, 3);
    drop(guard);
    assert_eq!(hooks.completed.load(Ordering::SeqCst), 4097);
    assert_eq!(Arc::strong_count(&pending), 1);
    drop(pending);
    assert_eq!(drops.load(Ordering::SeqCst), 1);
}
