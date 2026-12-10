//! BCPack: lossless packing of BC1-BC7 block streams, as the console's
//! DirectStorage hardware unpacks them. Decode only; BC2 is left out (no
//! title data uses it).
//!
//! A packed stream has no header. It is 12 or 16 interleaved rANS *lanes*;
//! each lane is a run of fragments (header byte, length, payload) coded with
//! one of 128 static models, and a fixed schedule decides which lane takes
//! the next input byte. The lanes' symbols form one record per block: two
//! back references (to one of the last 256 blocks, or to a per-format
//! dictionary that stands in for blocks -1 to -255) and the residuals of the
//! endpoints and indices against them. The models, the index rank tables,
//! the BC7 control codes and the dictionaries are constants of the format,
//! kept in `bcpack-tables.bin` beside this file ([`Tables::builtin`]).

use std::fmt;

// shortcut: x86_64 only, like the rest of the workspace (rust-toolchain.toml); gate it if another target is ever built.
mod avx2;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Error(pub &'static str);

impl fmt::Display for Error {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "BCPack: {}", self.0)
    }
}

impl std::error::Error for Error {}

const MODELS: usize = 128;
const BUCKETS: usize = 9;
const HISTORY: usize = 256;
const DICTIONARY: usize = 255;
/// rANS: decode while the state is above this, read while below.
const LOW: u32 = 1 << 24;
/// Input bytes per schedule round.
const ROUND_BYTES: usize = 8;

/// The tables larp ships with (see [`Tables::parse`]).
const BUILTIN: &[u8] = include_bytes!("bcpack-tables.bin");

/// What decides this decoder's output: its source and its tables. The
/// storage module's store of decoded results is valid only for the decoder
/// that filled it, and is emptied when either changes.
pub const IDENTITY: [&[u8]; 7] = [
    include_bytes!("bcpack.rs"),
    include_bytes!("../../../src/bcpack_avx2.zig"),
    BUILTIN,
    if cfg!(feature = "zig-texture") { include_bytes!("../../../src/bcpack.zig") } else { b"rust-plain-bcpack" },
    if cfg!(feature = "zig-texture") { include_bytes!("../../../src/bcpack_lanes.zig") } else { b"rust-scalar-lanes" },
    if cfg!(feature = "zig-texture") { include_bytes!("../../../src/bcpack_bc6.zig") } else { b"rust-bc6" },
    if cfg!(feature = "zig-texture") { include_bytes!("../../../src/bcpack_bc7.zig") } else { b"rust-bc7" },
];

/// Bytes of the table file (see [`Tables::parse`]).
pub const TABLES_SIZE: usize = MODELS * BUCKETS * 2
    + 256
    + 64
    + 256
    + 64
    + 64
    + 512 * 2
    + DICTIONARY * (6 + 16 + 8 + 32 + 2 + 16 + 4 + 32 + 25 + 33 + 50 + 66);

/// Endpoints and indices of BC1, BC3, BC4 and BC5: small unsigned values,
/// summed per element modulo the element's width.
#[repr(C)]
#[derive(Clone, Copy, Default, Debug, PartialEq, Eq)]
struct Plain {
    ep: [u8; 8],
    ix: [u8; 32],
}

#[repr(C)]
#[derive(Clone, Copy, Default, Debug, PartialEq, Eq)]
struct Bc6Ep {
    /// Endpoint 0 R G B, then endpoints 1-3, left-aligned and biased.
    e: [[u16; 3]; 4],
}

#[repr(C)]
#[derive(Clone, Copy, Default, Debug, PartialEq, Eq)]
struct Bc6Ix {
    mode: u8,
    ix: [i16; 16],
}

#[repr(C)]
#[derive(Clone, Copy, Default, Debug, PartialEq, Eq)]
struct Bc7Ep {
    ctrl: u16,
    /// Per subset: R0 R1 G0 G1 B0 B1 A0 A1, left-aligned.
    rows: [[u16; 8]; 3],
}

#[repr(C)]
#[derive(Clone, Copy, Default, Debug, PartialEq, Eq)]
struct Bc7Ix {
    bits: [u8; 2],
    ix: [[i16; 16]; 2],
}

/// The format's constant tables.
pub struct Tables {
    freq: [[u32; BUCKETS]; MODELS],
    /// Each bucket's first slot; 65536 past the model's last, and one more
    /// 65536 at the end so a bucket always has a next start.
    start: [[u32; BUCKETS + 1]; MODELS],
    /// Per model, the bucket of the first slot of each 256-slot window: the
    /// search for a slot's bucket starts there and seldom moves on.
    bucket: Box<[[u8; 256]; MODELS]>,
    /// ceil(2^32 / freq): exact division for the offsets inside a bucket.
    recip: [[u64; BUCKETS]; MODELS],
    /// The same per model in one block, for the AVX2 lanes.
    models: Box<[avx2::ModelTable; MODELS]>,
    rank1: [u8; 256],
    rank3a: [u8; 64],
    rank3c: [u8; 256],
    rank4: [u8; 64],
    rank5: [u8; 64],
    ctrl7: [u16; 512],
    bc1: Vec<Plain>,
    bc3: Vec<Plain>,
    bc4: Vec<Plain>,
    bc5: Vec<Plain>,
    bc6: Vec<(Bc6Ep, Bc6Ix)>,
    bc7: Vec<(Bc7Ep, Bc7Ix)>,
    // Built once with the tables, not reallocated for each decoded chunk.
    #[cfg(feature = "zig-texture")]
    zig_bc6: Vec<ZigBc6Entry>,
    #[cfg(feature = "zig-texture")]
    zig_bc7: Vec<ZigBc7Entry>,
}

struct Reader<'a>(&'a [u8]);

impl Reader<'_> {
    fn bytes<const N: usize>(&mut self) -> [u8; N] {
        let (head, rest) = self.0.split_at(N);
        self.0 = rest;
        head.try_into().unwrap_or([0; N])
    }
    fn u8(&mut self) -> u8 {
        self.bytes::<1>()[0]
    }
    fn u16(&mut self) -> u16 {
        u16::from_le_bytes(self.bytes())
    }
}

// Read and validate the static rANS frequencies and construct lookup tables.
#[cfg(any(test, not(feature = "zig-texture")))]
fn rust_models(r: &mut Reader<'_>, freq: &mut [[u32; BUCKETS]; MODELS],
    start: &mut [[u32; BUCKETS + 1]; MODELS], bucket: &mut [[u8; 256]; MODELS],
    recip: &mut [[u64; BUCKETS]; MODELS]) -> Result<(), Error> {
    for m in 0..MODELS {
        for f in &mut freq[m] {
            *f = u32::from(r.u16());
        }
        // Model 16 g + shape has g + 2 buckets; bucket b > 0 holds 2^(b-1) symbols.
        let used = m / 16 + 2;
        let mut at = 0u32;
        for b in 0..used {
            if freq[m][b] == 0 {
                return Err(Error("a model has an empty bucket"));
            }
            start[m][b] = at;
            recip[m][b] = (1u64 << 32).div_ceil(u64::from(freq[m][b]));
            at += freq[m][b] << b.saturating_sub(1);
        }
        if at != 1 << 16 {
            return Err(Error("a model does not tile 65536"));
        }
        start[m][used..].fill(1 << 16);
        for (window, b) in bucket[m].iter_mut().enumerate() {
            let first = (window as u32) << 8;
            *b = start[m][1..].iter().filter(|&&s| s <= first).count() as u8;
        }
    }
    Ok(())
}

#[cfg(feature = "zig-texture")]
#[repr(C)]
struct ZigModelOutput {
    freq: *mut [[u32; BUCKETS]; MODELS],
    start: *mut [[u32; BUCKETS + 1]; MODELS],
    bucket: *mut [[u8; 256]; MODELS],
    recip: *mut [[u64; BUCKETS]; MODELS],
}

#[cfg(feature = "zig-texture")]
fn zig_models(r: &mut Reader<'_>, freq: &mut [[u32; BUCKETS]; MODELS],
    start: &mut [[u32; BUCKETS + 1]; MODELS], bucket: &mut [[u8; 256]; MODELS],
    recip: &mut [[u64; BUCKETS]; MODELS]) -> Result<(), Error> {
    const SIZE: usize = MODELS * BUCKETS * 2;
    let bytes = r.0.get(..SIZE).ok_or(Error("table file has the wrong size"))?;
    let out = ZigModelOutput { freq, start, bucket, recip };
    // Buffers are valid, disjoint, and C-layout arrays of exactly the sizes above.
    match unsafe { larp_zig_bcpack_models(bytes.as_ptr(), bytes.len(), &out) } {
        1 => { r.0 = &r.0[SIZE..]; Ok(()) },
        2 => Err(Error("a model has an empty bucket")),
        3 => Err(Error("a model does not tile 65536")),
        _ => Err(Error("table file has the wrong size")),
    }
}

struct Sections {
    rank1: [u8; 256], rank3a: [u8; 64], rank3c: [u8; 256], rank4: [u8; 64], rank5: [u8; 64],
    ctrl7: [u16; 512], bc1: Vec<Plain>, bc3: Vec<Plain>, bc4: Vec<Plain>, bc5: Vec<Plain>,
    bc6: Vec<(Bc6Ep, Bc6Ix)>, bc7: Vec<(Bc7Ep, Bc7Ix)>,
    #[cfg(feature = "zig-texture")] zig_bc6: Vec<ZigBc6Entry>,
    #[cfg(feature = "zig-texture")] zig_bc7: Vec<ZigBc7Entry>,
}

#[cfg(any(test, not(feature = "zig-texture")))]
fn rust_sections(r: &mut Reader<'_>, old_bc7: bool) -> Sections {
    let rank1 = r.bytes();
    let rank3a = r.bytes();
    let rank3c = r.bytes();
    let rank4 = r.bytes();
    let rank5 = r.bytes();
    let mut ctrl7 = [0u16; 512];
    for c in &mut ctrl7 {
        *c = r.u16();
    }
    let mut plain = |ep: usize, ix: usize| {
        (0..DICTIONARY)
            .map(|_| {
                let mut p = Plain::default();
                for v in &mut p.ep[..ep] {
                    *v = r.u8();
                }
                for v in &mut p.ix[..ix] {
                    *v = r.u8();
                }
                p
            })
            .collect::<Vec<_>>()
    };
    let bc1 = plain(6, 16);
    let bc3 = plain(8, 32);
    let bc4 = plain(2, 16);
    let bc5 = plain(4, 32);
    let bc6: Vec<(Bc6Ep, Bc6Ix)> = (0..DICTIONARY)
        .map(|_| {
            // The endpoint entry's mode byte plays no part in decoding.
            r.u8();
            let mut ep = Bc6Ep::default();
            for v in ep.e.as_flattened_mut() {
                *v = r.u16();
            }
            let mut ix = Bc6Ix {
                mode: r.u8(),
                ..Default::default()
            };
            for v in &mut ix.ix {
                *v = r.u16() as i16;
            }
            (ep, ix)
        })
        .collect();
    let bc7: Vec<(Bc7Ep, Bc7Ix)> = (0..DICTIONARY)
        .map(|_| {
            let mut ep = Bc7Ep {
                ctrl: r.u16(),
                ..Default::default()
            };
            for v in ep.rows.as_flattened_mut() {
                *v = r.u16();
            }
            let mut ix = Bc7Ix {
                bits: [r.u8(), r.u8()],
                ..Default::default()
            };
            // The 32 index slots follow the widths. The first word holds
            // the widths again in all entries but the first, yet the
            // console's decoder (GDK BCPack.dll, compared byte for byte on
            // the title's streams) takes it as pixel 0's index: read the
            // old way, the stored indices land one pixel early and BC7
            // blocks built from the dictionary come out wrong. The last
            // word spills into set 1, which no entry uses (0 bits).
            if old_bc7 {
                // The reading before the fix: skip the word, 31 indices.
                r.u16();
                for v in &mut ix.ix.as_flattened_mut()[..31] {
                    *v = r.u16() as i16;
                }
            } else {
                for v in ix.ix.as_flattened_mut() {
                    *v = r.u16() as i16;
                }
            }
            (ep, ix)
        })
        .collect();
    #[cfg(feature = "zig-texture")]
    let zig_bc6 = bc6.iter().map(|&(ep, ix)| ZigBc6Entry { ep, ix }).collect();
    #[cfg(feature = "zig-texture")]
    let zig_bc7 = bc7.iter().map(|&(ep, ix)| ZigBc7Entry { ep, ix }).collect();
    Sections { rank1, rank3a, rank3c, rank4, rank5, ctrl7, bc1, bc3, bc4, bc5, bc6, bc7,
        #[cfg(feature = "zig-texture")] zig_bc6, #[cfg(feature = "zig-texture")] zig_bc7 }
}

#[cfg(feature = "zig-texture")]
#[repr(C)]
struct ZigSections {
    rank1: *mut [u8; 256], rank3a: *mut [u8; 64], rank3c: *mut [u8; 256],
    rank4: *mut [u8; 64], rank5: *mut [u8; 64], ctrl7: *mut [u16; 512],
    bc1: *mut [Plain; DICTIONARY], bc3: *mut [Plain; DICTIONARY],
    bc4: *mut [Plain; DICTIONARY], bc5: *mut [Plain; DICTIONARY],
    bc6: *mut [ZigBc6Entry; DICTIONARY], bc7: *mut [ZigBc7Entry; DICTIONARY],
}

#[cfg(feature = "zig-texture")]
fn zig_sections(r: &mut Reader<'_>, old_bc7: bool) -> Result<Sections, Error> {
    const SIZE: usize = TABLES_SIZE - MODELS * BUCKETS * 2;
    let bytes = r.0.get(..SIZE).ok_or(Error("table file has the wrong size"))?;
    let mut rank1 = [0; 256]; let mut rank3a = [0; 64]; let mut rank3c = [0; 256];
    let mut rank4 = [0; 64]; let mut rank5 = [0; 64]; let mut ctrl7 = [0; 512];
    let mut bc1 = vec![Plain::default(); DICTIONARY]; let mut bc3 = bc1.clone();
    let mut bc4 = bc1.clone(); let mut bc5 = bc1.clone();
    let mut zig_bc6 = vec![ZigBc6Entry { ep: Bc6Ep::default(), ix: Bc6Ix::default() }; DICTIONARY];
    let mut zig_bc7 = vec![ZigBc7Entry { ep: Bc7Ep::default(), ix: Bc7Ix::default() }; DICTIONARY];
    let output = ZigSections { rank1: &mut rank1, rank3a: &mut rank3a, rank3c: &mut rank3c,
        rank4: &mut rank4, rank5: &mut rank5, ctrl7: &mut ctrl7,
        bc1: bc1.as_mut_ptr().cast(), bc3: bc3.as_mut_ptr().cast(),
        bc4: bc4.as_mut_ptr().cast(), bc5: bc5.as_mut_ptr().cast(),
        bc6: zig_bc6.as_mut_ptr().cast(), bc7: zig_bc7.as_mut_ptr().cast() };
    // All output arrays have exactly DICTIONARY initialized, disjoint entries.
    if unsafe { larp_zig_bcpack_sections(bytes.as_ptr(), bytes.len(), old_bc7, &output) } == 0 {
        return Err(Error("table file has the wrong size"));
    }
    r.0 = &r.0[SIZE..];
    let bc6 = zig_bc6.iter().map(|entry| (entry.ep, entry.ix)).collect();
    let bc7 = zig_bc7.iter().map(|entry| (entry.ep, entry.ix)).collect();
    Ok(Sections { rank1, rank3a, rank3c, rank4, rank5, ctrl7, bc1, bc3, bc4, bc5,
        bc6, bc7, zig_bc6, zig_bc7 })
}

impl Tables {
    /// The tables larp ships with.
    pub fn builtin() -> Result<Tables, Error> {
        Tables::parse(BUILTIN)
    }

    /// Reads the table file: 128 x 9 u16 model frequencies (per bucket, the
    /// frequency of each of its symbols), the rank tables (BC1 256 B, BC3
    /// alpha 64 B and colour 256 B, BC4 64 B, BC5 64 B), 512 u16 BC7 control
    /// words, then 255 dictionary entries per format in format order: BC1
    /// 6 + 16 B, BC3 8 + 32 B, BC4 2 + 16 B, BC5 4 + 32 B, BC6H (u8 mode,
    /// 12 u16, u8 mode, 16 i16), BC7 (u16 control, 24 u16, 2 u8, 32 i16).
    /// Little-endian, no padding. Every model must tile 65536.
    pub fn parse(bytes: &[u8]) -> Result<Tables, Error> {
        Tables::parse_with(bytes, old_bc7_reading())
    }

    /// [`Tables::parse`], with the BC7 dictionary's indices read as before
    /// the fix when `old_bc7` is set (see [`old_bc7_reading`]).
    pub fn parse_with(bytes: &[u8], old_bc7: bool) -> Result<Tables, Error> {
        if bytes.len() != TABLES_SIZE {
            return Err(Error("table file has the wrong size"));
        }
        let mut r = Reader(bytes);
        let mut freq = [[0u32; BUCKETS]; MODELS];
        let mut start = [[0u32; BUCKETS + 1]; MODELS];
        let mut bucket = Box::new([[0u8; 256]; MODELS]);
        let mut recip = [[0u64; BUCKETS]; MODELS];
        #[cfg(feature = "zig-texture")]
        zig_models(&mut r, &mut freq, &mut start, &mut bucket, &mut recip)?;
        #[cfg(not(feature = "zig-texture"))]
        rust_models(&mut r, &mut freq, &mut start, &mut bucket, &mut recip)?;
        let models = avx2::models(&freq, &start);
        #[cfg(feature = "zig-texture")]
        let sections = zig_sections(&mut r, old_bc7)?;
        #[cfg(not(feature = "zig-texture"))]
        let sections = rust_sections(&mut r, old_bc7);
        Ok(Tables {
            freq,
            start,
            bucket,
            recip,
            models,
            rank1: sections.rank1, rank3a: sections.rank3a, rank3c: sections.rank3c,
            rank4: sections.rank4, rank5: sections.rank5, ctrl7: sections.ctrl7,
            bc1: sections.bc1, bc3: sections.bc3, bc4: sections.bc4, bc5: sections.bc5,
            bc6: sections.bc6, bc7: sections.bc7,
            #[cfg(feature = "zig-texture")]
            zig_bc6: sections.zig_bc6,
            #[cfg(feature = "zig-texture")]
            zig_bc7: sections.zig_bc7,
        })
    }
}

/// `LARP_BCPACK_OLD_BC7=1`: read the BC7 dictionary's indices as before the
/// fix (skip the word after the widths, 31 indices), for an A/B. Off by
/// default: that reading differs from the console's decoder.
pub fn old_bc7_reading() -> bool {
    std::env::var_os("LARP_BCPACK_OLD_BC7").is_some_and(|v| v == "1")
}

/// Which lanes [`decode`] runs, for the log: `AVX2` where the CPU has it,
/// else (or with `LARP_BCPACK_SCALAR=1`) `scalar`.
pub fn lanes_in_use() -> &'static str {
    if avx2::on() { "AVX2" } else { "scalar" }
}

