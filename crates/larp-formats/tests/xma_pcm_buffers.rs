//! Reading and decoding XMA frames with buffers the caller keeps
//! ([`xma::read_frame_into`], [`xma::read_frame_across_into`]) instead of
//! buffers each frame owns: the same bits and the same samples, and nothing
//! allocated per frame.
//!
//! The stream is synthetic — the repository's own test frame, laid out in
//! packets as a title's input buffer holds it. It is not sampled game audio
//! and there is no external PCM oracle here, so this says nothing about
//! whether the decoded sound is right; it says that a kept buffer reads and
//! decodes a frame exactly as a fresh one does, and counts what the two ways
//! ask of the allocator.

use larp_formats::xma::{self, Decoder, FRAME_SAMPLES, PACKET_BYTES};
use std::alloc::{GlobalAlloc, Layout, System};
use std::hint::black_box;
use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
use std::time::Instant;

static TRACK: AtomicBool = AtomicBool::new(false);
static ALLOCS: AtomicUsize = AtomicUsize::new(0);
static BYTES: AtomicUsize = AtomicUsize::new(0);

/// Counts what is asked of the allocator while `TRACK` is set. An integration
/// test is its own process, and the benchmark below is the only test that
/// sets `TRACK`, so its counts are that loop's, not the application's.
struct Counting;

// SAFETY: forwards every call to `System` unchanged; the counters are atomic.
unsafe impl GlobalAlloc for Counting {
    unsafe fn alloc(&self, layout: Layout) -> *mut u8 {
        if TRACK.load(Ordering::Relaxed) {
            ALLOCS.fetch_add(1, Ordering::Relaxed);
            BYTES.fetch_add(layout.size(), Ordering::Relaxed);
        }
        unsafe { System.alloc(layout) }
    }

    unsafe fn dealloc(&self, ptr: *mut u8, layout: Layout) {
        unsafe { System.dealloc(ptr, layout) }
    }

    unsafe fn realloc(&self, ptr: *mut u8, layout: Layout, new_size: usize) -> *mut u8 {
        if TRACK.load(Ordering::Relaxed) {
            ALLOCS.fetch_add(1, Ordering::Relaxed);
            BYTES.fetch_add(new_size, Ordering::Relaxed);
        }
        unsafe { System.realloc(ptr, layout, new_size) }
    }
}

#[global_allocator]
static ALLOCATOR: Counting = Counting;

/// The repository's synthetic stereo frame, from its length field on, its own
/// length field rewritten when it is laid out in a stream.
const FRAME: [u8; 69] = [
    0x04, 0x51, 0x00, 0x01, 0xe2, 0x02, 0x00, 0x00, 0xff, 0xff, 0xfe, 0x7f, 0xff, 0xff, 0x41, 0x50,
    0x54, 0x15, 0x05, 0x41, 0x50, 0x54, 0x15, 0x05, 0x41, 0x50, 0x54, 0x15, 0x05, 0x41, 0x50, 0x54,
    0x15, 0x05, 0x12, 0x49, 0x24, 0x92, 0x49, 0x24, 0xab, 0x41, 0x50, 0x54, 0x15, 0x05, 0x41, 0x50,
    0x54, 0x15, 0x05, 0x41, 0x50, 0x54, 0x15, 0x05, 0x41, 0x50, 0x54, 0x15, 0x05, 0x12, 0x49, 0x24,
    0x92, 0x49, 0x24, 0xab, 0x00,
];
const BITS: usize = 552;
const CHANNELS: usize = 2;
const PACKETS: usize = 4;

fn bit(data: &[u8], at: usize) -> u32 {
    (data[at / 8] >> (7 - at % 8) & 1) as u32
}

fn put_bit(data: &mut [u8], at: usize, value: u32) {
    let keep = !(0x80 >> (at % 8));
    data[at / 8] = (data[at / 8] & keep) | ((value as u8) << (7 - at % 8));
}

/// `packets` packets, one frame in each after its header, the rest of every
/// payload ones (padding), each header counting one frame starting at bit 0 of
/// the payload with no other stream's packets after it.
fn stream(packets: usize, frame: &[u8], bits: usize) -> Vec<u8> {
    let mut data = vec![0xffu8; packets * PACKET_BYTES];
    // Headers first: a packet's own bits begin after it, and a header written
    // later would fall in the packet before it.
    for p in 0..packets {
        data[p * PACKET_BYTES..p * PACKET_BYTES + 4].copy_from_slice(&(1u32 << 26).to_be_bytes());
    }
    for p in 0..packets {
        let at = p * PACKET_BYTES * 8 + 32;
        for i in 0..bits {
            let value = if i < 15 { (bits >> (14 - i)) as u32 & 1 } else { bit(frame, i) };
            put_bit(&mut data, at + i, value);
        }
    }
    data
}

