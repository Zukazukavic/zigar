//! AVX2 runtime detection and ABI bindings for the Zig BCPack scheduler.
//! The AVX2 translation unit is only entered after CPU feature detection.
use super::{BUCKETS, Error, MODELS, Tables};

#[derive(Clone, Copy, Default)]
#[repr(C, align(16))]
struct Bucket {
    start: u16,
    freq: u16,
    base: u16,
    pad: u16,
    recip: u64,
}

#[derive(Clone, Copy)]
#[repr(C)]
pub(super) struct ModelTable {
    win: [u8; 256],
    buckets: [Bucket; BUCKETS],
    start: [u32; BUCKETS + 1],
}

unsafe extern "C" {
    fn larp_zig_bcpack_avx2_models(
        freq: *const [[u32; BUCKETS]; MODELS],
        start: *const [[u32; BUCKETS + 1]; MODELS],
        models: *mut ModelTable,
    );
    fn larp_zig_bcpack_avx2(
        models: *const ModelTable,
        widths: *const u8, n: usize, per: usize, blocks: usize,
        src: *const u8, src_len: usize, dst: *mut u8, dst_len: usize,
    ) -> u8;
    fn larp_zig_bcpack_avx2_simd(
        models: *const ModelTable,
        widths: *const u8, n: usize, per: usize, blocks: usize,
        src: *const u8, src_len: usize, dst: *mut u8, dst_len: usize,
    ) -> u8;
    #[cfg(feature = "zig-texture")]
    fn larp_zig_bcpack_avx2_validate(
        models: *const ModelTable, widths: *const u8, per: usize, blocks: usize,
        src: *const u8, src_len: usize, simd: bool,
    ) -> u8;
    #[cfg(feature = "zig-texture")]
    pub(super) fn larp_zig_bcpack_avx2_stream(
        models: *const std::ffi::c_void, widths: *const u8, per: usize, blocks: usize,
        src: *const u8, src_len: usize, simd: bool,
        sink: unsafe extern "C" fn(*mut std::ffi::c_void, *const u8, usize) -> u8,
        context: *mut std::ffi::c_void,
    ) -> u8;
}

pub(super) fn models(
    freq: &[[u32; BUCKETS]; MODELS],
    start: &[[u32; BUCKETS + 1]; MODELS],
) -> Box<[ModelTable; MODELS]> {
    let empty = ModelTable {
        win: [0; 256],
        buckets: [Bucket::default(); BUCKETS],
        start: [0; BUCKETS + 1],
    };
    let mut tables = Box::new([empty; MODELS]);
    // Feature detection (including OS AVX state support) is required even
    // for model construction, since this whole object targets AVX2.
    if std::is_x86_feature_detected!("avx2") {
        // SAFETY: all arrays have the declared C layout, lengths and lifetime;
        // model frequencies are validated before this function is called.
        unsafe { larp_zig_bcpack_avx2_models(freq, start, tables.as_mut_ptr()); }
    }
    tables
}

pub(super) fn on() -> bool {
    static ON: std::sync::OnceLock<bool> = std::sync::OnceLock::new();
    *ON.get_or_init(|| {
        std::is_x86_feature_detected!("avx2")
            && !std::env::var_os("LARP_BCPACK_SCALAR").is_some_and(|v| v == "1")
    })
}

#[cfg(feature = "zig-texture")]
pub(super) fn validate_stream(t: &Tables, widths: &[u8], per: usize, blocks: usize, src: &[u8], simd: bool) -> bool {
    if widths.len() != 12 || !std::is_x86_feature_detected!("avx2") { return false; }
    // SAFETY: CPU and buffer lengths are checked; borrowed tables/input live
    // for the synchronous call, which never writes the source or tables.
    unsafe {
        larp_zig_bcpack_avx2_validate(t.models.as_ptr(), widths.as_ptr(), per, blocks,
            src.as_ptr(), src.len(), simd) != 0
    }
}

pub(super) fn simd_on() -> bool {
    static SIMD: std::sync::OnceLock<bool> = std::sync::OnceLock::new();
    *SIMD.get_or_init(|| std::env::var_os("LARP_BCPACK_SIMD").is_some_and(|v| v == "1"))
}

pub(super) fn lanes(
    t: &Tables, widths: &[u8], per: usize, blocks: usize,
    src: &[u8], records: &mut [u8],
) -> Result<(), Error> {
    lanes_impl(t, widths, per, blocks, src, records, simd_on())
}

pub(super) fn lanes_impl(
    t: &Tables, widths: &[u8], per: usize, blocks: usize,
    src: &[u8], records: &mut [u8], simd: bool,
) -> Result<(), Error> {
    assert!(std::is_x86_feature_detected!("avx2"));
    // SAFETY: feature detection precedes entry; model tables live with `t`;
    // the input and output slices are valid and do not overlap. Zig validates
    // the layout and lengths before accessing them.
    let function = if simd { larp_zig_bcpack_avx2_simd } else { larp_zig_bcpack_avx2 };
    let ok = unsafe {
        function(t.models.as_ptr(), widths.as_ptr(), widths.len(), per, blocks,
            src.as_ptr(), src.len(), records.as_mut_ptr(), records.len())
    };
    if ok == 1 { Ok(()) } else { Err(Error("the stream ends early or is corrupt")) }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn model_layout_matches_zig_c_abi() {
        use std::mem::{align_of, offset_of, size_of};
        assert_eq!((size_of::<Bucket>(), align_of::<Bucket>()), (16, 16));
        assert_eq!(offset_of!(ModelTable, buckets), 256);
        assert_eq!(offset_of!(ModelTable, start), 400);
        assert_eq!((size_of::<ModelTable>(), align_of::<ModelTable>()), (448, 16));
    }
}