/// Unpacks `src` (BC number `bc`, 1 and 3-7) into `dst`, whose length gives
/// the block count. The stream carries no size: bytes after the last one the
/// lanes need are ignored, a stream that runs out is an error. On error the
/// contents of `dst` are unspecified and must not be used; a partial write is
/// possible, in particular when BC6/BC7 reconstruction encounters an invalid
/// mode or control.
pub fn decode(bc: u8, src: &[u8], dst: &mut [u8], tables: &Tables) -> Result<(), Error> {
    let block = match bc {
        1 | 4 => 8,
        3 | 5 | 6 | 7 => 16,
        _ => return Err(Error("unsupported BC format")),
    };
    if dst.is_empty() || !dst.len().is_multiple_of(block) {
        return Err(Error("destination is not a whole number of blocks"));
    }
    let blocks = dst.len() / block;
    let (widths, per): (&[u8], usize) = match bc {
        1 => (&[7, 7, 4, 5, 4, 4, 5, 4, 7, 7, 7, 7], 1),
        3 => (&[3, 3, 7, 5, 5, 5, 5, 4, 5, 4, 7, 7], 2),
        4 => (&[7, 7, 7, 7, 5, 5, 5, 5, 5, 5, 5, 5], 1),
        5 => (&[3, 3, 7, 7, 5, 5, 5, 5, 5, 5, 5, 5], 2),
        6 => (&[3, 3, 7, 7, 7, 4, 4, 4, 5, 5, 5, 7, 7, 7, 7, 4], 2),
        _ => (&[3, 3, 7, 7, 7, 7, 7, 6, 6, 4, 5, 7, 7, 7, 7, 4], 2),
    };
    let stride = widths.len() * per;
    let mut records = vec![0u8; blocks * stride];
    if avx2::on() {
        avx2::lanes(tables, widths, per, blocks, src, &mut records)?;
    } else {
        #[cfg(feature = "zig-texture")]
        if !zig_lanes(tables, widths, per, blocks, src, &mut records) {
            return Err(Error("the stream ends early or is corrupt"));
        }
        #[cfg(not(feature = "zig-texture"))]
        {
            let mut next = src.iter().copied();
            lanes(tables, widths, per, blocks, |_| next.next(), &mut records)?;
        }
    }
    #[cfg(feature = "zig-texture")]
    if matches!(bc, 1 | 3 | 4 | 5) && zig_plain(bc, &records, dst, tables) {
        return Ok(());
    }
    #[cfg(feature = "zig-texture")]
    if bc == 6 && zig_bc6(&records, dst, tables) {
        return Ok(());
    }
    #[cfg(feature = "zig-texture")]
    if bc == 7 && zig_bc7(&records, dst, tables) {
        return Ok(());
    }
    let records = records.chunks_exact(stride);
    let out = dst.chunks_exact_mut(block);
    let t = tables;
    match bc {
        1 => plain(records, out, &t.bc1, &BC1, |s| bc1_residual(t, s), bc1_pack),
        3 => plain(records, out, &t.bc3, &BC3, |s| bc3_residual(t, s), bc3_pack),
        4 => plain(records, out, &t.bc4, &BC4, |s| bc4_residual(t, s), bc4_pack),
        5 => plain(records, out, &t.bc5, &BC5, |s| bc5_residual(t, s), bc5_pack),
        6 => bc6(records, out, &t.bc6),
        _ => bc7(records, out, t),
    }
}

#[cfg(feature = "zig-texture")]
#[repr(C)]
struct ZigLaneTables {
    freq: *const [[u32; BUCKETS]; MODELS],
    start: *const [[u32; BUCKETS + 1]; MODELS],
    bucket: *const [[u8; 256]; MODELS],
    recip: *const [[u64; BUCKETS]; MODELS],
}

#[cfg(feature = "zig-texture")]
fn zig_lanes(t: &Tables, widths: &[u8], per: usize, blocks: usize, src: &[u8], records: &mut [u8]) -> bool {
    let tables = ZigLaneTables { freq: &t.freq, start: &t.start, bucket: &*t.bucket, recip: &t.recip };
    // All pointers refer to valid borrowed buffers for the duration of this call.
    unsafe { larp_zig_bcpack_lanes(&tables, widths.as_ptr(), widths.len(), per, blocks,
        src.as_ptr(), src.len(), records.as_mut_ptr(), records.len()) != 0 }
}

#[cfg(feature = "zig-texture")]
#[repr(C)]
#[derive(Clone, Copy)]
struct ZigBc7Entry { ep: Bc7Ep, ix: Bc7Ix }

#[cfg(feature = "zig-texture")]
#[repr(C)]
struct ZigBc7Anchors { two: *const [u8; 64], three_a: *const [u8; 64], three_b: *const [u8; 64] }

#[cfg(feature = "zig-texture")]
fn zig_bc7(records: &[u8], out: &mut [u8], tables: &Tables) -> bool {
    // Tuples have no stable C layout; use the cached C-layout copy.
    let entries = &tables.zig_bc7;
    let anchors = ZigBc7Anchors { two: &ANCHOR2, three_a: &ANCHOR3A, three_b: &ANCHOR3B };
    // Buffers and table pointers are valid for the duration of this call.
    unsafe { larp_zig_bcpack_bc7(records.as_ptr(), records.len(), out.as_mut_ptr(), out.len(),
        entries.as_ptr(), entries.len(), &tables.ctrl7, &anchors) != 0 }
}

#[cfg(feature = "zig-texture")]
#[repr(C)]
#[derive(Clone, Copy)]
struct ZigBc6Entry { ep: Bc6Ep, ix: Bc6Ix }

#[cfg(feature = "zig-texture")]
#[repr(C)]
struct ZigBc6Runs { ptr: *const Run, len: usize }

#[cfg(feature = "zig-texture")]
fn zig_bc6(records: &[u8], out: &mut [u8], tables: &Tables) -> bool {
    // Tuples have no stable C layout; use the cached C-layout copy.
    let entries = &tables.zig_bc6;
    let layouts: [ZigBc6Runs; 15] = std::array::from_fn(|i| ZigBc6Runs {
        ptr: BC6_LAYOUT[i].as_ptr(), len: BC6_LAYOUT[i].len(),
    });
    // These disjoint borrows and C-layout structures remain valid for the call.
    unsafe { larp_zig_bcpack_bc6(records.as_ptr(), records.len(), out.as_mut_ptr(), out.len(),
        entries.as_ptr(), entries.len(), &layouts, &ANCHOR2) != 0 }
}

#[cfg(feature = "zig-texture")]
unsafe extern "C" {
    fn larp_zig_bcpack_sections(bytes: *const u8, len: usize, old_bc7: bool, output: *const ZigSections) -> u8;
    fn larp_zig_bcpack_models(bytes: *const u8, len: usize, output: *const ZigModelOutput) -> u8;
    fn larp_zig_bcpack_bc7(records: *const u8, records_len: usize, out: *mut u8, out_len: usize,
        dictionary: *const ZigBc7Entry, dictionary_len: usize, controls: *const [u16; 512],
        anchors: *const ZigBc7Anchors) -> u8;
    fn larp_zig_bcpack_bc6(records: *const u8, records_len: usize, out: *mut u8, out_len: usize,
        dictionary: *const ZigBc6Entry, dictionary_len: usize, layouts: *const [ZigBc6Runs; 15],
        anchors: *const [u8; 64]) -> u8;
    fn larp_zig_bcpack_lanes(tables: *const ZigLaneTables, widths: *const u8, widths_len: usize,
        per: usize, blocks: usize, src: *const u8, src_len: usize, records: *mut u8, records_len: usize) -> u8;
    fn larp_zig_bcpack_plain(
        bc: u8, records: *const u8, records_len: usize, out: *mut u8, out_len: usize,
        dictionary: *const Plain, dictionary_len: usize,
        rank1: *const [u8; 256], rank3a: *const [u8; 64], rank3c: *const [u8; 256],
        rank4: *const [u8; 64], rank5: *const [u8; 64],
    ) -> u8;
}

#[cfg(feature = "zig-texture")]
fn zig_plain(bc: u8, records: &[u8], out: &mut [u8], t: &Tables) -> bool {
    let dictionary = match bc { 1 => &t.bc1, 3 => &t.bc3, 4 => &t.bc4, 5 => &t.bc5, _ => return false };
    // The borrowed buffers and rank tables are valid, C-layout Plain matches
    // Zig's extern struct, and Rust ensures output cannot overlap inputs.
    unsafe {
        larp_zig_bcpack_plain(bc, records.as_ptr(), records.len(), out.as_mut_ptr(), out.len(),
            dictionary.as_ptr(), dictionary.len(), &t.rank1, &t.rank3a, &t.rank3c, &t.rank4, &t.rank5) != 0
    }
}

// Lanes.

#[derive(Clone, Copy, Default)]
struct Lane {
    /// Symbol bits - 1 at the full alphabet.
    width: u8,
    /// 0 header, 1 length (low byte), 2 length high byte, 3 payload.
    phase: u8,
    long: bool,
    reset: bool,
    model: u8,
    need: bool,
    latch: Option<u8>,
    out: Option<u8>,
    stalled: bool,
    x: u32,
    left: u32,
}