/// The frames of `data` walked as a voice walks them: each frame read at its
/// place, decoded, its samples appended. `kept` is one buffer for every
/// frame's bits and one for its samples, as the voice has them now; the other
/// way gives each frame buffers of its own, as it did before.
///
/// Per frame: its bits, and whether it decoded. A place with no frame ends the
/// walk and is counted as no frame at all.
fn decode_all(data: &[u8], kept: bool) -> (Vec<i16>, Vec<(usize, bool)>) {
    let mut decoder = Decoder::new(CHANNELS, 48_000);
    let (mut pcm, mut frames) = (Vec::new(), Vec::new());
    let (mut frame, mut scratch) = (Vec::new(), Vec::new());
    let mut at = Some(32 + xma::packet(data, 0).map_or(0, |p| p.first_frame_bit as usize));
    while let Some(start) = at {
        if kept {
            let Some(span) = xma::read_frame_into(data, start, &mut frame) else { break };
            scratch.clear();
            let ok = decoder.decode(&frame[..span.len], span.bits, &mut scratch).is_ok();
            pcm.extend(&scratch);
            frames.push((span.bits, ok));
            at = span.next;
        } else {
            let Some(one) = xma::read_frame(data, start) else { break };
            let mut out = Vec::with_capacity(FRAME_SAMPLES * CHANNELS);
            let ok = decoder.decode(&one.data, one.bits, &mut out).is_ok();
            pcm.extend(&out);
            frames.push((one.bits, ok));
            at = one.next;
        }
    }
    (pcm, frames)
}

/// Frames read and decoded through kept buffers are the frames read and
/// decoded through fresh ones, bit for bit and sample for sample: a whole
/// stream of them, a stream whose frames say a shorter length than they hold,
/// a one-packet stream, and a frame cut to 80 bits.
#[test]
fn kept_buffers_read_and_decode_the_same_frames() {
    let mut some = 0;
    let cases = [(PACKETS, &FRAME[..], BITS), (PACKETS, &FRAME[..], 400), (1, &FRAME[..], BITS), (1, &FRAME[..10], 80)];
    for (packets, frame, bits) in cases {
        let data = stream(packets, frame, bits);
        let (kept, kept_frames) = decode_all(&data, true);
        let (fresh, fresh_frames) = decode_all(&data, false);
        assert_eq!(kept_frames, fresh_frames, "{packets} packets, {bits} bits: frames");
        assert_eq!(kept, fresh, "{packets} packets, {bits} bits: samples");
        assert_eq!(kept.len(), kept_frames.len() * FRAME_SAMPLES * CHANNELS);
        some += kept_frames.len();
    }
    assert!(some >= 4, "only {some} frames decoded");
    assert!(kept_frames_ok(), "the synthetic frame decodes without an error");
}

/// Of the frames the test above walked, at least one decoded cleanly: else it
/// would compare two paths that both gave up.
fn kept_frames_ok() -> bool {
    let data = stream(PACKETS, &FRAME, BITS);
    let (pcm, frames) = decode_all(&data, true);
    frames.iter().any(|&(_, ok)| ok) && pcm.iter().any(|&s| s != 0)
}

/// A kept buffer emptied for the frame holds that frame and nothing else: its
/// length is the frame's bytes, its capacity what an earlier, longer frame
/// needed, and what came before it in it is out of reach.
#[test]
fn a_kept_buffer_holds_nothing_of_the_frame_before() {
    let data = stream(PACKETS, &FRAME, BITS);
    let mut frame = vec![0xa5u8; 4096];
    let span = xma::read_frame_into(&data, 32, &mut frame).expect("a frame at bit 32");
    assert_eq!((span.bits, span.len, span.start), (BITS, BITS.div_ceil(8), 32));
    assert_eq!(span.next, Some(PACKET_BYTES * 8 + 32), "on to the second packet");
    assert_eq!(frame.len(), span.len, "the buffer is the frame alone");
    assert_eq!(&frame[..8], &data[4..12], "the frame as the buffer holds it, not the junk");
    assert!(frame.capacity() >= 4096, "the buffer gave its capacity back");
    let (pcm, frames) = decode_all(&data, true);
    assert_eq!(frames.len(), PACKETS, "one frame per packet");
    assert_eq!(pcm.len(), PACKETS * FRAME_SAMPLES * CHANNELS);
}

