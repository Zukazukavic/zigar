//! Exercise the same public API with either the Rust or experimental Zig copier.
use larp_formats::texture::{Desc, Dimension, Layout, Swizzle};

#[test]
fn tiled_rows_match_element_offsets_for_many_layouts() {
    for swizzle in [Swizzle::LINEAR, Swizzle::SW_256B_S, Swizzle::SW_256B_D,
        Swizzle::SW_4KB_S, Swizzle::SW_4KB_D, Swizzle::SW_64KB_S, Swizzle::SW_64KB_D] {
        for dimension in [Dimension::Tex1d, Dimension::Tex2d, Dimension::Tex3d] {
            for width in [1, 3, 17, 65, 255, 256, 257] {
                for element_bytes in [1, 2, 4, 8, 16] {
                    for block in [1, 4] {
                    let desc = Desc { dimension, width, height: if dimension == Dimension::Tex1d { 1 } else { 13 }, depth: 3, mips: 3,
                        element_bytes, block, samples: 1, swizzle };
                    let Ok(layout) = Layout::new(&desc) else { continue };
                    if !layout.addressable() { continue; }
                    for mip in 0..desc.mips {
                        let m = &layout.mips[mip as usize];
                        let n = element_bytes as usize;
                        let row_pitch = m.width as usize * n + 7;
                        let depth_pitch = row_pitch * m.height as usize + 11;
                        let depth = m.depth as usize;
                        let linear_size = (depth - 1) * depth_pitch + (m.height as usize - 1) * row_pitch + m.width as usize * n;
                        let mut linear = vec![0x5a; linear_size];
                        for (i, b) in linear.iter_mut().enumerate() { *b = (i.wrapping_mul(37) ^ (i >> 3)) as u8; }
                        let slice = if dimension == Dimension::Tex3d { 0 } else { 1 };
                        let mut tiled = vec![0xcc; layout.size as usize];
                        layout.tile(&mut tiled, mip, slice, &linear, row_pitch, depth_pitch).unwrap();
                        let mut reference = vec![0xcc; tiled.len()];
                        for z in 0..depth {
                            for y in 0..m.height {
                                for x in 0..m.width {
                                    let z_coord = if dimension == Dimension::Tex3d { z as u32 } else { slice };
                                    let to = layout.offset(mip, x, y, z_coord).unwrap() as usize;
                                    let from = z * depth_pitch + y as usize * row_pitch + x as usize * n;
                                    reference[to..to+n].copy_from_slice(&linear[from..from+n]);
                                }
                            }
                        }
                        assert_eq!(tiled, reference, "{desc:?}, mip {mip}");
                        let mut recovered = vec![0xaa; linear_size];
                        layout.detile(&tiled, mip, slice, &mut recovered, row_pitch, depth_pitch).unwrap();
                        for z in 0..depth {
                            for y in 0..m.height as usize {
                                let start = z * depth_pitch + y * row_pitch;
                                let end = start + m.width as usize * n;
                                assert_eq!(&linear[start..end], &recovered[start..end], "{desc:?}, mip {mip}");
                            }
                        }
                    }
                    }
                }
            }
        }
    }
}

#[test]
fn rejects_short_buffers_and_invalid_subresources_without_writes() {
    use larp_formats::texture::Error;
    let desc = Desc { dimension: Dimension::Tex2d, width: 17, height: 13, depth: 2,
        mips: 1, element_bytes: 4, block: 1, samples: 1, swizzle: Swizzle::SW_4KB_S };
    let layout = Layout::new(&desc).unwrap();
    let input = vec![42; 17 * 13 * 4];
    let mut tiled = vec![0xaa; layout.size as usize];
    assert_eq!(layout.tile(&mut tiled, 0, 0, &input, 67, 17 * 13 * 4), Err(Error::TooSmall));
    assert!(tiled.iter().all(|&b| b == 0xaa));
    assert_eq!(layout.tile(&mut tiled, 1, 0, &input, 68, 17 * 13 * 4), Err(Error::Invalid));
    assert_eq!(layout.tile(&mut tiled, 0, 2, &input, 68, 17 * 13 * 4), Err(Error::Invalid));
    assert!(tiled.iter().all(|&b| b == 0xaa));
}