impl Lane {
    /// One step: take the latched byte (header, length or payload) and
    /// decode at most one symbol.
    fn step(&mut self, t: &Tables) -> Result<(), Error> {
        if self.phase != 3 {
            let Some(b) = self.latch.take() else {
                return Ok(());
            };
            self.need = true;
            match self.phase {
                0 => {
                    // The top two bits shrink the alphabet; width >= 3.
                    let group = self.width - (b >> 6);
                    self.model = group * 16 + (b & 15);
                    self.reset = b & 0x10 != 0;
                    self.long = b & 0x20 != 0;
                    self.left = 0;
                    self.phase = 1;
                }
                1 if self.long => {
                    self.left = b.into();
                    self.phase = 2;
                }
                1 => {
                    self.left = u32::from(b) + 1;
                    self.phase = 3;
                }
                _ => {
                    self.left = (u32::from(b) << 8 | self.left) + 257;
                    self.phase = 3;
                }
            }
            return Ok(());
        }
        let mut x = self.x;
        if x < LOW
            && let Some(b) = self.latch.take()
        {
            self.left = self.left.wrapping_sub(1);
            x = x << 8 | u32::from(b);
        }
        self.need = self.left != 0 && self.latch.is_none();
        if x > LOW {
            let freq = &t.freq[usize::from(self.model)];
            let start = &t.start[usize::from(self.model)];
            let slot = x & 0xffff;
            // The bucket: starts are ascending, and 65536 past the model's last.
            let b = bucket_of(t, self.model, slot);
            // Bucket 0 holds symbol 0, which owns slots 1 .. f[0] - 1 (slot 0
            // is never used). Bucket b > 0 holds 2^(b-1) symbols of frequency
            // f[b] from start[b] on; offset and frequency are below 2^16, where
            // the reciprocal divides exactly.
            let (sym, f, rem) = if b == 0 {
                (0, freq[0] - 1, slot.wrapping_sub(1))
            } else {
                let offset = slot - start[b];
                let q = ((u64::from(offset) * t.recip[usize::from(self.model)][b]) >> 32) as u32;
                ((1u32 << (b - 1)) + q, freq[b], offset - q * freq[b])
            };
            self.x = (x >> 16).wrapping_mul(f).wrapping_add(rem);
            self.out = Some(sym as u8);
        } else if self.left != 0 {
            // At exactly 2^24 the lane neither reads nor decodes again; only a
            // lane that has delivered its symbols may end up there.
            self.x = x;
        } else {
            // The fragment ends; a byte read in this step does not reach the carried state.
            self.phase = 0;
            self.need = self.latch.is_none();
            if self.reset {
                self.x = 0;
            }
        }
        Ok(())
    }
}

/// The bucket holding `slot` (below 65536): the last whose start is at or
/// below it. The window table gives the bucket of the window's first slot;
/// later buckets that start inside the window are stepped over.
#[inline]
fn bucket_of(t: &Tables, model: u8, slot: u32) -> usize {
    let start = &t.start[usize::from(model)];
    let mut b = usize::from(t.bucket[usize::from(model)][(slot >> 8) as usize]);
    while start[b + 1] <= slot {
        b += 1;
    }
    b
}

/// Decodes `per` symbols per block on every lane into `records` (one record
/// of `widths.len() * per` symbols per block), taking input from `fetch`
/// (given the lane that takes the byte) in the order of the schedule: each
/// round the lanes step in order and take at most 8 bytes between them.
// shortcut: one lane step at a time. Measured since that note was written:
// the full decode these lanes feed runs 147.5-151.8 ns per BC1 block and
// 464.5-477.6 ns per BC7 block on the shipped tables (two Windows CI runs of
// `bcpack_avx2_speedup`, synthetic streams) - 53 and 34 MB/s of decoded
// output on one core, past the 15-20 MB/s claimed here for BC7 - and
// `bcpack_stage_split` puts about 62% of that time in the lanes and the rest
// in the block reconstruction. `decode` reaches this loop only where AVX2 is
// absent. Nothing here is measured on a title's stream or on a real streaming
// request, so no frame time follows from it. If streaming needs more, run the
// schedule only to split the input per lane and decode the lanes apart.
fn lanes(
    t: &Tables,
    widths: &[u8],
    per: usize,
    blocks: usize,
    mut fetch: impl FnMut(usize) -> Option<u8>,
    records: &mut [u8],
) -> Result<(), Error> {
    let mut lanes = [Lane::default(); 16];
    let lanes = &mut lanes[..widths.len()];
    for (lane, &width) in lanes.iter_mut().zip(widths) {
        lane.width = width;
        lane.need = true;
    }
    let stride = widths.len() * per;
    let full = (1u32 << widths.len()) - 1;
    let (mut pos, mut done, mut idle) = (0, 0u32, 0);
    // Where symbol `pos` of lane 0 goes; lane j's is `per * j` further on.
    let mut at = 0;
    while pos < blocks * per {
        let (mut taken, mut moved) = (0, false);
        for (j, lane) in lanes.iter_mut().enumerate() {
            let bit = 1 << j;
            let before = taken;
            if !lane.stalled {
                lane.step(t)?;
            }
            let waiting = lane.out.is_some() && done & bit != 0;
            if lane.need && !waiting && taken < ROUND_BYTES {
                // Past the end nothing arrives; in a valid stream only finished lanes ask there.
                if let Some(b) = fetch(j) {
                    lane.latch = Some(b);
                    taken += 1;
                }
            }
            lane.stalled = (lane.need && before >= ROUND_BYTES) || waiting;
            if !lane.stalled
                && let Some(sym) = lane.out.take()
            {
                records[at + j * per] = sym;
                done |= bit;
                moved = true;
            }
        }
        if done == full {
            pos += 1;
            at += if pos.is_multiple_of(per) {
                stride - per + 1
            } else {
                1
            };
            done = 0;
            moved = true;
        }
        // Nothing read and nothing delivered for a few rounds: no lane can go on.
        idle = if taken > 0 || moved { 0 } else { idle + 1 };
        if idle > 3 {
            return Err(Error("the stream ends early or is corrupt"));
        }
    }
    Ok(())
}

// Blocks.

/// The record's endpoint and index references.
fn references(s: &[u8], paired: bool) -> (usize, usize) {
    let (d, ix) = if paired {
        (interleave(s[0], s[1]), interleave(s[2], s[3]))
    } else {
        (s[0], s[1])
    };
    let delta = (d >> 1) ^ (d & 1).wrapping_neg();
    (usize::from(ix.wrapping_add(delta)), usize::from(ix))
}

/// Two 4-bit symbols, the first on the even bits.
fn interleave(a: u8, b: u8) -> u8 {
    let spread = |v: u8| (0..4).fold(0, |acc, k| acc | (v >> k & 1) << (2 * k));
    spread(a) | spread(b) << 1
}

/// Block `i`'s reference `r`: 0 none, else `r` blocks back, before the first
/// block into the dictionary.
fn pick<'a, T>(i: usize, r: usize, history: &'a [T], dictionary: &'a [T], zero: &'a T) -> &'a T {
    match r {
        0 => zero,
        r if r <= i => &history[(i - r) % HISTORY],
        r => &dictionary[r - i - 1],
    }
}

/// Zigzag residual (0, -1, 1, -2, ...) modulo 2^bits.
fn zz(v: u8, bits: u32) -> u8 {
    let mask = ((1u32 << bits) - 1) as u8;
    ((v >> 1) ^ if v & 1 != 0 { mask } else { 0 }) & mask
}

/// Element widths of the plain formats' endpoints and indices.
struct Widths {
    ep: [u8; 8],
    ix: [u8; 32],
    paired: bool,
}

const fn widths(ep: [u8; 8], ix3: usize, ix2: usize, paired: bool) -> Widths {
    let mut ix = [0; 32];
    let mut k = 0;
    while k < ix3 + ix2 {
        ix[k] = if k < ix3 { 3 } else { 2 };
        k += 1;
    }
    Widths { ep, ix, paired }
}

const BC1: Widths = widths([5, 6, 5, 5, 6, 5, 0, 0], 0, 16, false);
const BC3: Widths = widths([5, 6, 5, 5, 6, 5, 8, 8], 16, 16, true);
const BC4: Widths = widths([8, 8, 0, 0, 0, 0, 0, 0], 16, 0, false);
const BC5: Widths = widths([8, 8, 8, 8, 0, 0, 0, 0], 32, 0, true);

fn plain<'a>(
    records: impl Iterator<Item = &'a [u8]>,
    out: impl Iterator<Item = &'a mut [u8]>,
    dictionary: &[Plain],
    w: &Widths,
    residual: impl Fn(&[u8]) -> Plain,
    pack: fn(&Plain, &mut [u8]),
) -> Result<(), Error> {
    let mut history = vec![Plain::default(); HISTORY];
    let zero = Plain::default();
    for (i, (s, block)) in records.zip(out).enumerate() {
        let (ep_ref, ix_ref) = references(s, w.paired);
        let ep_ref = &pick(i, ep_ref, &history, dictionary, &zero).ep;
        let ix_ref = &pick(i, ix_ref, &history, dictionary, &zero).ix;
        let mut v = residual(s);
        for ((v, r), bits) in v.ep.iter_mut().zip(ep_ref).zip(w.ep) {
            *v = v.wrapping_add(*r) & ((1u16 << bits) - 1) as u8;
        }
        for ((v, r), bits) in v.ix.iter_mut().zip(ix_ref).zip(w.ix) {
            *v = v.wrapping_add(*r) & ((1u8 << bits) - 1);
        }
        history[i % HISTORY] = v;
        pack(&v, block);
    }
    Ok(())
}

/// 2-bit index residuals: one symbol per 2x2 quad.
fn quads(rank: &[u8; 256], s: &[u8], ix: &mut [u8]) {
    for (q, &sym) in s.iter().enumerate() {
        let v = rank[usize::from(sym)];
        let base = (q >> 1) * 8 + (q & 1) * 2;
        for (k, p) in [0, 1, 4, 5].into_iter().enumerate() {
            ix[base + p] = v >> (2 * k) & 3;
        }
    }
}

/// 3-bit index residuals: one symbol per two pixels in raster order.
fn pairs(rank: &[u8; 64], s: &[u8], ix: &mut [u8]) {
    for (k, &sym) in s.iter().enumerate() {
        let v = rank[usize::from(sym & 63)];
        ix[2 * k] = v & 7;
        ix[2 * k + 1] = v >> 4 & 7;
    }
}

fn bc1_residual(t: &Tables, s: &[u8]) -> Plain {
    let mut v = Plain::default();
    for (k, bits) in [5, 6, 5, 5, 6, 5].into_iter().enumerate() {
        v.ep[k] = zz(s[2 + k], bits);
    }
    quads(&t.rank1, &s[8..12], &mut v.ix);
    v
}

fn bc3_residual(t: &Tables, s: &[u8]) -> Plain {
    // Colour lanes carry each channel's two endpoints together.
    let mut v = Plain {
        ep: [
            zz(s[14], 5),
            zz(s[16], 6),
            zz(s[18], 5),
            zz(s[15], 5),
            zz(s[17], 6),
            zz(s[19], 5),
            zz(s[4], 8),
            zz(s[5], 8),
        ],
        ..Default::default()
    };
    pairs(&t.rank3a, &s[6..14], &mut v.ix[..16]);
    quads(&t.rank3c, &s[20..24], &mut v.ix[16..]);
    v
}

fn bc4_residual(t: &Tables, s: &[u8]) -> Plain {
    let mut v = Plain::default();
    v.ep[..2].copy_from_slice(&[zz(s[2], 8), zz(s[3], 8)]);
    pairs(&t.rank4, &s[4..12], &mut v.ix[..16]);
    v
}

fn bc5_residual(t: &Tables, s: &[u8]) -> Plain {
    let mut v = Plain::default();
    for k in 0..4 {
        v.ep[k] = zz(s[4 + k], 8);
    }
    pairs(&t.rank5, &s[8..24], &mut v.ix);
    v
}

/// Indices along the endpoint line -> BC1 and BC4 codes.
const BC1_CODE: [u32; 4] = [0, 2, 3, 1];
const BC4_CODE: [u64; 8] = [0, 2, 3, 4, 5, 6, 7, 1];

fn bc1_color(ep: &[u8], ix: &[u8], out: &mut [u8]) {
    let c0 = u16::from(ep[0]) << 11 | u16::from(ep[1]) << 5 | u16::from(ep[2]);
    let c1 = u16::from(ep[3]) << 11 | u16::from(ep[4]) << 5 | u16::from(ep[5]);
    let bits = (0..16).fold(0, |acc, p| {
        acc | BC1_CODE[usize::from(ix[p] & 3)] << (2 * p)
    });
    out[..2].copy_from_slice(&c0.to_le_bytes());
    out[2..4].copy_from_slice(&c1.to_le_bytes());
    out[4..8].copy_from_slice(&bits.to_le_bytes());
}

/// BC4 half: endpoints are kept 128 below their stored value.
fn bc4_alpha(e0: u8, e1: u8, ix: &[u8], out: &mut [u8]) {
    let bits = (0..16).fold(0u64, |acc, p| {
        acc | BC4_CODE[usize::from(ix[p] & 7)] << (16 + 3 * p)
    });
    let v = u64::from(e0 ^ 0x80) | u64::from(e1 ^ 0x80) << 8 | bits;
    out[..8].copy_from_slice(&v.to_le_bytes());
}

fn bc1_pack(v: &Plain, out: &mut [u8]) {
    bc1_color(&v.ep, &v.ix, out);
}

fn bc3_pack(v: &Plain, out: &mut [u8]) {
    bc4_alpha(v.ep[6], v.ep[7], &v.ix[..16], &mut out[..8]);
    bc1_color(&v.ep, &v.ix[16..], &mut out[8..]);
}

fn bc4_pack(v: &Plain, out: &mut [u8]) {
    bc4_alpha(v.ep[0], v.ep[1], &v.ix, out);
}

fn bc5_pack(v: &Plain, out: &mut [u8]) {
    bc4_alpha(v.ep[0], v.ep[1], &v.ix[..16], &mut out[..8]);
    bc4_alpha(v.ep[2], v.ep[3], &v.ix[16..], &mut out[8..]);
}

/// A byte's even and odd bits as two zigzag-coded 4-bit residuals.
fn nibbles(b: u8, odd_first: bool) -> [i16; 2] {
    let half = |v: u8| (0..4).fold(0u8, |acc, k| acc | (v >> (2 * k) & 1) << k);
    let z = |u: u8| i16::from(u >> 1) ^ -i16::from(u & 1);
    let (even, odd) = (z(half(b)), z(half(b >> 1)));
    if odd_first { [odd, even] } else { [even, odd] }
}