/// Where a frame is not read — across a seam that does not lead to it, at a
/// place with no frame — the kept and the fresh ways agree on that too.
#[test]
fn both_ways_refuse_the_same_frames_across_a_seam() {
    let data = stream(PACKETS, &FRAME, BITS);
    for (start, seam) in [(32, 1), (32, 3), (8_192, 1), (PACKET_BYTES * 8 + 32, 2), (60_000, 3)] {
        let mut kept = vec![0xa5u8; 512];
        let fresh = xma::read_frame_across(&data, start, seam);
        let into = xma::read_frame_across_into(&data, start, seam, &mut kept);
        assert_eq!(
            fresh.as_ref().map(|f| (f.bits, f.start, f.next)).err(),
            into.as_ref().map(|s| (s.bits, s.start, s.next)).err(),
            "bit {start}, seam {seam}: refused differently"
        );
        match (fresh, into) {
            (Ok(f), Ok(s)) => {
                assert_eq!(
                    (s.bits, s.len, s.start, s.next),
                    (f.bits, f.data.len(), f.start, f.next),
                    "bit {start}"
                );
                assert_eq!(&kept[..s.len], &f.data[..], "bit {start}, seam {seam}: bits");
            }
            _ => {}
        }
    }
}

/// Run separately, and what the CI step reads:
/// `cargo test --release -p larp-formats --features zig-texture --test
/// xma_pcm_buffers pcm_frames_allocate -- --ignored --nocapture`
///
/// Synthetic, one thread, one frame repeated: a measure of the decoder's frame
/// path, not of a game and not of a frame rate. `kept=true` is the way the
/// voice reads frames now, `kept=false` the way it did when every frame owned
/// its buffers.
#[test]
#[ignore = "synthetic microbenchmark"]
fn pcm_frames_allocate() {
    const FRAMES: usize = 2_000;
    const SAMPLES: usize = 9;
    let data = stream(PACKETS, &FRAME, BITS);
    for kept in [true, false] {
        let mut decoder = Decoder::new(CHANNELS, 48_000);
        let (mut frame, mut pcm) = (Vec::new(), Vec::new());
        for start in (0..PACKETS).map(|p| p * PACKET_BYTES * 8 + 32) {
            // Warm up the kept buffers, as a voice does in its first frames.
            let span = xma::read_frame_into(&data, start, &mut frame).unwrap();
            pcm.clear();
            decoder.decode(&frame[..span.len], span.bits, &mut pcm).unwrap();
        }
        let mut times = [0f64; SAMPLES];
        let mut counts = [0usize; SAMPLES];
        let mut bytes = [0usize; SAMPLES];
        for sample in 0..SAMPLES {
            ALLOCS.store(0, Ordering::Relaxed);
            BYTES.store(0, Ordering::Relaxed);
            TRACK.store(true, Ordering::SeqCst);
            let start = Instant::now();
            for _ in 0..FRAMES {
                for packet in 0..PACKETS {
                    let at = black_box(packet * PACKET_BYTES * 8 + 32);
                    if kept {
                        let span = xma::read_frame_into(&data, at, &mut frame).unwrap();
                        pcm.clear();
                        decoder.decode(&frame[..span.len], span.bits, &mut pcm).unwrap();
                        black_box(&pcm);
                    } else {
                        let one = xma::read_frame(&data, at).unwrap();
                        let mut out = Vec::with_capacity(FRAME_SAMPLES * CHANNELS);
                        decoder.decode(&one.data, one.bits, &mut out).unwrap();
                        black_box(&out);
                    }
                }
            }
            times[sample] = start.elapsed().as_secs_f64() * 1e9 / (FRAMES * PACKETS) as f64;
            TRACK.store(false, Ordering::SeqCst);
            counts[sample] = ALLOCS.load(Ordering::Relaxed);
            bytes[sample] = BYTES.load(Ordering::Relaxed);
        }
        times.sort_by(f64::total_cmp);
        let per_frame = FRAMES * PACKETS * SAMPLES;
        println!(
            "XMA frame path kept={kept}: {} frames, ns/frame median {:.1} p95 {:.1} min {:.1}; \
             allocations per frame {:.2}, bytes per frame {:.0}",
            per_frame,
            times[SAMPLES / 2],
            times[SAMPLES - 1],
            times[0],
            counts.iter().sum::<usize>() as f64 / per_frame as f64,
            bytes.iter().sum::<usize>() as f64 / per_frame as f64,
        );
    }
}
