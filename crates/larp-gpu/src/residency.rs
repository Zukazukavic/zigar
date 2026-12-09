//! Conservative registration of dedicated D3D12MA texture heaps.
//!
//! These heaps are pinned immediately, before any descriptor can name them.
//! This is not the evictable cache: command-list tracking, device calls and
//! a safe restoration path are not connected. Shared D3D12MA blocks never
//! enter this path.
use std::ffi::c_void;
use std::sync::atomic::{AtomicU32, Ordering};
use windows::Win32::Graphics::Direct3D12::{ID3D12Heap, ID3D12Resource};
use windows::core::{GUID, HRESULT, IUnknown, Interface};

#[repr(C)]
struct Fences { graphics: u64, compute: u64, copy: u64 }
unsafe extern "C" {
    fn larp_residency_id_create(evictable: u8) -> u64;
    fn larp_residency_id_add(id: u64, eligible: u8) -> u8;
    fn larp_residency_id_pin_title(id: u64) -> u8;
    fn larp_residency_id_remove(id: u64, done: *const Fences) -> u8;
    fn larp_residency_id_destroy(id: u64) -> u8;
}

const KEY: GUID = GUID::from_u128(0x8e74_44c1_3399_4521_ae18_984d_7741_601a);
#[repr(C)]
struct Methods {
    query: unsafe extern "system" fn(*mut c_void, *const GUID, *mut *mut c_void) -> HRESULT,
    add_ref: unsafe extern "system" fn(*mut c_void) -> u32,
    release: unsafe extern "system" fn(*mut c_void) -> u32,
}
#[repr(C)]
struct Tag {
    methods: &'static Methods,
    refs: AtomicU32,
    id: u64,
    // A dedicated heap's COM reference is held until the tag goes away.
    heap: ID3D12Heap,
}
static METHODS: Methods = Methods { query: Tag::query, add_ref: Tag::add_ref, release: Tag::release };

impl Tag {
    unsafe extern "system" fn query(this: *mut c_void, iid: *const GUID, out: *mut *mut c_void) -> HRESULT {
        if out.is_null() { return windows::Win32::Foundation::E_POINTER; }
        unsafe {
            if !iid.is_null() && *iid == IUnknown::IID {
                Self::add_ref(this);
                *out = this;
                return windows::Win32::Foundation::S_OK;
            }
            *out = std::ptr::null_mut();
        }
        windows::Win32::Foundation::E_NOINTERFACE
    }
    unsafe extern "system" fn add_ref(this: *mut c_void) -> u32 {
        unsafe { &*this.cast::<Tag>() }.refs.fetch_add(1, Ordering::Relaxed) + 1
    }
    unsafe extern "system" fn release(this: *mut c_void) -> u32 {
        let left = unsafe { &*this.cast::<Tag>() }.refs.fetch_sub(1, Ordering::AcqRel) - 1;
        if left == 0 {
            let tag = unsafe { Box::from_raw(this.cast::<Tag>()) };
            let Tag { id, heap, .. } = *tag;
            let zero = Fences { graphics: 0, compute: 0, copy: 0 };
            // If a future integration leaves a lease or fence behind, never
            // release the heap while the gate still owns its registration.
            let removed = unsafe { larp_residency_id_remove(id, &zero) != 0 };
            let destroyed = removed && unsafe { larp_residency_id_destroy(id) != 0 };
            if !destroyed {
                tracing::error!(id, "residency: quarantining dedicated heap after incomplete retirement");
                std::mem::forget(heap);
            }
        }
        left
    }
}

/// Pin and attach the one owner to a dedicated texture before it can be
/// published. Failure does not make the heap evictable: no real eviction is
/// enabled in this module. `heap` already owns an AddRef from the shim.
pub(crate) fn register_dedicated(texture: &ID3D12Resource, heap: ID3D12Heap) -> bool {
    let id = unsafe { larp_residency_id_create(1) };
    if id == 0 { return false; }
    if unsafe { larp_residency_id_add(id, 1) } == 0 {
        unsafe { larp_residency_id_destroy(id) };
        return false;
    }
    if unsafe { larp_residency_id_pin_title(id) } != 0 {
        let zero = Fences { graphics: 0, compute: 0, copy: 0 };
        unsafe { larp_residency_id_remove(id, &zero); larp_residency_id_destroy(id); }
        return false;
    }
    let tag = Box::into_raw(Box::new(Tag { methods: &METHODS, refs: AtomicU32::new(1), id, heap }));
    // SAFETY: the tag is a COM IUnknown and this owns its initial reference.
    let unknown = unsafe { IUnknown::from_raw(tag.cast()) };
    // D3D12 takes a reference; the local one is released at return.
    unsafe { texture.SetPrivateDataInterface(&KEY, &unknown) }.is_ok()
}