/// Index residual plus reference, both left-aligned to 16 bits at their own
/// widths, back to `bits` bits (signed).
fn add_index(cur: i16, bits: u8, refv: i16, ref_bits: u8) -> i16 {
    let up = |v: i16, b: u8| {
        if b == 0 || b > 16 {
            0
        } else {
            (v as u16) << (16 - b)
        }
    };
    let sum = up(cur, bits).wrapping_add(up(refv, ref_bits)) as i16;
    if bits == 0 { 0 } else { sum >> (16 - bits) }
}

/// Little-endian bit writer for one 128-bit block.
#[derive(Default)]
struct Bits {
    v: u128,
    at: u32,
}

impl Bits {
    fn put(&mut self, value: u64, n: u32) {
        if n > 0 && self.at < 128 {
            self.v |= (u128::from(value) & ((1u128 << n) - 1)) << self.at;
        }
        self.at += n;
    }
}

// BC7.

/// Public BC7 anchor indices: second subset of two; second and third of three.
const ANCHOR2: [u8; 64] = [
    15, 15, 15, 15, 15, 15, 15, 15, 15, 15, 15, 15, 15, 15, 15, 15, 15, 2, 8, 2, 2, 8, 8, 15, 2, 8,
    2, 2, 8, 8, 2, 2, 15, 15, 6, 8, 2, 8, 15, 15, 2, 8, 2, 2, 2, 15, 15, 6, 6, 2, 6, 8, 15, 15, 2,
    2, 15, 15, 15, 15, 15, 2, 2, 15,
];
const ANCHOR3A: [u8; 64] = [
    3, 3, 15, 15, 8, 3, 15, 15, 8, 8, 6, 6, 6, 5, 3, 3, 3, 3, 8, 15, 3, 3, 6, 10, 5, 8, 8, 6, 8, 5,
    15, 15, 8, 15, 3, 5, 6, 10, 8, 15, 15, 3, 15, 5, 15, 15, 15, 15, 3, 15, 5, 5, 5, 8, 5, 10, 5,
    10, 8, 13, 15, 12, 3, 3,
];
const ANCHOR3B: [u8; 64] = [
    15, 8, 8, 3, 15, 15, 3, 8, 15, 15, 15, 15, 15, 15, 15, 8, 15, 8, 15, 3, 15, 8, 15, 8, 3, 15, 6,
    10, 15, 15, 10, 8, 15, 3, 15, 10, 10, 8, 9, 10, 6, 15, 8, 15, 3, 6, 6, 8, 15, 3, 15, 15, 15,
    15, 15, 15, 15, 15, 15, 15, 3, 15, 15, 8,
];

/// Endpoint bits of R G B A per mode (public), before p-bits and rotation.
const BC7_BITS: [[u8; 4]; 8] = [
    [4, 4, 4, 0],
    [6, 6, 6, 0],
    [5, 5, 5, 0],
    [7, 7, 7, 0],
    [5, 5, 5, 6],
    [7, 7, 7, 8],
    [7, 7, 7, 7],
    [5, 5, 5, 5],
];
/// Index bits of the primary and secondary sets per mode.
const BC7_INDEX: [[u8; 2]; 8] = [
    [3, 0],
    [3, 0],
    [2, 0],
    [2, 0],
    [3, 2],
    [2, 2],
    [4, 0],
    [2, 0],
];

fn pbits(mode: u16) -> bool {
    matches!(mode, 0 | 1 | 3 | 6 | 7)
}

/// Channel precisions: the p-bit is red's lowest bit; rotation swaps alpha
/// with the rotated channel.
fn bc7_precision(ctrl: u16) -> [u8; 4] {
    let (mode, rot) = (ctrl & 7, usize::from(ctrl >> 3 & 3));
    let mut p = BC7_BITS[usize::from(mode)];
    if rot != 0 {
        p.swap(3, rot - 1);
    } else if pbits(mode) {
        p[0] += 1;
    }
    p
}

fn bc7<'a>(
    records: impl Iterator<Item = &'a [u8]>,
    out: impl Iterator<Item = &'a mut [u8]>,
    t: &Tables,
) -> Result<(), Error> {
    let mut history = vec![(Bc7Ep::default(), Bc7Ix::default()); HISTORY];
    let zero = (Bc7Ep::default(), Bc7Ix::default());
    for (i, (s, block)) in records.zip(out).enumerate() {
        let (ep_ref, ix_ref) = references(s, true);
        let ctrl = t.ctrl7[usize::from(s[31] & 15) << 5 | usize::from(s[30] & 31)];
        if ctrl == 0 {
            return Err(Error("unused BC7 control code"));
        }
        let mode = usize::from(ctrl & 7);
        let subsets = usize::from((ctrl & 0xff) >> 6);
        let prec = bc7_precision(ctrl);
        let three = subsets == 3;
        let or0 = |v: u8| if three { 0 } else { v };
        let if3 = |v: u8| if three { v } else { 0 };
        let stored = [
            [s[4], s[5], s[6], s[7], s[8], s[9], or0(s[10]), or0(s[11])],
            [
                s[12],
                s[13],
                s[14],
                s[15],
                s[16],
                s[17],
                or0(s[18]),
                or0(s[19]),
            ],
            [
                s[20],
                s[21],
                if3(s[10]),
                if3(s[11]),
                if3(s[18]),
                if3(s[19]),
                0,
                0,
            ],
        ];
        let r = &pick(i, ep_ref, &history, &t.bc7, &zero).0;
        let mut ep = Bc7Ep {
            ctrl,
            ..Default::default()
        };
        // Rows the reference lacks build on its first row.
        let common = subsets.min(usize::from((r.ctrl & 0xff) >> 6));
        let columns = if prec[3] > 0 { 8 } else { 6 };
        for c in 0..columns {
            let p = prec[c / 2];
            if p == 0 {
                continue;
            }
            let mask = 0xffffu16 << (16 - p);
            for (row, st) in stored.iter().enumerate().take(subsets) {
                let v = st[c];
                let residual =
                    (u16::from(v >> 1) ^ (v & 1).wrapping_neg() as i8 as u16) << (16 - p);
                let base = r.rows[if row < common { row } else { 0 }][c] & mask;
                ep.rows[row][c] = base.wrapping_add(residual);
            }
        }
        let bits = BC7_INDEX[mode];
        let rx = &pick(i, ix_ref, &history, &t.bc7, &zero).1;
        let mut ix = Bc7Ix {
            bits,
            ..Default::default()
        };
        for (set, offsets) in [[22, 24, 26, 28], [12, 14, 16, 20]].into_iter().enumerate() {
            if bits[set] == 0 {
                continue;
            }
            for (k, o) in offsets.into_iter().enumerate() {
                for (b, &byte) in s[o..o + 2].iter().enumerate() {
                    let pair = nibbles(byte, k < 3);
                    for (h, &v) in pair.iter().enumerate() {
                        let p = 4 * k + 2 * b + h;
                        ix.ix[set][p] = add_index(v, bits[set], rx.ix[set][p], rx.bits[set]);
                    }
                }
            }
        }
        history[i % HISTORY] = (ep, ix);
        bc7_pack(&ep, &ix, prec, block);
    }
    Ok(())
}

fn bc7_pack(ep: &Bc7Ep, ix: &Bc7Ix, prec: [u8; 4], out: &mut [u8]) {
    let ctrl = ep.ctrl;
    let mode = ctrl & 7;
    let subsets = usize::from((ctrl & 0xff) >> 6);
    let part = usize::from(ctrl >> 8 & 63);
    let rot = usize::from(ctrl >> 3 & 3);
    let mut w = Bits::default();
    w.put(1 << mode, u32::from(mode) + 1);
    match mode {
        0 => w.put(part as u64, 4),
        1 | 2 | 3 | 7 => w.put(part as u64, 6),
        4 => {
            w.put(rot as u64, 2);
            w.put(u64::from(ctrl >> 5 & 1), 1);
        }
        5 => w.put(rot as u64, 2),
        _ => {}
    }
    let ends = 2 * subsets;
    let field = |row: usize, col: usize, p: u8| u64::from(ep.rows[row][col] >> (16 - p));
    let mut order = [0, 1, 2, 3];
    if rot != 0 {
        order.swap(3, rot - 1);
    }
    for ch in order {
        let p = prec[ch];
        if p == 0 {
            continue;
        }
        let drop = u32::from(ch == 0 && pbits(mode));
        for e in 0..ends {
            w.put(field(e / 2, 2 * ch + e % 2, p) >> drop, u32::from(p) - drop);
        }
    }
    match mode {
        1 => (0..subsets).for_each(|row| w.put(field(row, 0, prec[0]) & 1, 1)),
        m if pbits(m) => (0..ends).for_each(|e| w.put(field(e / 2, e % 2, prec[0]) & 1, 1)),
        _ => {}
    }
    let anchors: &[u8] = match subsets {
        2 => &[0, ANCHOR2[part]],
        3 => &[0, ANCHOR3A[part], ANCHOR3B[part]],
        _ => &[0],
    };
    let mut indices = |set: usize| {
        let bits = ix.bits[set];
        for (p, &v) in ix.ix[set].iter().enumerate() {
            let n = u32::from(bits) - u32::from(anchors.contains(&(p as u8)));
            w.put(u64::from(v as u16), n);
        }
    };
    match mode {
        4 => {
            indices(1);
            indices(0);
        }
        5 => {
            indices(0);
            indices(1);
        }
        _ => indices(0),
    }
    out.copy_from_slice(&w.v.to_le_bytes());
}

// BC6H.

/// Bits of endpoint 0, then of the other endpoints' R, G, B, per mode 1-14.
const BC6_BITS: [[u8; 4]; 15] = [
    [0; 4],
    [10, 5, 5, 5],
    [7, 6, 6, 6],
    [11, 5, 4, 4],
    [11, 4, 5, 4],
    [11, 4, 4, 5],
    [9, 5, 5, 5],
    [8, 6, 5, 5],
    [8, 5, 6, 5],
    [8, 5, 5, 6],
    [6, 6, 6, 6],
    [10, 10, 10, 10],
    [11, 9, 9, 9],
    [12, 8, 8, 8],
    [16, 4, 4, 4],
];
/// Mode code and its width, modes 1-14.
const BC6_CODE: [(u64, u32); 15] = [
    (0, 0),
    (0, 2),
    (1, 2),
    (2, 5),
    (6, 5),
    (10, 5),
    (14, 5),
    (18, 5),
    (22, 5),
    (26, 5),
    (30, 5),
    (3, 5),
    (7, 5),
    (11, 5),
    (15, 5),
];

/// A run of the public BC6H layout: `len` bits of channel `ch` (0-2; 3 is
/// the partition) of endpoint `ep`, from bit `first` up.
#[repr(C)]
#[derive(Clone, Copy)]
struct Run {
    ch: u8,
    ep: u8,
    first: u8,
    len: u8,
}

const fn r(ch: u8, ep: u8, first: u8, len: u8) -> Run {
    Run { ch, ep, first, len }
}

const R: u8 = 0;
const G: u8 = 1;
const B: u8 = 2;
const D: Run = r(3, 0, 0, 5);

/// The header after the mode bits, per mode 1-14. Modes 13 and 14 write the
/// high base bits in ascending order (what the console's packer does).
#[rustfmt::skip]
const BC6_LAYOUT: [&[Run]; 15] = [
    &[],
    &[
        r(G, 2, 4, 1), r(B, 2, 4, 1), r(B, 3, 4, 1), r(R, 0, 0, 10), r(G, 0, 0, 10), r(B, 0, 0, 10),
        r(R, 1, 0, 5), r(G, 3, 4, 1), r(G, 2, 0, 4), r(G, 1, 0, 5), r(B, 3, 0, 1), r(G, 3, 0, 4),
        r(B, 1, 0, 5), r(B, 3, 1, 1), r(B, 2, 0, 4), r(R, 2, 0, 5), r(B, 3, 2, 1), r(R, 3, 0, 5),
        r(B, 3, 3, 1), D,
    ],
    &[
        r(G, 2, 5, 1), r(G, 3, 4, 1), r(G, 3, 5, 1), r(R, 0, 0, 7), r(B, 3, 0, 1), r(B, 3, 1, 1),
        r(B, 2, 4, 1), r(G, 0, 0, 7), r(B, 2, 5, 1), r(B, 3, 2, 1), r(G, 2, 4, 1), r(B, 0, 0, 7),
        r(B, 3, 3, 1), r(B, 3, 5, 1), r(B, 3, 4, 1), r(R, 1, 0, 6), r(G, 2, 0, 4), r(G, 1, 0, 6),
        r(G, 3, 0, 4), r(B, 1, 0, 6), r(B, 2, 0, 4), r(R, 2, 0, 6), r(R, 3, 0, 6), D,
    ],
    &[
        r(R, 0, 0, 10), r(G, 0, 0, 10), r(B, 0, 0, 10), r(R, 1, 0, 5), r(R, 0, 10, 1), r(G, 2, 0, 4),
        r(G, 1, 0, 4), r(G, 0, 10, 1), r(B, 3, 0, 1), r(G, 3, 0, 4), r(B, 1, 0, 4), r(B, 0, 10, 1),
        r(B, 3, 1, 1), r(B, 2, 0, 4), r(R, 2, 0, 5), r(B, 3, 2, 1), r(R, 3, 0, 5), r(B, 3, 3, 1), D,
    ],
    &[
        r(R, 0, 0, 10), r(G, 0, 0, 10), r(B, 0, 0, 10), r(R, 1, 0, 4), r(R, 0, 10, 1), r(G, 3, 4, 1),
        r(G, 2, 0, 4), r(G, 1, 0, 5), r(G, 0, 10, 1), r(G, 3, 0, 4), r(B, 1, 0, 4), r(B, 0, 10, 1),
        r(B, 3, 1, 1), r(B, 2, 0, 4), r(R, 2, 0, 4), r(B, 3, 0, 1), r(B, 3, 2, 1), r(R, 3, 0, 4),
        r(G, 2, 4, 1), r(B, 3, 3, 1), D,
    ],
    &[
        r(R, 0, 0, 10), r(G, 0, 0, 10), r(B, 0, 0, 10), r(R, 1, 0, 4), r(R, 0, 10, 1), r(B, 2, 4, 1),
        r(G, 2, 0, 4), r(G, 1, 0, 4), r(G, 0, 10, 1), r(B, 3, 0, 1), r(G, 3, 0, 4), r(B, 1, 0, 5),
        r(B, 0, 10, 1), r(B, 2, 0, 4), r(R, 2, 0, 4), r(B, 3, 1, 1), r(B, 3, 2, 1), r(R, 3, 0, 4),
        r(B, 3, 4, 1), r(B, 3, 3, 1), D,
    ],
    &[
        r(R, 0, 0, 9), r(B, 2, 4, 1), r(G, 0, 0, 9), r(G, 2, 4, 1), r(B, 0, 0, 9), r(B, 3, 4, 1),
        r(R, 1, 0, 5), r(G, 3, 4, 1), r(G, 2, 0, 4), r(G, 1, 0, 5), r(B, 3, 0, 1), r(G, 3, 0, 4),
        r(B, 1, 0, 5), r(B, 3, 1, 1), r(B, 2, 0, 4), r(R, 2, 0, 5), r(B, 3, 2, 1), r(R, 3, 0, 5),
        r(B, 3, 3, 1), D,
    ],
    &[
        r(R, 0, 0, 8), r(G, 3, 4, 1), r(B, 2, 4, 1), r(G, 0, 0, 8), r(B, 3, 2, 1), r(G, 2, 4, 1),
        r(B, 0, 0, 8), r(B, 3, 3, 1), r(B, 3, 4, 1), r(R, 1, 0, 6), r(G, 2, 0, 4), r(G, 1, 0, 5),
        r(B, 3, 0, 1), r(G, 3, 0, 4), r(B, 1, 0, 5), r(B, 3, 1, 1), r(B, 2, 0, 4), r(R, 2, 0, 6),
        r(R, 3, 0, 6), D,
    ],
    &[
        r(R, 0, 0, 8), r(B, 3, 0, 1), r(B, 2, 4, 1), r(G, 0, 0, 8), r(G, 2, 5, 1), r(G, 2, 4, 1),
        r(B, 0, 0, 8), r(G, 3, 5, 1), r(B, 3, 4, 1), r(R, 1, 0, 5), r(G, 3, 4, 1), r(G, 2, 0, 4),
        r(G, 1, 0, 6), r(G, 3, 0, 4), r(B, 1, 0, 5), r(B, 3, 1, 1), r(B, 2, 0, 4), r(R, 2, 0, 5),
        r(B, 3, 2, 1), r(R, 3, 0, 5), r(B, 3, 3, 1), D,
    ],
    &[
        r(R, 0, 0, 8), r(B, 3, 1, 1), r(B, 2, 4, 1), r(G, 0, 0, 8), r(B, 2, 5, 1), r(G, 2, 4, 1),
        r(B, 0, 0, 8), r(B, 3, 5, 1), r(B, 3, 4, 1), r(R, 1, 0, 5), r(G, 3, 4, 1), r(G, 2, 0, 4),
        r(G, 1, 0, 5), r(B, 3, 0, 1), r(G, 3, 0, 4), r(B, 1, 0, 6), r(B, 2, 0, 4), r(R, 2, 0, 5),
        r(B, 3, 2, 1), r(R, 3, 0, 5), r(B, 3, 3, 1), D,
    ],
    &[
        r(R, 0, 0, 6), r(G, 3, 4, 1), r(B, 3, 0, 1), r(B, 3, 1, 1), r(B, 2, 4, 1), r(G, 0, 0, 6),
        r(G, 2, 5, 1), r(B, 2, 5, 1), r(B, 3, 2, 1), r(G, 2, 4, 1), r(B, 0, 0, 6), r(G, 3, 5, 1),
        r(B, 3, 3, 1), r(B, 3, 5, 1), r(B, 3, 4, 1), r(R, 1, 0, 6), r(G, 2, 0, 4), r(G, 1, 0, 6),
        r(G, 3, 0, 4), r(B, 1, 0, 6), r(B, 2, 0, 4), r(R, 2, 0, 6), r(R, 3, 0, 6), D,
    ],
    &[r(R, 0, 0, 10), r(G, 0, 0, 10), r(B, 0, 0, 10), r(R, 1, 0, 10), r(G, 1, 0, 10), r(B, 1, 0, 10)],
    &[
        r(R, 0, 0, 10), r(G, 0, 0, 10), r(B, 0, 0, 10), r(R, 1, 0, 9), r(R, 0, 10, 1), r(G, 1, 0, 9),
        r(G, 0, 10, 1), r(B, 1, 0, 9), r(B, 0, 10, 1),
    ],
    &[
        r(R, 0, 0, 10), r(G, 0, 0, 10), r(B, 0, 0, 10), r(R, 1, 0, 8), r(R, 0, 10, 2), r(G, 1, 0, 8),
        r(G, 0, 10, 2), r(B, 1, 0, 8), r(B, 0, 10, 2),
    ],
    &[
        r(R, 0, 0, 10), r(G, 0, 0, 10), r(B, 0, 0, 10), r(R, 1, 0, 4), r(R, 0, 10, 6), r(G, 1, 0, 4),
        r(G, 0, 10, 6), r(B, 1, 0, 4), r(B, 0, 10, 6),
    ],
];

fn bc6_index_bits(mode: u8) -> u8 {
    match mode {
        1..=10 => 3,
        11..=14 => 4,
        _ => 0,
    }
}

fn bc6<'a>(
    records: impl Iterator<Item = &'a [u8]>,
    out: impl Iterator<Item = &'a mut [u8]>,
    dictionary: &[(Bc6Ep, Bc6Ix)],
) -> Result<(), Error> {
    let mut history = vec![(Bc6Ep::default(), Bc6Ix::default()); HISTORY];
    let zero = (
        Bc6Ep::default(),
        Bc6Ix {
            mode: 11,
            ..Default::default()
        },
    );
    let z = |v: u16| (v >> 1) ^ (v & 1).wrapping_neg();
    let wide = |a: u8, b: u8| {
        (0..8).fold(0u16, |acc, k| {
            acc | u16::from(a >> k & 1) << (2 * k) | u16::from(b >> k & 1) << (2 * k + 1)
        })
    };
    for (i, (s, block)) in records.zip(out).enumerate() {
        let (ep_ref, ix_ref) = references(s, true);
        let mode = s[30].wrapping_add(1);
        if !(1..=14).contains(&mode) {
            return Err(Error("BC6H mode out of range"));
        }
        let two = mode < 11;
        let shift = BC6_BITS[usize::from(mode)].map(|b| 16 - u32::from(b));
        let e0 = [wide(s[4], s[5]), wide(s[6], s[7]), wide(s[8], s[9])].map(z);
        let e1 = [wide(s[10], s[11]), wide(s[12], s[13]), wide(s[14], s[15])].map(z);
        let (e2, e3) = if two {
            (
                [s[16], s[18], s[20]].map(|v| z(v.into())),
                [s[17], s[19], s[21]].map(|v| z(v.into())),
            )
        } else {
            (e0, e1)
        };
        let r = &pick(i, ep_ref, &history, dictionary, &zero).0;
        let mut ep = Bc6Ep::default();
        // Endpoint 0 at the base precision, the others per channel; the
        // reference is cut by the mask after the sum.
        let mask = |sh: u32| 0xffffu16 << sh;
        for ((e, &r), res) in ep.e[0].iter_mut().zip(&r.e[0]).zip(e0) {
            *e = r.wrapping_add(res << shift[0]) & mask(shift[0]);
        }
        for (k, res) in [e1, e2, e3]
            .iter()
            .enumerate()
            .take(if two { 3 } else { 1 })
        {
            for c in 0..3 {
                ep.e[k + 1][c] =
                    r.e[k + 1][c].wrapping_add(res[c] << shift[1 + c]) & mask(shift[1 + c]);
            }
        }
        if !two {
            for c in 0..3 {
                ep.e[2][c] = (ep.e[0][c] >> shift[0]) << shift[1];
            }
            ep.e[3] = ep.e[1];
        }
        let rx = &pick(i, ix_ref, &history, dictionary, &zero).1;
        let bits = bc6_index_bits(mode);
        let mut ix = Bc6Ix {
            mode,
            ..Default::default()
        };
        for k in 0..8 {
            for (h, v) in nibbles(s[22 + k], k < 6).into_iter().enumerate() {
                let p = 2 * k + h;
                ix.ix[p] = add_index(v, bits, rx.ix[p], bc6_index_bits(rx.mode));
            }
        }
        history[i % HISTORY] = (ep, ix);
        // Fields: the working value has its top bit flipped.
        let field = |k: usize, c: usize| {
            let sh = if k == 0 { shift[0] } else { shift[1 + c] };
            u64::from((ep.e[k][c] ^ 0x8000) >> sh)
        };
        let mut w = Bits::default();
        let (code, n) = BC6_CODE[usize::from(mode)];
        w.put(code, n);
        let part = s[31] & 31;
        for run in BC6_LAYOUT[usize::from(mode)] {
            if run.ch == 3 {
                w.put(part.into(), 5);
            } else {
                w.put(
                    field(run.ep.into(), run.ch.into()) >> run.first,
                    run.len.into(),
                );
            }
        }
        let anchor = if two { ANCHOR2[usize::from(part)] } else { 0 };
        for (p, &v) in ix.ix.iter().enumerate() {
            let short = p == 0 || p == usize::from(anchor);
            let v = (v as u16).wrapping_add(1 << (bits - 1));
            w.put(v.into(), u32::from(bits) - u32::from(short));
        }
        block.copy_from_slice(&w.v.to_le_bytes());
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    /// The BC7 dictionary as the console's decoder reads it: the word after
    /// the widths is pixel 0's index (the widths again in all entries but the
    /// first), so set 1 holds only the spilled 32nd word. The old reading
    /// (`LARP_BCPACK_OLD_BC7=1`) is the same words one pixel earlier.
    #[test]
    fn bc7_dictionary_indices_line_up() {
        let (new, old) = (
            Tables::parse_with(BUILTIN, false).unwrap(),
            Tables::parse_with(BUILTIN, true).unwrap(),
        );
        for (k, ((_, ix), (_, was))) in new.bc7.iter().zip(&old.bc7).enumerate() {
            assert!(
                ix.bits[1] != 0 || ix.ix[1][1..] == [0; 15],
                "entry {k}: {:?}",
                ix.ix
            );
            if k > 0 {
                let widths = i16::from(ix.bits[0]) | i16::from(ix.bits[1]) << 8;
                assert_eq!(ix.ix[0][0], widths, "entry {k}");
            }
            assert_eq!(
                ix.ix.as_flattened()[1..],
                was.ix.as_flattened()[..31],
                "entry {k}"
            );
        }
    }

    /// Tables we made: uniform models, identity ranks, a BC7 code per mode,
    /// empty dictionaries.
    fn tables() -> Vec<u8> {
        let mut t = Vec::new();
        for m in 0..MODELS {
            let g = m / 16;
            for b in 0..BUCKETS {
                let f: u16 = if b < g + 2 { 1 << (15 - g) } else { 0 };
                t.extend_from_slice(&f.to_le_bytes());
            }
        }
        t.extend((0..=255u8).map(|v| v & 0x77)); // rank1 (unused by the tests beyond 2-bit fields)
        t.extend(0..64u8); // rank3a
        t.extend(0..=255u8); // rank3c
        t.extend((0..64u8).map(|v| (v & 7) | (v >> 3) << 4)); // rank4: low 3 bits, next 3 bits
        t.extend(0..64u8); // rank5
        for code in 0..512u16 {
            // Code c: mode 6 (one subset), the only one the tests use.
            let ctrl: u16 = if code == 0 { 0x46 } else { 0 };
            t.extend_from_slice(&ctrl.to_le_bytes());
        }
        t.resize(TABLES_SIZE, 0);
        t
    }

    /// A lane's symbols as one fragment: uniform model, rANS from 2^24, no
    /// reset, so the lane keeps 2^24 when it ends.
    fn fragment(width: u8, symbols: &[u8]) -> Vec<u8> {
        let f = 1u32 << (15 - width);
        let mut x = LOW;
        let mut bytes = Vec::new();
        for &s in symbols.iter().rev() {
            let (freq, start) = if s == 0 {
                (f - 1, 1)
            } else {
                (f, u32::from(s) * f)
            };
            while x >= (freq << 16) {
                bytes.push(x as u8);
                x >>= 8;
            }
            x = ((x / freq) << 16) + x % freq + start;
        }
        bytes.extend_from_slice(&x.to_le_bytes());
        bytes.reverse();
        let mut out = vec![0];
        if bytes.len() > 256 {
            out[0] |= 0x20;
            let n = bytes.len() - 257;
            out.extend_from_slice(&[n as u8, (n >> 8) as u8]);
        } else {
            out.push((bytes.len() - 1) as u8);
        }
        out.extend(bytes);
        out
    }

    /// Interleaves per-lane fragments the way the decoder takes bytes. A lane
    /// that has finished still asks: a filler fragment (two payload bytes)
    /// brings its state to 2^24 with a byte latched, which parks it for good.
    fn stream(t: &Tables, widths: &[u8], per: usize, records: &[Vec<u8>]) -> Vec<u8> {
        let stride = widths.len() * per;
        let mut queues: Vec<std::collections::VecDeque<u8>> = (0..widths.len())
            .map(|j| {
                let syms: Vec<u8> = records
                    .iter()
                    .flat_map(|r| r[j * per..j * per + per].to_vec())
                    .collect();
                let mut bytes = fragment(widths[j], &syms);
                bytes.extend([0, 1, 0, 0]);
                bytes.into()
            })
            .collect();
        let mut out = Vec::new();
        let mut check = vec![0; records.len() * stride];
        let fetch = |j: usize| {
            let b = queues[j]
                .pop_front()
                .expect("a parked lane asked for input");
            out.push(b);
            Some(b)
        };
        lanes(t, widths, per, records.len(), fetch, &mut check).unwrap();
        assert_eq!(check, records.concat());
        out
    }

    /// One rANS decode as first written: scan for the bucket, divide for the
    /// symbol, rebuild its frequency and start from the symbol.
    fn reference_decode(t: &Tables, model: u8, x: u32) -> (u8, u32) {
        let (freq, start) = (&t.freq[usize::from(model)], &t.start[usize::from(model)]);
        let slot = x & 0xffff;
        let b = start[1..BUCKETS].iter().filter(|&&s| s <= slot).count();
        let sym = match b {
            0 => 0,
            1 => 1,
            _ => (1u32 << (b - 1)) + (slot - start[b]) / freq[b],
        } as u8;
        let (f, c) = if sym == 0 {
            (freq[0] - 1, 1)
        } else {
            let k = (8 - sym.leading_zeros()) as usize;
            let f = freq[k];
            (
                f,
                ((u32::from(sym) - (1 << (k - 1))) * f + start[k]) & 0xffff,
            )
        };
        (
            sym,
            (x >> 16).wrapping_mul(f).wrapping_sub(c).wrapping_add(slot),
        )
    }

    /// Pseudo-random records that fit each lane's alphabet; BC7 keeps control
    /// code 0 (mode 6), the only one the synthetic tables define.
    fn random_records(widths: &[u8], per: usize, blocks: usize, bc7: bool) -> Vec<Vec<u8>> {
        let mut seed = 0x9e37_79b9_7f4a_7c15u64;
        (0..blocks)
            .map(|_| {
                let mut r: Vec<u8> = (0..widths.len() * per)
                    .map(|k| {
                        seed ^= seed << 13;
                        seed ^= seed >> 7;
                        seed ^= seed << 17;
                        let alphabet = 1u32 << (widths[k / per] + 1);
                        (seed as u32 % alphabet) as u8
                    })
                    .collect();
                if bc7 {
                    r[30] = 0;
                    r[31] = 0;
                }
                r
            })
            .collect()
    }

    /// xorshift64.
    struct Rng(u64);

    impl Rng {
        fn next(&mut self) -> u64 {
            self.0 ^= self.0 << 13;
            self.0 ^= self.0 >> 7;
            self.0 ^= self.0 << 17;
            self.0
        }
        fn below(&mut self, n: u64) -> u64 {
            self.next() % n
        }
    }

    /// A payload in any model of `t`: rANS from 2^24 backwards, as
    /// [`fragment`] for the uniform one. The symbols decode from a lane
    /// state of 0 and leave it at 2^24.
    fn payload(t: &Tables, model: usize, symbols: &[u8]) -> Vec<u8> {
        let (freq, start) = (&t.freq[model], &t.start[model]);
        let mut x = LOW;
        let mut bytes = Vec::new();
        for &s in symbols.iter().rev() {
            let (f, c) = if s == 0 {
                (freq[0] - 1, 1)
            } else {
                let k = (8 - s.leading_zeros()) as usize;
                (
                    freq[k],
                    start[k] + (u32::from(s) - (1 << (k - 1))) * freq[k],
                )
            };
            while x >= (f << 16) {
                bytes.push(x as u8);
                x >>= 8;
            }
            x = ((x / f) << 16) + x % f + c;
        }
        bytes.extend_from_slice(&x.to_le_bytes());
        bytes.reverse();
        bytes
    }

    /// A symbol of `model` as often as the model codes it (a random slot's).
    fn sample(t: &Tables, model: u8, rng: &mut Rng) -> u8 {
        loop {
            let slot = rng.below(1 << 16) as u32;
            if slot != 0 {
                return reference_decode(t, model, 0x100 << 16 | slot).0;
            }
        }
    }

    /// A valid stream in the tables `t`: per lane, fragments of random models
    /// (alphabets shrunk by the header's top bits, all 16 shapes), short and
    /// long, each but the last ending with a reset, symbols drawn as each
    /// model codes them; BC7's control lane (`ctrl`) only draws pairs that
    /// name a control code. Returns the stream and its records.
    fn random_stream(
        t: &Tables,
        widths: &[u8],
        per: usize,
        blocks: usize,
        ctrl: bool,
        valid_bc6: bool,
        rng: &mut Rng,
    ) -> (Vec<u8>, Vec<u8>) {
        stream_models(t, widths, per, blocks, ctrl, valid_bc6, rng, false)
    }

    /// A texture's blocks repeat, and so do its models: 8 fragments in 10 use
    /// the lane's widest group, 6 in 10 one of three shapes of it. The rest
    /// spread as `stream_models` does without the bias.
    fn hot_models(rng: &mut Rng, w: u8) -> (u8, u8) {
        let shrink = if rng.below(10) < 8 { 0 } else { rng.below(u64::from(w.min(3)) + 1) as u8 };
        let shape = if rng.below(10) < 6 { rng.below(3) as u8 } else { rng.below(16) as u8 };
        (shrink, shape)
    }

    /// [`random_stream`] with the models gathered (`hot`) instead of spread
    /// over the four groups and sixteen shapes a lane's width allows.
    fn stream_models(
        t: &Tables,
        widths: &[u8],
        per: usize,
        blocks: usize,
        ctrl: bool,
        valid_bc6: bool,
        rng: &mut Rng,
        hot: bool,
    ) -> (Vec<u8>, Vec<u8>) {
        let stride = widths.len() * per;
        let mut records = vec![0u8; blocks * stride];
        let mut queues = Vec::new();
        for (j, &w) in widths.iter().enumerate() {
            let count = blocks * per;
            let (mut syms, mut bytes) = (Vec::with_capacity(count), Vec::new());
            while syms.len() < count {
                let most = if rng.below(4) == 0 { 2000 } else { 120 };
                let n = (per * (1 + rng.below(most) as usize)).min(count - syms.len());
                let (shrink, shape) = if hot {
                    hot_models(rng, w)
                } else {
                    (rng.below(u64::from(w.min(3)) + 1) as u8, rng.below(16) as u8)
                };
                let model = (w - shrink) * 16 + shape;
                let mut frag = Vec::with_capacity(n);
                while frag.len() < n {
                    let pair = [
                        sample(t, model, rng),
                        if per == 2 { sample(t, model, rng) } else { 0 },
                    ];
                    if valid_bc6 && j == 15 && pair[0] >= 14 {
                        continue;
                    }
                    if ctrl
                        && j == 15
                        && t.ctrl7[usize::from(pair[1] & 15) << 5 | usize::from(pair[0] & 31)] == 0
                    {
                        continue;
                    }
                    frag.extend_from_slice(&pair[..per]);
                }
                let last = syms.len() + n == count;
                let body = payload(t, usize::from(model), &frag);
                let mut head = shrink << 6 | shape | if last { 0 } else { 0x10 };
                if body.len() > 256 {
                    head |= 0x20;
                    let k = body.len() - 257;
                    bytes.extend_from_slice(&[head, k as u8, (k >> 8) as u8]);
                } else {
                    bytes.extend_from_slice(&[head, (body.len() - 1) as u8]);
                }
                bytes.extend(body);
                syms.extend(frag);
            }
            // The filler that parks the lane (see `stream`).
            bytes.extend([0, 1, 0, 0]);
            for (i, &sym) in syms.iter().enumerate() {
                records[(i / per) * stride + j * per + i % per] = sym;
            }
            queues.push(std::collections::VecDeque::from(bytes));
        }
        let mut src = Vec::new();
        let mut check = vec![0; records.len()];
        let fetch = |j: usize| {
            let b = queues[j]
                .pop_front()
                .expect("a parked lane asked for input");
            src.push(b);
            Some(b)
        };
        lanes(t, widths, per, blocks, fetch, &mut check).unwrap();
        assert_eq!(check, records, "the reference lanes decode what was coded");
        (src, records)
    }

    const LAYOUTS: [(u8, &[u8], usize); 6] = [
        (1, &[7, 7, 4, 5, 4, 4, 5, 4, 7, 7, 7, 7], 1),
        (3, &[3, 3, 7, 5, 5, 5, 5, 4, 5, 4, 7, 7], 2),
        (4, &[7, 7, 7, 7, 5, 5, 5, 5, 5, 5, 5, 5], 1),
        (5, &[3, 3, 7, 7, 5, 5, 5, 5, 5, 5, 5, 5], 2),
        (6, &[3, 3, 7, 7, 7, 4, 4, 4, 5, 5, 5, 7, 7, 7, 7, 4], 2),
        (7, &[3, 3, 7, 7, 7, 7, 7, 6, 6, 4, 5, 7, 7, 7, 7, 4], 2),
    ];

    /// Compare complete Zig block reconstruction with the original Rust path,
    /// including dictionary references and history wrap-around at 256 blocks.
    #[cfg(feature = "zig-texture")]
    #[test]
    fn zig_plain_matches_rust_for_all_supported_formats() {
        for tables in [Tables::parse(&tables()).unwrap(), Tables::builtin().unwrap()] {
            for (bc, widths, per) in LAYOUTS {
                if bc == 6 || bc == 7 { continue; }
                for blocks in [1, 2, 17, 255, 256, 257, 1000] {
                    let mut records = random_records(widths, per, blocks, false).concat();
                    let stride = widths.len() * per;
                    // A distance of 255 in the first block must use the
                    // dictionary rather than an uninitialised history slot.
                    if per == 1 { records[0] = 0; records[1] = 255; }
                    else { records[0] = 0; records[1] = 0; records[2] = 15; records[3] = 15; }
                    let bytes = if bc == 1 || bc == 4 { 8 } else { 16 };
                    let mut expected = vec![0u8; blocks * bytes];
                    let mut actual = vec![0xa5u8; blocks * bytes];
                    let inputs = records.chunks_exact(stride);
                    let output = expected.chunks_exact_mut(bytes);
                    match bc {
                        1 => plain(inputs, output, &tables.bc1, &BC1, |s| bc1_residual(&tables, s), bc1_pack),
                        3 => plain(inputs, output, &tables.bc3, &BC3, |s| bc3_residual(&tables, s), bc3_pack),
                        4 => plain(inputs, output, &tables.bc4, &BC4, |s| bc4_residual(&tables, s), bc4_pack),
                        5 => plain(inputs, output, &tables.bc5, &BC5, |s| bc5_residual(&tables, s), bc5_pack),
                        _ => unreachable!(),
                    }.unwrap();
                    assert!(zig_plain(bc, &records, &mut actual, &tables));
                    assert_eq!(actual, expected, "BC{bc}, {blocks} blocks");
                    let mut unchanged = vec![0x5a; blocks * bytes];
                    assert!(!zig_plain(bc, &records[..records.len() - 1], &mut unchanged, &tables));
                    assert!(unchanged.iter().all(|&v| v == 0x5a));
                }
            }
        }
    }

    #[cfg(feature = "zig-texture")]
    #[test]
    fn decode_with_zig_plain_matches_rust_from_compressed_stream() {
        let mut rng = Rng(0x5aa5_1234_789a_bcde);
        for t in [Tables::parse(&tables()).unwrap(), Tables::builtin().unwrap()] {
            for (bc, widths, per) in LAYOUTS {
                if !matches!(bc, 1 | 3 | 4 | 5) { continue; }
                for blocks in [1, 17, 257, 1000] {
                    let (src, records) = random_stream(&t, widths, per, blocks, false, false, &mut rng);
                    let bytes = if bc == 1 || bc == 4 { 8 } else { 16 };
                    let mut expected = vec![0; blocks * bytes];
                    let input = records.chunks_exact(widths.len() * per);
                    let output = expected.chunks_exact_mut(bytes);
                    match bc {
                        1 => plain(input, output, &t.bc1, &BC1, |s| bc1_residual(&t, s), bc1_pack),
                        3 => plain(input, output, &t.bc3, &BC3, |s| bc3_residual(&t, s), bc3_pack),
                        4 => plain(input, output, &t.bc4, &BC4, |s| bc4_residual(&t, s), bc4_pack),
                        5 => plain(input, output, &t.bc5, &BC5, |s| bc5_residual(&t, s), bc5_pack),
                        _ => unreachable!(),
                    }.unwrap();
                    let mut actual = vec![0; expected.len()];
                    decode(bc, &src, &mut actual, &t).unwrap();
                    assert_eq!(actual, expected, "BC{bc}, {blocks} blocks");
                }
            }
        }
    }

    #[cfg(feature = "zig-texture")]
    #[test]
    fn zig_bc6_matches_original_across_modes_and_history() {
        let mut rng = Rng(0x9123_4567_89ab_cdef);
        for t in [Tables::parse(&tables()).unwrap(), Tables::builtin().unwrap()] {
            for blocks in [1, 2, 17, 255, 256, 257, 1000] {
                for mode in 1..=14u8 {
                    let mut records: Vec<u8> = (0..blocks * 32).map(|_| rng.next() as u8).collect();
                    for record in records.chunks_exact_mut(32) { record[30] = mode - 1; }
                    let mut expected = vec![0; blocks * 16];
                    let mut actual = vec![0; blocks * 16];
                    bc6(records.chunks_exact(32), expected.chunks_exact_mut(16), &t.bc6).unwrap();
                    assert!(zig_bc6(&records, &mut actual, &t));
                    assert_eq!(actual, expected, "BC6 mode {mode}, {blocks} blocks");
                }
            }
        }
    }

    #[cfg(feature = "zig-texture")]
    #[test]
    fn zig_bc6_matches_compressed_stream_output_and_rejects_invalid_mode() {
        let t = Tables::parse(&tables()).unwrap();
        let (_, widths, per) = LAYOUTS.iter().find(|(bc, _, _)| *bc == 6).copied().unwrap();
        for blocks in [1, 17, 257] {
            let mut records = random_records(widths, per, blocks, false);
            for (i, record) in records.iter_mut().enumerate() { record[30] = (i % 14) as u8; }
            let src = stream(&t, widths, per, &records);
            let all = records.concat();
            let mut expected = vec![0; blocks * 16];
            bc6(all.chunks_exact(32), expected.chunks_exact_mut(16), &t.bc6).unwrap();
            let mut actual = vec![0; blocks * 16];
            decode(6, &src, &mut actual, &t).unwrap();
            assert_eq!(actual, expected, "{blocks} blocks");
            let mut invalid = all;
            invalid[30] = 14;
            assert!(!zig_bc6(&invalid, &mut actual, &t));
        }
    }

    #[cfg(feature = "zig-texture")]
    #[test]
    fn zig_bc7_matches_original_for_every_control_and_history() {
        let mut rng = Rng(0x1324_5678_9abc_def0);
        for t in [Tables::parse(&tables()).unwrap(), Tables::parse_with(BUILTIN, false).unwrap(), Tables::parse_with(BUILTIN, true).unwrap()] {
            let controls: Vec<usize> = t.ctrl7.iter().enumerate().filter_map(|(i, &c)| (c != 0).then_some(i)).collect();
            for &control in &controls {
                let mut record: Vec<u8> = (0..32).map(|_| rng.next() as u8).collect();
                record[30] = (control & 31) as u8;
                record[31] = (control >> 5) as u8;
                let mut expected = [0; 16];
                let mut actual = [0; 16];
                bc7(record.chunks_exact(32), expected.chunks_exact_mut(16), &t).unwrap();
                assert!(zig_bc7(&record, &mut actual, &t), "control {control}");
                assert_eq!(actual, expected, "control {control}");
            }
            for blocks in [1, 2, 17, 255, 256, 257, 1000] {
                let mut records: Vec<u8> = (0..blocks * 32).map(|_| rng.next() as u8).collect();
                for rec in records.chunks_exact_mut(32) {
                    let control = controls[rng.below(controls.len() as u64) as usize];
                    rec[30] = (control & 31) as u8;
                    rec[31] = (control >> 5) as u8;
                }
                let mut expected = vec![0; blocks * 16];
                let mut actual = vec![0; blocks * 16];
                bc7(records.chunks_exact(32), expected.chunks_exact_mut(16), &t).unwrap();
                assert!(zig_bc7(&records, &mut actual, &t));
                assert_eq!(actual, expected, "BC7, {blocks} blocks");
            }
        }
    }

    #[cfg(feature = "zig-texture")]
    #[test]
    fn zig_bc7_matches_compressed_stream_and_rejects_unused_control() {
        let t = Tables::parse(&tables()).unwrap();
        let (_, widths, per) = LAYOUTS.iter().find(|(bc, _, _)| *bc == 7).copied().unwrap();
        for blocks in [1, 17, 257] {
            let records = random_records(widths, per, blocks, true);
            let src = stream(&t, widths, per, &records);
            let mut expected = vec![0; blocks * 16];
            bc7(records.concat().chunks_exact(32), expected.chunks_exact_mut(16), &t).unwrap();
            let mut actual = vec![0; blocks * 16];
            decode(7, &src, &mut actual, &t).unwrap();
            assert_eq!(actual, expected);
            let mut invalid = records.concat();
            invalid[30] = 1;
            assert!(!zig_bc7(&invalid, &mut actual, &t));
        }
    }

    #[cfg(feature = "zig-texture")]
    #[test]
    fn zig_sections_match_rust_for_both_bc7_dictionary_modes() {
        for mut bytes in [BUILTIN.to_vec(), tables(), vec![0; TABLES_SIZE], vec![0xff; TABLES_SIZE]] {
            for old in [false, true] {
                let content = &bytes[MODELS * BUCKETS * 2..];
                let mut rust_reader = Reader(content);
                let mut zig_reader = Reader(content);
                let a = rust_sections(&mut rust_reader, old);
                let b = zig_sections(&mut zig_reader, old).unwrap();
                assert_eq!(a.rank1, b.rank1); assert_eq!(a.rank3a, b.rank3a); assert_eq!(a.rank3c, b.rank3c);
                assert_eq!(a.rank4, b.rank4); assert_eq!(a.rank5, b.rank5); assert_eq!(a.ctrl7, b.ctrl7);
                assert_eq!(a.bc1, b.bc1); assert_eq!(a.bc3, b.bc3); assert_eq!(a.bc4, b.bc4); assert_eq!(a.bc5, b.bc5);
                assert_eq!(a.bc6, b.bc6); assert_eq!(a.bc7, b.bc7);
                assert_eq!(rust_reader.0.len(), 0); assert_eq!(zig_reader.0.len(), 0);
                assert!(zig_sections(&mut Reader(&content[..content.len() - 1]), old).is_err());
            }
            bytes.clear();
        }
    }

    #[cfg(feature = "zig-texture")]
    #[test]
    fn zig_model_tables_match_original_and_reject_bad_models() {
        for original in [tables(), BUILTIN.to_vec()] {
            let mut variants = vec![original.clone()];
            let mut empty = original.clone();
            empty[0..2].fill(0);
            variants.push(empty);
            let mut not_tiled = original.clone();
            not_tiled[0] ^= 1;
            variants.push(not_tiled);
            for model in [0, 1, 15, 16, 47, 64, 95, 127] {
                let mut changed = original.clone();
                let at = model * BUCKETS * 2;
                changed[at] ^= 0x40;
                variants.push(changed);
            }
            for bytes in variants {
                let mut f1 = [[0; BUCKETS]; MODELS];
                let mut f2 = f1;
                let mut s1 = [[0; BUCKETS + 1]; MODELS];
                let mut s2 = s1;
                let mut b1 = Box::new([[0; 256]; MODELS]);
                let mut b2 = b1.clone();
                let mut r1 = [[0; BUCKETS]; MODELS];
                let mut r2 = r1;
                let a = rust_models(&mut Reader(&bytes), &mut f1, &mut s1, &mut b1, &mut r1);
                let b = zig_models(&mut Reader(&bytes), &mut f2, &mut s2, &mut b2, &mut r2);
                assert_eq!(a, b);
                if a.is_ok() {
                    assert_eq!(f1, f2); assert_eq!(s1, s2); assert_eq!(b1, b2); assert_eq!(r1, r2);
                }
            }
        }
    }

    #[cfg(feature = "zig-texture")]
    #[test]
    fn zig_scalar_lanes_match_rust_for_valid_and_corrupt_streams() {
        let mut rng = Rng(0x1234_5678_9abc_def0);
        for t in [Tables::parse(&tables()).unwrap(), Tables::builtin().unwrap()] {
            for (bc, widths, per) in LAYOUTS {
                for blocks in [1, 2, 17, 255, 256, 257, 1000] {
                    let (src, records) = random_stream(&t, widths, per, blocks, bc == 7, false, &mut rng);
                    let mut inputs = vec![src.clone(), src[..src.len() / 2].to_vec(), vec![0; src.len()]];
                    for _ in 0..3 {
                        let mut changed = src.clone();
                        let at = rng.below(changed.len() as u64) as usize;
                        changed[at] ^= 1 << rng.below(8);
                        inputs.push(changed);
                    }
                    for input in inputs {
                        let mut expected = vec![0; records.len()];
                        let mut actual = vec![0; records.len()];
                        let mut next = input.iter().copied();
                        let rust_ok = lanes(&t, widths, per, blocks, |_| next.next(), &mut expected).is_ok();
                        let zig_ok = zig_lanes(&t, widths, per, blocks, &input, &mut actual);
                        assert_eq!(zig_ok, rust_ok, "BC{bc}, {blocks} blocks");
                        if rust_ok { assert_eq!(actual, expected, "BC{bc}, {blocks} blocks"); }
                    }
                }
            }
        }
    }

    /// The AVX2 lanes give what the scalar lanes give, result and every
    /// record byte, on every layout in our tables and the shipped ones:
    /// valid streams (all model shapes, short and long fragments, resets),
    /// the uniform-model ones, and the same with flipped bits, cut short,
    /// or noise.
    #[test]
    fn avx2_lanes_are_the_scalar_lanes() {
        if !std::is_x86_feature_detected!("avx2") {
            return;
        }
        let mut rng = Rng(0x0dd5_eed5_a5a5_1234);
        let (mut runs, mut errors) = (0, 0);
        for (shipped, t) in [
            (false, Tables::parse(&tables()).unwrap()),
            (true, Tables::builtin().unwrap()),
        ] {
            for (bc, widths, per) in LAYOUTS {
                for blocks in [1, 2, 3, 17, 255, 256, 257, 1000, 3000] {
                    let (src, records) =
                        random_stream(&t, widths, per, blocks, shipped && bc == 7, false, &mut rng);
                    let mut inputs = vec![
                        src.clone(),
                        stream(&t, widths, per, &random_records(widths, per, blocks, false)),
                    ];
                    for _ in 0..6 {
                        let mut bad = src.clone();
                        for _ in 0..=rng.below(3) {
                            let k = rng.below(bad.len() as u64) as usize;
                            bad[k] ^= 1 << rng.below(8);
                        }
                        inputs.push(bad);
                    }
                    inputs.push(src[..rng.below(src.len() as u64) as usize].to_vec());
                    inputs.push((0..src.len()).map(|_| rng.next() as u8).collect());
                    for (n, input) in inputs.iter().enumerate() {
                        let (mut want, mut got) =
                            (vec![0x5au8; records.len()], vec![0xa5u8; records.len()]);
                        let mut next = input.iter().copied();
                        let w = lanes(&t, widths, per, blocks, |_| next.next(), &mut want);
                        let g = avx2::lanes(&t, widths, per, blocks, input, &mut got);
                        assert_eq!(g, w, "BC{bc}, {blocks} blocks, input {n}");
                        if w.is_ok() {
                            assert!(got == want, "BC{bc}, {blocks} blocks, input {n}");
                        } else {
                            errors += 1;
                        }
                        if n == 0 {
                            assert!(got == records, "BC{bc}, {blocks} blocks: the coded records");
                        }
                        runs += 1;
                    }
                }
            }
        }
        // Both outcomes were exercised.
        assert!(errors > 0 && errors < runs, "{errors} errors in {runs}");
    }

    /// The destination is untouched when rANS cannot supply even one record.
    /// BC6/BC7 reconstruction errors are a separate, non-transactional case.
    #[test]
    fn truncated_entropy_leaves_destination_untouched_for_all_formats() {
        let t = Tables::builtin().unwrap();
        let mut rng = Rng(0xfe94_5801_62dc_7239);
        for (bc, widths, per) in LAYOUTS {
            let block_bytes = if bc == 1 || bc == 4 { 8 } else { 16 };
            let (src, _) = random_stream(&t, widths, per, 257, bc == 7, bc == 6, &mut rng);
            for cut in [0, 1, src.len() / 2] {
                let mut dst = vec![0xa5; block_bytes * 257];
                assert!(decode(bc, &src[..cut], &mut dst, &t).is_err(), "BC{bc}, cut {cut}");
                assert!(dst.iter().all(|&b| b == 0xa5), "BC{bc}, cut {cut}");
            }
            let mut short = vec![0xa5; block_bytes - 1];
            assert!(decode(bc, &src, &mut short, &t).is_err(), "BC{bc}: short output");
            assert!(short.iter().all(|&b| b == 0xa5));
        }
    }

    /// A bad mode/control after a valid first block must return an error and
    /// must not write outside the supplied destination. Its contents on
    /// error are unspecified: both partial writes and no writes are allowed.
    #[test]
    fn bc6_bc7_reconstruction_errors_are_reported_without_out_of_bounds_writes() {
        let t = Tables::parse(&tables()).unwrap();
        for (bc, widths, per) in LAYOUTS {
            if bc != 6 && bc != 7 { continue; }
            let mut records = random_records(widths, per, 2, bc == 7);
            records[0][30] = 0;
            records[0][31] = 0;
            records[1][30] = if bc == 6 { 14 } else { 1 };
            records[1][31] = 0;
            let src = stream(&t, widths, per, &records);
            let mut guarded = [0xa5; 64];
            let err = decode(bc, &src, &mut guarded[16..48], &t).unwrap_err();
            assert_eq!(err.0, if bc == 6 { "BC6H mode out of range" } else { "unused BC7 control code" });
            assert!(guarded[..16].iter().all(|&b| b == 0xa5), "BC{bc}: leading guard");
            assert!(guarded[48..].iter().all(|&b| b == 0xa5), "BC{bc}: trailing guard");
        }
    }

    /// Exercise independent decoders concurrently and with unaligned input
    /// and output, spanning the history ring's 255/256/257 boundaries.
    #[test]
    fn unaligned_concurrent_decoders_at_history_boundaries() {
        let t = Tables::builtin().unwrap();
        let mut rng = Rng(0x41e2_8812_6149_ff0d);
        for (bc, widths, per) in LAYOUTS {
            for blocks in [1, 255, 256, 257] {
                let (src, _) = random_stream(&t, widths, per, blocks, bc == 7, bc == 6, &mut rng);
                let block_bytes = if bc == 1 || bc == 4 { 8 } else { 16 };
                let mut expected = vec![0; blocks * block_bytes];
                decode(bc, &src, &mut expected, &t).unwrap();
                std::thread::scope(|scope| {
                    for offset in 0..8 {
                        let (src, expected, t) = (&src, &expected, &t);
                        scope.spawn(move || {
                            let mut input = vec![0; offset + src.len() + 1];
                            input[offset..offset + src.len()].copy_from_slice(src);
                            let mut out = vec![0xa5; offset + expected.len() + 8];
                            decode(bc, &input[offset..offset + src.len()],
                                &mut out[offset..offset + expected.len()], t).unwrap();
                            assert_eq!(&out[offset..offset + expected.len()], expected);
                            assert!(out[..offset].iter().all(|&b| b == 0xa5));
                            assert!(out[offset + expected.len()..].iter().all(|&b| b == 0xa5));
                        });
                    }
                });
            }
        }
    }

    /// Scalar against AVX2 lanes on synthetic streams (no game data):
    /// `cargo test --release -p larp-formats bcpack_avx2_speedup -- --ignored --nocapture`.
    #[test]
    #[ignore = "benchmark"]
    fn bcpack_avx2_speedup() {
        if !std::is_x86_feature_detected!("avx2") {
            eprintln!("AVX2 unavailable: BCPack benchmark skipped");
            return;
        }
        let mut rng = Rng(0x1234_5678_9abc_def1);
        let shipped = Tables::builtin().unwrap();
        let uniform = Tables::parse(&tables()).unwrap();
        let (mut all_scalar, mut all_avx2) = (0.0, 0.0);
        for (name, t) in [("shipped", &shipped), ("uniform", &uniform)] {
            for (bc, widths, per) in LAYOUTS {
                let blocks = 1 << 14;
                let src = if name == "uniform" {
                    {
                        let mut records = random_records(widths, per, blocks, bc == 7);
                        if bc == 6 { for r in &mut records { r[30] %= 14; } }
                        stream(t, widths, per, &records)
                    }
                } else {
                    random_stream(t, widths, per, blocks, bc == 7, bc == 6, &mut rng).0
                };
                let mut out = vec![0u8; blocks * widths.len() * per];
                let runs = 40;
                let mut time = |f: &mut dyn FnMut(&mut [u8])| {
                    let mut best = f64::MAX;
                    for _ in 0..runs {
                        let started = std::time::Instant::now();
                        f(std::hint::black_box(&mut out));
                        best = best.min(started.elapsed().as_secs_f64());
                    }
                    best
                };
                let scalar = time(&mut |o| {
                    let mut next = std::hint::black_box(&src).iter().copied();
                    lanes(t, widths, per, blocks, |_| next.next(), o).unwrap();
                });
                let fast = time(&mut |o| {
                    avx2::lanes(t, widths, per, blocks, std::hint::black_box(&src), o).unwrap()
                });
                #[cfg(feature = "zig-texture")]
                {
                    let zig = time(&mut |o| {
                        assert!(zig_lanes(t, widths, per, blocks, std::hint::black_box(&src), o));
                    });
                    println!("BC{bc} {name}: Zig scalar {:.1} ns/block, Zig AVX2 {:.1} ns/block",
                        zig * 1e9 / blocks as f64, fast * 1e9 / blocks as f64);
                }
                // Separate end-to-end timing: includes record allocation and BC
                // reconstruction. This is synthetic input, not a game/FPS test.
                let block_bytes = if bc == 1 || bc == 4 { 8 } else { 16 };
                let mut bc_out = vec![0u8; blocks * block_bytes];
                // Warm up first; retain all samples instead of cherry-picking
                // the fastest one. Nearest-rank p95 and min/max expose noise.
                for _ in 0..5 {
                    decode(bc, std::hint::black_box(&src), std::hint::black_box(&mut bc_out), t).unwrap();
                }
                let mut samples = Vec::with_capacity(runs);
                for _ in 0..runs {
                    let started = std::time::Instant::now();
                    decode(bc, std::hint::black_box(&src), std::hint::black_box(&mut bc_out), t).unwrap();
                    samples.push(started.elapsed().as_secs_f64());
                }
                samples.sort_by(f64::total_cmp);
                let median = (samples[runs / 2 - 1] + samples[runs / 2]) / 2.0;
                let p95 = samples[(runs * 95).div_ceil(100) - 1];
                let ns = |t: f64| t * 1e9 / blocks as f64;
                println!("BC{bc} {name}: full decode n={runs} median {:.1} p95 {:.1} min {:.1} max {:.1} ns/block; median {:.3} GB/s BC output, {:.3} GB/s compressed input (decimal)",
                    ns(median), ns(p95), ns(samples[0]), ns(samples[runs - 1]),
                    bc_out.len() as f64 / median / 1e9,
                    src.len() as f64 / median / 1e9);
                all_scalar += scalar;
                all_avx2 += fast;
                println!(
                    "BC{bc} {name}: {blocks} blocks, {} input bytes; lanes scalar {:.1} ns/block, AVX2 {:.1} ns/block, {:.2}x",
                    src.len(),
                    scalar * 1e9 / blocks as f64,
                    fast * 1e9 / blocks as f64,
                    scalar / fast
                );
            }
        }
        println!("all layouts: {:.2}x", all_scalar / all_avx2);
    }

    /// The window table of one model at `bits` window bits, in the shape the
    /// AVX2 lanes read it: the bucket of a window's first slot, the top bit
    /// set when another bucket starts inside that window.
    fn window_table(start: &[u32; BUCKETS + 1], bits: u32) -> Vec<u8> {
        let last = (1u32 << bits) - 1;
        let mut table = vec![0u8; (1usize << 16) >> bits];
        for (window, entry) in table.iter_mut().enumerate() {
            let first = (window as u32) << bits;
            let idx = start[1..].iter().filter(|&&s| s <= first).count();
            *entry = idx as u8 | if start[idx + 1] <= first + last { 0x80 } else { 0 };
        }
        table
    }

    /// The same for every model, as `Tables::models` holds it for the lanes.
    fn window_tables(t: &Tables, bits: u32) -> Vec<Vec<u8>> {
        (0..MODELS).map(|m| window_table(&t.start[m], bits)).collect()
    }

    /// How often a slot sends the lanes walking and how far they walk, over
    /// every slot of every model rather than a sample of them: the share of
    /// slots in a window that says "walk", the steps when they do, the most.
    fn window_walk(t: &Tables, bits: u32) -> (f64, f64, usize) {
        let tables = window_tables(t, bits);
        let (mut walk, mut steps, mut max) = (0u64, 0u64, 0usize);
        for m in 0..MODELS {
            for slot in 0..1u32 << 16 {
                let entry = tables[m][(slot >> bits) as usize];
                if entry & 0x80 == 0 {
                    continue;
                }
                walk += 1;
                let (mut b, mut n) = (usize::from(entry & 0x7f), 0usize);
                while t.start[m][b + 1] <= slot {
                    b += 1;
                    n += 1;
                }
                steps += n as u64;
                max = max.max(n);
            }
        }
        (walk as f64 / (MODELS as f64 * 65536.0), steps as f64 / walk.max(1) as f64, max)
    }

    /// What one bucket search costs, in the shapes the lanes could read it
    /// in, over the slots a stream has: uniform in 0..65536 (an rANS state's
    /// low half, and what `sample` draws) on models gathered as a texture's
    /// are. The window is the one knob the search has: a wider one is a bigger
    /// table and a shorter walk, until there is no table at all.
    /// `cargo test --release -p larp-formats bcpack_bucket_window_probe -- --ignored --nocapture`
    #[test]
    #[ignore = "benchmark"]
    fn bcpack_bucket_window_probe() {
        const N: usize = 1 << 20;
        let t = Tables::builtin().unwrap();
        let mut rng = Rng(0x9e37_79b9_7f4a_7c15);
        let (mut slots, mut models) = (Vec::with_capacity(N), Vec::with_capacity(N));
        for _ in 0..N {
            slots.push(rng.below(1 << 16) as u32);
            models.push(if rng.below(10) < 8 { 96 + rng.below(3) as u8 } else { rng.below(MODELS as u64) as u8 });
        }
        let wide: Vec<(u32, Vec<Vec<u8>>)> = [8u32, 6, 4].into_iter().map(|b| (b, window_tables(&t, b))).collect();
        let mut sum = 0u64;
        let mut time = |label: String, f: &mut dyn FnMut() -> u64| {
            // All samples kept: the median is what the table reports, the
            // fastest and slowest show how much the run itself moves.
            let mut samples = [0f64; 9];
            let mut got = 0u64;
            for sample in &mut samples {
                let started = std::time::Instant::now();
                got = f();
                *sample = started.elapsed().as_secs_f64() * 1e9 / N as f64;
            }
            samples.sort_by(f64::total_cmp);
            println!("BCPACK probe {label}: median {:.2} ns/symbol, min {:.2}, max {:.2}", samples[4], samples[0], samples[8]);
            sum += got;
        };
        // As the Rust scalar lanes do it: a 256-slot window and a walk that is
        // entered whatever the window says.
        time("256-slot window, 32 KB, walk always entered (rust)".into(), &mut || {
            let (mut s, slots) = (0u64, std::hint::black_box(&slots));
            for (i, &slot) in slots.iter().enumerate() {
                let (slot, m) = (std::hint::black_box(slot), std::hint::black_box(usize::from(models[i])));
                let mut b = usize::from(t.bucket[m][(slot >> 8) as usize]);
                while t.start[m][b + 1] <= slot {
                    b += 1;
                }
                s += b as u64;
            }
            s
        });
        for (bits, tables) in &wide {
            let windows = 1usize << (16 - bits);
            let kb = MODELS * windows / 1024;
            // As the AVX2 lanes do it: the window says whether a walk is
            // needed at all, and the walk is skipped when it does not.
            time(format!("{windows}-slot window, {kb} KB, walk when flagged"), &mut || {
                let (mut s, slots) = (0u64, std::hint::black_box(&slots));
                for (i, &slot) in slots.iter().enumerate() {
                    let (slot, m) = (std::hint::black_box(slot), std::hint::black_box(usize::from(models[i])));
                    let entry = tables[m][(slot >> bits) as usize];
                    let mut b = usize::from(entry & 0x7f);
                    if entry & 0x80 != 0 {
                        while t.start[m][b + 1] <= slot {
                            b += 1;
                        }
                    }
                    s += b as u64;
                }
                s
            });
            // The same table with the window's flag ignored: the walk is
            // entered always, and ends without a step unless the window said
            // otherwise. One unpredictable branch fewer, the loop always once.
            time(format!("{windows}-slot window, {kb} KB, walk always entered"), &mut || {
                let (mut s, slots) = (0u64, std::hint::black_box(&slots));
                for (i, &slot) in slots.iter().enumerate() {
                    let (slot, m) = (std::hint::black_box(slot), std::hint::black_box(usize::from(models[i])));
                    let mut b = usize::from(tables[m][(slot >> bits) as usize] & 0x7f);
                    while t.start[m][b + 1] <= slot {
                        b += 1;
                    }
                    s += b as u64;
                }
                s
            });
        }
        time("no window (count the starts at or below the slot)".into(), &mut || {
            let (mut s, slots) = (0u64, std::hint::black_box(&slots));
            for (i, &slot) in slots.iter().enumerate() {
                let (slot, m) = (std::hint::black_box(slot), std::hint::black_box(usize::from(models[i])));
                s += t.start[m][1..BUCKETS].iter().filter(|&&x| x <= slot).count() as u64;
            }
            s
        });
        for (bits, _) in &wide {
            let (share, mean, max) = window_walk(&t, *bits);
            println!(
                "BCPACK probe {bits}-bit window: {} windows per model, {} KB over the table, {:.2}% of slots walk, {:.2} steps when they do, {} at most",
                1usize << (16 - bits),
                MODELS * (1usize << (16 - bits)) / 1024,
                share * 100.0,
                mean,
                max
            );
        }
        println!("BCPACK probe checksum {sum}");
    }

    /// The reconstruction `decode` runs once the lanes are done, on its own:
    /// the same dispatch, the records already filled.
    fn reconstruct(bc: u8, t: &Tables, records: &[u8], dst: &mut [u8], stride: usize) -> Result<(), Error> {
        let block = if bc == 1 || bc == 4 { 8 } else { 16 };
        let records = records.chunks_exact(stride);
        let out = dst.chunks_exact_mut(block);
        match bc {
            1 => plain(records, out, &t.bc1, &BC1, |s| bc1_residual(t, s), bc1_pack),
            3 => plain(records, out, &t.bc3, &BC3, |s| bc3_residual(t, s), bc3_pack),
            4 => plain(records, out, &t.bc4, &BC4, |s| bc4_residual(t, s), bc4_pack),
            5 => plain(records, out, &t.bc5, &BC5, |s| bc5_residual(t, s), bc5_pack),
            6 => bc6(records, out, &t.bc6),
            _ => bc7(records, out, t),
        }
    }

    /// Where the time of a decode goes, stage by stage, on corpora whose
    /// models are spread (the uniform tables) and gathered (a texture whose
    /// blocks repeat), at 16384 blocks and at the size of a streamed surface:
    /// 4096x4096 of BC7, 3840x2160 of BC1. The record scratch `decode`
    /// allocates is `blocks * stride`, so the big sizes show what it costs at
    /// the scale a mip has. Synthetic streams, no game data: ns/block, not
    /// FPS and not a streaming rate.
    /// `cargo test --release -p larp-formats --features zig-texture bcpack_stage_split -- --ignored --nocapture`
    #[test]
    #[ignore = "benchmark"]
    fn bcpack_stage_split() {
        let mut rng = Rng(0x1234_5678_9abc_def1);
        let shipped = Tables::builtin().unwrap();
        let uniform = Tables::parse(&tables()).unwrap();
        let layouts: [(u8, &[u8], usize); 2] = [
            (1, &[7, 7, 4, 5, 4, 4, 5, 4, 7, 7, 7, 7], 1),
            (7, &[3, 3, 7, 7, 7, 7, 7, 6, 6, 4, 5, 7, 7, 7, 7, 4], 2),
        ];
        for (bc, widths, per) in layouts {
            let stride = widths.len() * per;
            let block = if bc == 1 || bc == 4 { 8 } else { 16 };
            let full = if bc == 7 { 4096 * 4096 / 16 } else { 3840 * 2160 / 16 };
            for (what, blocks, runs) in [("16K", 1 << 14, 20usize), ("full", full, 3)] {
                for (name, t, hot) in [("uniform", &uniform, false), ("shipped", &shipped, false), ("hot", &shipped, true)] {
                    // A Vec of records per block is the uniform corpus's own
                    // shape; at a million blocks it costs more than the decode.
                    if name == "uniform" && what == "full" {
                        continue;
                    }
                    let src = if name == "uniform" {
                        stream(t, widths, per, &random_records(widths, per, blocks, bc == 7))
                    } else {
                        stream_models(t, widths, per, blocks, bc == 7, false, &mut rng, hot).0
                    };
                    let (mut records, mut dst) = (vec![0u8; blocks * stride], vec![0u8; blocks * block]);
                    let time = |runs: usize, f: &mut dyn FnMut()| -> f64 {
                        let mut samples = vec![0f64; runs];
                        for sample in &mut samples {
                            let started = std::time::Instant::now();
                            f();
                            *sample = started.elapsed().as_secs_f64() * 1e9 / blocks as f64;
                        }
                        samples.sort_by(f64::total_cmp);
                        samples[runs / 2]
                    };
                    let lanes = time(runs, &mut || {
                        if avx2::on() {
                            avx2::lanes(t, std::hint::black_box(widths), per, blocks, &src, &mut records).unwrap();
                        } else {
                            let mut next = src.iter().copied();
                            lanes(t, widths, per, blocks, |_| next.next(), &mut records).unwrap();
                        }
                    });
                    let rust_recon = time(runs, &mut || {
                        reconstruct(bc, t, std::hint::black_box(&records), &mut dst, stride).unwrap()
                    });
                    #[cfg(feature = "zig-texture")]
                    let zig_recon = time(runs, &mut || {
                        let ok = match bc {
                            1 | 3 | 4 | 5 => zig_plain(bc, &records, &mut dst, t),
                            6 => zig_bc6(&records, &mut dst, t),
                            _ => zig_bc7(&records, &mut dst, t),
                        };
                        assert!(ok, "the Zig reconstruction refused the records");
                    });
                    #[cfg(not(feature = "zig-texture"))]
                    let zig_recon = f64::MAX;
                    let (recon, who) = if zig_recon < rust_recon { (zig_recon, "zig") } else { (rust_recon, "rust") };
                    let total = time(runs, &mut || decode(bc, std::hint::black_box(&src), &mut dst, t).unwrap());
                    let mib = |n: usize| n as f64 / (1024.0 * 1024.0);
                    println!(
                        "BCPACK stage BC{bc} {name}/{what}: lanes {lanes:.1} ns/block ({:.2} ns/symbol), recon {recon:.1} ns/block ({:.2} ns/symbol, {who}, rust {rust_recon:.1}), decode {total:.1} ns/block; {stride} symbols/block, records {:.1} MiB, src {:.1} MiB, dst {:.1} MiB",
                        lanes / stride as f64,
                        recon / stride as f64,
                        mib(records.len()),
                        mib(src.len()),
                        mib(dst.len()),
                    );
                }
            }
        }
    }
}
