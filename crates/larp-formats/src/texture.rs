//! Texture layouts of the console GPU (RDNA2, GFX10.3): a texture's size and
//! alignment, where each mip and array slice starts, the address of each
//! element, and copies between tiled memory and linear rows.
//!
//! Units: an element is a texel, or a 4x4 block of a block-compressed
//! format. Mips of one array slice (or one depth slab of a thick 3D texture)
//! are stored together, smallest first: the mip tail (the small mips sharing
//! one block) at offset 0, mip 0 last.
//!
//! The algorithm follows AMD's address library (addrlib), as shipped in Mesa
//! under `src/amd/addrlib`: block dimensions, mip placement and mip tails
//! from `gfx10addrlib.cpp` and `addrlib2.cpp`
//! (`ComputeSurfaceInfoMacroTiled`, `ComputeThinBlockDimension`,
//! `GetMipTailDim`, `GetMaxNumMipsInTail`, `HwlComputeSurfaceInfoLinear`,
//! `ComputeSurfaceAddrFromCoordMacroTiled`), and the 256-byte micro tile
//! patterns in `MICRO` from `gfx10SwizzlePattern.h` (the RB+ tables, as on
//! RDNA2). addrlib carries this notice:
//!
//! Copyright (C) 2007-2026 Advanced Micro Devices, Inc. All rights reserved.
//! SPDX-License-Identifier: MIT
//!
//! Permission is hereby granted, free of charge, to any person obtaining a
//! copy of this software and associated documentation files (the
//! "Software"), to deal in the Software without restriction, including
//! without limitation the rights to use, copy, modify, merge, publish,
//! distribute, sublicense, and/or sell copies of the Software, and to permit
//! persons to whom the Software is furnished to do so, subject to the
//! following conditions: the above copyright notice and this permission
//! notice shall be included in all copies or substantial portions of the
//! Software. THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND,
//! EXPRESS OR IMPLIED.

/// A swizzle mode, by its hardware number (addrlib's `ADDR_SW_*` order).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub struct Swizzle(pub u32);

impl Swizzle {
    pub const LINEAR: Swizzle = Swizzle(0);
    pub const SW_256B_S: Swizzle = Swizzle(1);
    pub const SW_256B_D: Swizzle = Swizzle(2);
    pub const SW_4KB_S: Swizzle = Swizzle(5);
    pub const SW_4KB_D: Swizzle = Swizzle(6);
    pub const SW_64KB_S: Swizzle = Swizzle(9);
    pub const SW_64KB_D: Swizzle = Swizzle(10);
    pub const SW_64KB_S_T: Swizzle = Swizzle(17);
    pub const SW_64KB_D_T: Swizzle = Swizzle(18);
    pub const SW_4KB_S_X: Swizzle = Swizzle(21);
    pub const SW_4KB_D_X: Swizzle = Swizzle(22);
    pub const SW_4KB_R_X: Swizzle = Swizzle(23);
    pub const SW_64KB_Z_X: Swizzle = Swizzle(24);
    pub const SW_64KB_S_X: Swizzle = Swizzle(25);
    pub const SW_64KB_D_X: Swizzle = Swizzle(26);
    pub const SW_64KB_R_X: Swizzle = Swizzle(27);

    /// log2 of the block size in bytes (0 for linear); `None` for modes
    /// GFX10 does not have.
    pub fn block_log2(self) -> Option<u32> {
        Some(match self.0 {
            0 => 0,
            1 | 2 => 8,
            5 | 6 | 21..=23 => 12,
            9 | 10 | 17 | 18 | 24..=27 => 16,
            _ => return None,
        })
    }

    #[cfg(any(test, not(feature = "zig-texture")))]
    fn standard(self) -> bool {
        matches!(self.0, 1 | 5 | 9 | 17 | 21 | 25)
    }

    fn display(self) -> bool {
        matches!(self.0, 2 | 6 | 10 | 18 | 22 | 26)
    }

    #[cfg(any(test, not(feature = "zig-texture")))]
    fn z_order(self) -> bool {
        self.0 == 24
    }

    /// Pipe and bank XOR modes (`_T`, `_X`): their addresses depend on the
    /// GPU's pipe configuration.
    pub fn xor(self) -> bool {
        self.0 >= 16
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Dimension {
    Tex1d,
    Tex2d,
    Tex3d,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Error {
    /// The description makes no texture (zero size, bad element size, a
    /// mode this dimension cannot use, too many mips).
    Invalid,
    /// A valid layout whose addressing is not implemented here.
    Unsupported,
    /// A buffer is smaller than the layout or the rows need.
    TooSmall,
}

/// One plane of a texture.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Desc {
    pub dimension: Dimension,
    /// In texels.
    pub width: u32,
    pub height: u32,
    /// Depth of a 3D texture, else the array size.
    pub depth: u32,
    pub mips: u32,
    /// 1, 2, 4, 8 or 16.
    pub element_bytes: u32,
    /// Texels per element side: 1, or 4 for block compression.
    pub block: u32,
    pub samples: u32,
    pub swizzle: Swizzle,
}

/// Elements along one side of mip `mip`, as data and copies see it: texels
/// halve rounding down (to at least 1), then round up to whole elements.
#[cfg(any(test, not(feature = "zig-texture")))]
fn dim(texels: u32, mip: u32, block: u32) -> u32 {
    (texels >> mip).max(1).div_ceil(block)
}

/// Elements along one side of mip `mip` for placement (padding, tail,
/// offsets): addrlib halves mip 0's elements rounding up, which can be one
/// more than [`dim`] for odd sizes.
#[cfg(any(test, not(feature = "zig-texture")))]
fn padded_dim(texels: u32, mip: u32, block: u32) -> u32 {
    texels.max(1).div_ceil(block).div_ceil(1 << mip)
}

/// Where one mip lives inside a slice.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Mip {
    /// Size in elements (depth 1 unless the texture is 3D).
    pub width: u32,
    pub height: u32,
    pub depth: u32,
    /// Padded size in elements: whole blocks, or the tail's share of one.
    pub pitch: u32,
    pub rows: u32,
    pub depth_pitch: u32,
    /// Byte offset of its first block in the slice (0 in the tail).
    pub offset: u64,
    /// In the mip tail: byte offset inside the tail block and the element
    /// position the mip starts at.
    pub tail: Option<Tail>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Tail {
    pub offset: u32,
    pub x: u32,
    pub y: u32,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Layout {
    pub desc: Desc,
    /// Block dimensions in elements (linear: the pitch alignment, 1, 1).
    pub block: [u32; 3],
    /// 3D blocks span `block[2]` depth slices (GFX10 3D `S` and `D` modes).
    pub thick: bool,
    /// Array slices, depth slabs of `block[2]` slices (thick), or depth
    /// slices (thin and linear 3D).
    pub slices: u32,
    /// Bytes of one slice: its whole mip chain.
    pub slice_size: u64,
    pub size: u64,
    pub alignment: u64,
    /// The first mip in the tail; `mips.len()` without one.
    pub first_tail_mip: u32,
    pub mips: Vec<Mip>,
    /// Byte offsets inside a block of each element coordinate bit, per
    /// axis; empty for linear and unsupported modes.
    pattern: [Vec<u32>; 3],
}

/// Micro tile (256 bytes) patterns by log2 of the element size: for each
/// address bit, the element coordinate bit it takes (`x0`, `y1`, `z0`...),
/// `--` for the bits inside an element. Thin `S`, thin `D`, thick `S`
/// (also the `D` 3D modes). From addrlib's `GFX10_SW_256_S_RBPLUS`,
/// `GFX10_SW_256_D_RBPLUS` and `GFX10_SW_4K_S3_RBPLUS` patterns; the larger
/// blocks add bits Y, X (thin) or Y, X, Z (thick) in turn.
const MICRO: [[&[u8; 16]; 5]; 3] = [
    [
        b"x0x1x2x3y0y1y2y3",
        b"--x0x1x2y0y1y2x3",
        b"----x0x1y0y1y2x2",
        b"------x0y0y1x1x2",
        b"--------y0y1x0x1",
    ],
    [
        b"x0x1x2y1y0y2x3y3",
        b"--x0x1x2y0y1y2x3",
        b"----x0x1y0y1x2y2",
        b"------x0y0x1x2y1",
        b"--------x0y0x1y1",
    ],
    [
        b"x0x1z0y0z1y1x2z2",
        b"--x0z0y0z1y1x1z2",
        b"----x0y0z0y1x1z1",
        b"------x0z0y0x1z1",
        b"--------z0y0x0z1",
    ],
];

/// For each axis, the address bit each coordinate bit lands on.
fn pattern(kind: usize, element_log2: u32, block_log2: u32) -> [Vec<u32>; 3] {
    #[cfg(feature = "zig-texture")]
    if let Some(axes) = zig_pattern(kind, element_log2, block_log2) {
        return axes;
    }
    pattern_rust(kind, element_log2, block_log2)
}

fn pattern_rust(kind: usize, element_log2: u32, block_log2: u32) -> [Vec<u32>; 3] {
    let mut axes: [Vec<u32>; 3] = Default::default();
    let micro = MICRO[kind][element_log2 as usize];
    for bit in 0..8u32 {
        let (axis, index) = (micro[2 * bit as usize], micro[2 * bit as usize + 1]);
        let axis = match axis {
            b'x' => 0,
            b'y' => 1,
            b'z' => 2,
            _ => continue,
        };
        let index = usize::from(index - b'0');
        let to = &mut axes[axis];
        if to.len() <= index {
            to.resize(index + 1, 0);
        }
        to[index] = bit;
    }
    let order: &[usize] = if kind == 2 { &[1, 0, 2] } else { &[1, 0] };
    for (bit, axis) in (8..block_log2).zip(order.iter().cycle()) {
        axes[*axis].push(bit);
    }
    axes
}

/// Byte offsets inside a block for coordinates 0..2^bits of one axis.
fn spread(bits: &[u32]) -> Vec<u32> {
    #[cfg(feature = "zig-texture")]
    if bits.len() <= 16 {
        let mut table = vec![0u32; 1usize << bits.len()];
        // The slices are valid for their lengths and have separate allocations.
        if unsafe { larp_zig_spread(bits.as_ptr(), bits.len(), table.as_mut_ptr(), table.len()) } != 0 {
            return table;
        }
    }
    (0..1u32 << bits.len())
        .map(|c| {
            bits.iter()
                .enumerate()
                .map(|(i, &to)| ((c >> i) & 1) << to)
                .sum()
        })
        .collect()
}

const MAX_MIPS: u32 = 16;

/// The largest width, height and depth (or array size) accepted, in texels.
/// GFX10's image descriptors hold at most 16384 texels per side, so no
/// texture the GPU can use is refused. The bound also keeps every size
/// computed below within `u64` (and its `u32` steps), which unchecked
/// values from a title would otherwise overflow.
#[cfg(any(test, not(feature = "zig-texture")))]
const MAX_EXTENT: u32 = 1 << 14;

/// 256-byte micro tile dimensions by log2 element size, 2D and 3D.
#[cfg(any(test, not(feature = "zig-texture")))]
const BLOCK_256_2D: [[u32; 2]; 5] = [[16, 16], [16, 8], [8, 8], [8, 4], [4, 4]];
#[cfg(any(test, not(feature = "zig-texture")))]
const BLOCK_256_3D: [[u32; 3]; 5] = [[8, 4, 8], [4, 4, 8], [4, 4, 4], [4, 2, 4], [2, 2, 4]];
#[cfg(any(test, not(feature = "zig-texture")))]
const BLOCK_1K_3D: [[u32; 3]; 5] = [[16, 8, 8], [8, 8, 8], [8, 8, 4], [8, 4, 4], [4, 4, 4]];

impl Layout {
    pub fn new(desc: &Desc) -> Result<Layout, Error> {
        #[cfg(feature = "zig-texture")]
        { zig_layout(*desc).ok_or(Error::Invalid) }
        #[cfg(not(feature = "zig-texture"))]
        { Self::new_rust(desc) }
    }

    #[cfg(any(test, not(feature = "zig-texture")))]
    fn new_rust(desc: &Desc) -> Result<Layout, Error> {
        let d = *desc;
        let block_log2 = d.swizzle.block_log2().ok_or(Error::Invalid)?;
        let valid = (1..=MAX_EXTENT).contains(&d.width)
            && (1..=MAX_EXTENT).contains(&d.height)
            && (1..=MAX_EXTENT).contains(&d.depth)
            && (1..=MAX_MIPS).contains(&d.mips)
            && d.element_bytes.is_power_of_two()
            && d.element_bytes <= 16
            && matches!(d.block, 1 | 4)
            && d.samples.is_power_of_two()
            && d.samples <= 8
            && (d.samples == 1 || (d.dimension == Dimension::Tex2d && d.mips == 1))
            && (d.dimension != Dimension::Tex1d || d.height == 1)
            && (d.dimension != Dimension::Tex3d
                || matches!(d.swizzle.0, 0 | 5 | 9 | 17 | 21 | 24..=27));
        if !valid {
            return Err(Error::Invalid);
        }
        if block_log2 == 0 {
            Ok(Layout::linear(d))
        } else {
            Ok(Layout::tiled(d, block_log2))
        }
    }

    /// `HwlComputeSurfaceInfoLinear`: rows aligned to 256 bytes, mips packed
    /// smallest first, a 3D texture's depth slices each hold the chain.
    #[cfg(any(test, not(feature = "zig-texture")))]
    fn linear(d: Desc) -> Layout {
        let bpe = u64::from(d.element_bytes);
        let align = 256 / d.element_bytes;
        let three_d = d.dimension == Dimension::Tex3d;
        let mut mips = vec![];
        let mut offset = 0;
        for i in (0..d.mips).rev() {
            let h = padded_dim(d.height, i, d.block);
            let pitch = padded_dim(d.width, i, d.block).next_multiple_of(align);
            mips.push(Mip {
                width: dim(d.width, i, d.block),
                height: dim(d.height, i, d.block),
                depth: if three_d { dim(d.depth, i, 1) } else { 1 },
                pitch,
                rows: h,
                depth_pitch: if three_d { d.depth } else { 1 },
                offset,
                tail: None,
            });
            offset += u64::from(pitch) * u64::from(h) * bpe;
        }
        mips.reverse();
        Layout {
            desc: d,
            block: [align, 1, 1],
            thick: false,
            slices: d.depth,
            slice_size: offset,
            size: offset * u64::from(d.depth),
            alignment: 256,
            first_tail_mip: d.mips,
            mips,
            pattern: Default::default(),
        }
    }

    #[cfg(any(test, not(feature = "zig-texture")))]
    fn tiled(d: Desc, block_log2: u32) -> Layout {
        let element_log2 = d.element_bytes.trailing_zeros();
        let bpe = u64::from(d.element_bytes);
        let block_bytes = 1u64 << block_log2;
        let thick = d.dimension == Dimension::Tex3d && (d.swizzle.standard() || d.swizzle.display());
        let block = if thick {
            // ComputeThickBlockDimension
            let amp = (block_log2 - 10) / 3;
            let rest = (block_log2 - 10) % 3;
            let b = BLOCK_1K_3D[element_log2 as usize];
            [b[0] << amp, b[1] << (amp + rest / 2), b[2] << (amp + u32::from(rest != 0))]
        } else {
            // ComputeThinBlockDimension
            let samples_log2 = d.samples.trailing_zeros();
            let elements_log2 = block_log2 - element_log2 - samples_log2;
            let wide = samples_log2 & 1 == 0 || block_log2 & 1 != 0;
            let w = (elements_log2 + u32::from(wide)) / 2;
            [1 << w, 1 << (elements_log2 - w), 1]
        };
        let slices = d.depth.next_multiple_of(block[2]);
        let three_d = d.dimension == Dimension::Tex3d;
        // Mip depths placed by a thick layout (thin ones store depth as
        // slices).
        let mip_depth = |i: u32| if thick { padded_dim(d.depth, i, 1) } else { 1 };
        let depth_of = |i: u32| if three_d { dim(d.depth, i, 1) } else { 1 };
        let (width, height) = (|i| dim(d.width, i, d.block), |i| dim(d.height, i, d.block));
        let padded = |i| (padded_dim(d.width, i, d.block), padded_dim(d.height, i, d.block));
        let mut mips = Vec::with_capacity(d.mips as usize);
        let mut first_tail_mip = d.mips;
        let mut slice_size = 0u64;
        if d.mips == 1 {
            mips.push(Mip {
                width: width(0),
                height: height(0),
                depth: depth_of(0),
                pitch: width(0).next_multiple_of(block[0]),
                rows: height(0).next_multiple_of(block[1]),
                depth_pitch: if three_d { slices } else { 1 },
                offset: 0,
                tail: None,
            });
            slice_size = u64::from(mips[0].pitch)
                * u64::from(mips[0].rows)
                * bpe
                * u64::from(d.samples);
        } else {
            // GetMipTailDim: the largest mip the tail takes.
            let mut tail_max = block;
            if thick {
                match block_log2 % 3 {
                    0 => tail_max[1] >>= 1,
                    1 => tail_max[0] >>= 1,
                    _ => tail_max[2] >>= 1,
                }
            } else {
                tail_max[0] >>= 1;
            }
            // GetMaxNumMipsInTail; 256-byte blocks have no tail
            // (`ComputeSurfaceInfoMicroTiled`).
            let effective = if thick {
                block_log2 - (block_log2 - 8) / 3
            } else {
                block_log2
            };
            let max_in_tail = match effective {
                8 => 0,
                9..=11 => 1 + (1 << (effective - 9)),
                _ => effective - 4,
            };
            // dsMipmapHtileFix: 8- and 16-bit depth enter the tail as 32-bit.
            let mut fixed = tail_max;
            if d.swizzle.z_order() && element_log2 <= 1 {
                let b = BLOCK_256_2D[element_log2 as usize];
                fixed[0] /= b[0] / BLOCK_256_2D[2][0];
                fixed[1] /= b[1] / BLOCK_256_2D[2][1];
            }
            let mut sizes = vec![];
            for i in 0..d.mips {
                let (w, h) = padded(i);
                if w <= fixed[0] && h <= fixed[1] && d.mips - i <= max_in_tail {
                    first_tail_mip = i;
                    slice_size += block_bytes / u64::from(block[2]);
                    break;
                }
                let pitch = w.next_multiple_of(block[0]);
                let rows = h.next_multiple_of(block[1]);
                let depth = mip_depth(i).next_multiple_of(block[2]);
                let one = u64::from(pitch) * u64::from(rows) * bpe;
                slice_size += one;
                sizes.push(one * u64::from(block[2]));
                mips.push(Mip {
                    width: width(i),
                    height: height(i),
                    depth: depth_of(i),
                    pitch,
                    rows,
                    depth_pitch: if three_d { depth } else { 1 },
                    offset: 0,
                    tail: None,
                });
            }
            // Standard mips from the smallest up, after the tail block.
            let mut offset = if first_tail_mip < d.mips {
                block_bytes
            } else {
                0
            };
            for i in (0..first_tail_mip as usize).rev() {
                mips[i].offset = offset;
                offset += sizes[i];
            }
            let micro = if thick {
                let b = BLOCK_256_3D[element_log2 as usize];
                [b[0], b[1]]
            } else {
                BLOCK_256_2D[element_log2 as usize]
            };
            let (mut pitch, mut rows) = (tail_max[0], tail_max[1]);
            for i in first_tail_mip..d.mips {
                let m = max_in_tail - 1 - (i - first_tail_mip);
                let offset = if m > 6 { 16 << m } else { m << 8 };
                // Address bits 8.. of the offset, odd ones x, even ones y.
                let bits = |from: u32| (0..6).map(|b| ((offset >> (from + 2 * b)) & 1) << b).sum();
                let (mut x, mut y): (u32, u32) = (bits(9), bits(8));
                if block_log2 & 1 != 0 {
                    std::mem::swap(&mut x, &mut y);
                    if element_log2 & 1 != 0 {
                        y = (y << 1) | (x & 1);
                        x >>= 1;
                    }
                }
                mips.push(Mip {
                    width: width(i),
                    height: height(i),
                    depth: depth_of(i),
                    pitch,
                    rows,
                    depth_pitch: if thick {
                        mip_depth(i).next_multiple_of(BLOCK_256_3D[element_log2 as usize][2])
                    } else {
                        1
                    },
                    offset: 0,
                    tail: Some(Tail {
                        offset,
                        x: x * micro[0],
                        y: y * micro[1],
                    }),
                });
                pitch = (pitch >> 1).max(micro[0]);
                rows = (rows >> 1).max(micro[1]);
            }
        }
        // Thick layouts store each depth slab's chain together.
        let slab = if thick { u64::from(block[2]) } else { 1 };
        let slice_size = slice_size * slab;
        let slices = slices / block[2];
        let addressable = !d.swizzle.xor() && d.samples == 1;
        let pattern = if addressable {
            let kind = if thick {
                2
            } else {
                usize::from(d.swizzle.display())
            };
            pattern(kind, element_log2, block_log2).map(|bits| spread(&bits))
        } else {
            Default::default()
        };
        Layout {
            desc: d,
            block,
            thick,
            slices,
            slice_size,
            size: slice_size * u64::from(slices),
            alignment: block_bytes,
            first_tail_mip,
            mips,
            pattern,
        }
    }

    /// Whether [`Layout::offset`] and the copies work for this layout:
    /// linear and the modes without pipe or bank XOR, single-sampled.
    ///
    /// shortcut: no addressing for the XOR modes (`_X`, `_T`) and MSAA;
    /// they need the GPU's pipe and bank configuration (Series X and S
    /// differ). Titles use them for render targets and depth, which the
    /// host renders; add them when a title copies into or out of one.
    pub fn addressable(&self) -> bool {
        self.desc.swizzle == Swizzle::LINEAR || !self.pattern[0].is_empty()
    }

    /// The slice and the depth inside it for `z` (an array slice or a 3D
    /// depth slice).
    fn split(&self, z: u32) -> (u32, u32) {
        if self.thick {
            (z / self.block[2], z % self.block[2])
        } else {
            (z, 0)
        }
    }

    /// Byte offset of element (`x`, `y`) of mip `mip` in array slice or
    /// depth slice `z`. Coordinates must lie inside the mip.
    pub fn offset(&self, mip: u32, x: u32, y: u32, z: u32) -> Result<u64, Error> {
        let m = self.mips.get(mip as usize).ok_or(Error::Invalid)?;
        let depth = if self.desc.dimension == Dimension::Tex3d {
            m.depth
        } else {
            self.slices
        };
        let inside = x < m.width && y < m.height && z < depth;
        if !inside || !self.addressable() {
            return Err(if inside {
                Error::Unsupported
            } else {
                Error::Invalid
            });
        }
        #[cfg(feature = "zig-texture")]
        if let Some(offset) = zig_offset(self, m, x, y, z, depth) {
            return Ok(offset);
        }
        let (slice, z) = self.split(z);
        let base = u64::from(slice) * self.slice_size + m.offset;
        if self.desc.swizzle == Swizzle::LINEAR {
            let row = u64::from(y) * u64::from(m.pitch) + u64::from(x);
            return Ok(base + row * u64::from(self.desc.element_bytes));
        }
        Ok(base + self.row(m, y, z) + self.column(m, x))
    }

    /// The part of an address that depends on the row (and depth in a
    /// thick block).
    fn row(&self, m: &Mip, y: u32, z: u32) -> u64 {
        let [bw, bh, _] = self.block;
        let log2 = self.alignment.trailing_zeros();
        // In the tail the pattern of the shifted position gives the mip's
        // offset inside the tail block.
        let y = y + m.tail.map_or(0, |t| t.y);
        let blocks = u64::from(y / bh) * u64::from(m.pitch / bw);
        (blocks << log2) + u64::from(self.pattern[1][(y % bh) as usize] | self.pattern[2][z as usize])
    }

    /// The part of an address that depends on the column.
    fn column(&self, m: &Mip, x: u32) -> u64 {
        let bw = self.block[0];
        let x = x + m.tail.map_or(0, |t| t.x);
        (u64::from(x / bw) << self.alignment.trailing_zeros())
            + u64::from(self.pattern[0][(x % bw) as usize])
    }

    /// Depth slices a subresource of mip `mip` covers: the mip's depth for
    /// 3D textures, else 1 (one array slice).
    pub fn subresource_depth(&self, mip: u32) -> u32 {
        self.mips.get(mip as usize).map_or(0, |m| m.depth)
    }

    /// The bytes from the texture's start that mip `first` and the smaller
    /// ones take: the smaller a mip, the nearer the start it lies, so a
    /// title that streams textures has memory for the smaller mips only and
    /// another texture right behind them. All of the layout where slices
    /// follow each other (each holds its whole chain).
    pub fn bytes_from(&self, first: u32) -> u64 {
        // No mip footprints are needed in these common cases. In particular,
        // do not construct and copy a C-layout array merely to return size.
        if first == 0 || self.slices != 1 || self.thick
            || self.desc.dimension == Dimension::Tex3d || self.desc.samples != 1
            || first >= self.desc.mips
        {
            return self.size;
        }
        #[cfg(feature = "zig-texture")]
        if let Some(bytes) = zig_bytes_from(self, first) { return bytes; }
        self.bytes_from_rust(first)
    }

    fn bytes_from_rust(&self, first: u32) -> u64 {
        let whole = first == 0
            || self.slices != 1
            || self.thick
            || self.desc.dimension == Dimension::Tex3d
            || self.desc.samples != 1
            || first >= self.desc.mips;
        if whole {
            return self.size;
        }
        self.mips[first as usize..]
            .iter()
            .map(|m| match m.tail {
                Some(_) => self.alignment,
                None => m.offset + u64::from(m.pitch) * u64::from(m.rows) * u64::from(self.desc.element_bytes),
            })
            .max()
            .unwrap_or(self.size)
            .min(self.size)
    }

    /// Copies one subresource out of tiled memory (the whole texture,
    /// [`Layout::size`] bytes, or the [`Layout::bytes_from`] of the mip)
    /// into linear rows: mip `mip` of array slice
    /// `slice` (3D: every depth slice of the mip, `slice` 0). Rows are
    /// `row_pitch` bytes apart, depth slices `depth_pitch`.
    pub fn detile(
        &self,
        tiled: &[u8],
        mip: u32,
        slice: u32,
        linear: &mut [u8],
        row_pitch: usize,
        depth_pitch: usize,
    ) -> Result<(), Error> {
        self.walk::<true>(tiled, linear, mip, slice, row_pitch, depth_pitch)
    }

    /// The reverse of [`Layout::detile`]: linear rows into tiled memory.
    pub fn tile(
        &self,
        tiled: &mut [u8],
        mip: u32,
        slice: u32,
        linear: &[u8],
        row_pitch: usize,
        depth_pitch: usize,
    ) -> Result<(), Error> {
        self.walk::<false>(linear, tiled, mip, slice, row_pitch, depth_pitch)
    }

    /// Copies contiguous runs in one direction between the two layouts.
    #[allow(clippy::too_many_arguments)]
    fn walk<const DETILE: bool>(
        &self,
        src: &[u8],
        dst: &mut [u8],
        mip: u32,
        slice: u32,
        row_pitch: usize,
        depth_pitch: usize,
    ) -> Result<(), Error> {
        let m = self.mips.get(mip as usize).ok_or(Error::Invalid)?;
        let depth = m.depth;
        let first = if self.desc.dimension == Dimension::Tex3d {
            if slice != 0 {
                return Err(Error::Invalid);
            }
            0
        } else {
            slice
        };
        if first >= self.slices {
            return Err(Error::Invalid);
        }
        if !self.addressable() {
            return Err(Error::Unsupported);
        }
        let n = self.desc.element_bytes as usize;
        let bytes = m.width as usize * n;
        let need = (depth as usize - 1)
            .checked_mul(depth_pitch)
            .zip((m.height as usize - 1).checked_mul(row_pitch))
            .and_then(|(depth_offset, row_offset)| depth_offset.checked_add(row_offset))
            .and_then(|offset| offset.checked_add(bytes))
            .ok_or(Error::TooSmall)?;
        let (tiled_len, linear_len) = if DETILE {
            (src.len(), dst.len())
        } else {
            (dst.len(), src.len())
        };
        if tiled_len < self.bytes_from(mip) as usize || linear_len < need || row_pitch < bytes {
            return Err(Error::TooSmall);
        }
        let linear = self.desc.swizzle == Swizzle::LINEAR;
        #[cfg(feature = "zig-texture")]
        let w = ZigWalk {
            width_bytes: bytes,
            height: m.height as usize,
            depth: depth as usize,
            first_slice: first as usize,
            row_pitch,
            depth_pitch,
            element_bytes: n,
            mip_pitch: m.pitch as usize,
            mip_offset: m.offset as usize,
            slice_size: self.slice_size as usize,
            block_width: self.block[0] as usize,
            block_height: self.block[1] as usize,
            block_depth: self.block[2] as usize,
            alignment: self.alignment as usize,
            tail_y: m.tail.map_or(0, |tail| tail.y) as usize,
            thick: usize::from(self.thick),
            linear: usize::from(linear),
        };
        #[cfg(feature = "zig-texture")]
        if !linear && m.width <= 256 {
            // SAFETY: source and destination are exclusive slices; all
            // patterns are valid slices. Zig plans into its own stack and
            // validates every address before writing.
            let copied = unsafe { larp_zig_walk_small(&w, m.width as usize,
                m.tail.map_or(0, |tail| tail.x) as usize, src.as_ptr(), src.len(),
                dst.as_mut_ptr(), dst.len(), self.pattern[0].as_ptr(), self.pattern[0].len(),
                self.pattern[1].as_ptr(), self.pattern[1].len(), self.pattern[2].as_ptr(),
                self.pattern[2].len(), DETILE) };
            if copied != 0 {
                #[cfg(test)]
                {
                    ZIG_WALK_CALLS.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
                    ZIG_SMALL_WALK_CALLS.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
                }
                return Ok(());
            }
        }
        // The row and depth contribute one common base to every column, so
        // the same contiguous runs repeat on every row, including mip tails.
        #[cfg(feature = "zig-texture")]
        let mut runs = if linear { Vec::new() } else { zig_plan_runs(self, m).unwrap_or_default() };
        #[cfg(not(feature = "zig-texture"))]
        let mut runs = Vec::new();
        if !linear && runs.is_empty() {
            let mut first_linear = 0;
            let mut first_tiled = self.column(m, 0) as usize;
            for x in 1..m.width {
                let offset = self.column(m, x) as usize;
                let at = x as usize * n;
                if offset != first_tiled + (at - first_linear) {
                    runs.push(CopyRun { tiled: first_tiled, linear: first_linear, len: at - first_linear });
                    first_tiled = offset;
                    first_linear = at;
                }
            }
            runs.push(CopyRun { tiled: first_tiled, linear: first_linear, len: bytes - first_linear });
        }
        #[cfg(feature = "zig-texture")]
        {
            // Rust owns the non-overlapping input, output, run list and patterns.
            // Zig validates all calculated ranges before touching the output.
            let copied = unsafe {
                larp_zig_walk(&w, src.as_ptr(), src.len(), dst.as_mut_ptr(), dst.len(),
                    runs.as_ptr(), runs.len(), self.pattern[1].as_ptr(), self.pattern[1].len(),
                    self.pattern[2].as_ptr(), self.pattern[2].len(), DETILE)
            };
            if copied != 0 {
                #[cfg(test)]
                ZIG_WALK_CALLS.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
                return Ok(());
            }
        }
        // A mip can end partway through the last run. Check the other runs
        // once so each row can copy them as fixed-size chunks.
        let (body, last) = runs.split_at(runs.len().saturating_sub(1));
        let chunk_size = body.first().map(|run| run.len).filter(|&size| {
            body.iter()
                .all(|run| run.len == size && run.tiled.is_multiple_of(size))
        });
        for z in 0..depth {
            let (s, inner) = self.split(first + z);
            let base = u64::from(s) * self.slice_size + m.offset;
            for y in 0..m.height {
                let linear_row = z as usize * depth_pitch + y as usize * row_pitch;
                if linear {
                    let tiled_row = base + u64::from(y) * u64::from(m.pitch) * n as u64;
                    copy_run::<DETILE>(src, dst, tiled_row as usize, linear_row, bytes);
                } else {
                    let tiled_row = (base + self.row(m, y, inner)) as usize;
                    match chunk_size {
                        Some(8) if tiled_row.is_multiple_of(8) => {
                            copy_runs::<8, DETILE>(src, dst, body, tiled_row, linear_row)
                        }
                        Some(16) if tiled_row.is_multiple_of(16) => {
                            copy_runs::<16, DETILE>(src, dst, body, tiled_row, linear_row)
                        }
                        Some(32) if tiled_row.is_multiple_of(32) => {
                            copy_runs::<32, DETILE>(src, dst, body, tiled_row, linear_row)
                        }
                        _ => copy_runs::<0, DETILE>(src, dst, body, tiled_row, linear_row),
                    }
                    copy_runs::<0, DETILE>(src, dst, last, tiled_row, linear_row);
                }
            }
        }
        Ok(())
    }
}

#[repr(C)]
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
struct CopyRun {
    tiled: usize,
    linear: usize,
    len: usize,
}

#[cfg(all(test, feature = "zig-texture"))]
static ZIG_WALK_CALLS: std::sync::atomic::AtomicUsize = std::sync::atomic::AtomicUsize::new(0);
#[cfg(all(test, feature = "zig-texture"))]
static ZIG_SMALL_WALK_CALLS: std::sync::atomic::AtomicUsize = std::sync::atomic::AtomicUsize::new(0);

#[cfg(feature = "zig-texture")]
#[repr(C)]
struct ZigWalk {
    width_bytes: usize,
    height: usize,
    depth: usize,
    first_slice: usize,
    row_pitch: usize,
    depth_pitch: usize,
    element_bytes: usize,
    mip_pitch: usize,
    mip_offset: usize,
    slice_size: usize,
    block_width: usize,
    block_height: usize,
    block_depth: usize,
    alignment: usize,
    tail_y: usize,
    thick: usize,
    linear: usize,
}

#[cfg(feature = "zig-texture")]
#[repr(C)]
struct ZigDesc {
    dimension: u32,
    width: u32,
    height: u32,
    depth: u32,
    mips: u32,
    element_bytes: u32,
    block: u32,
    samples: u32,
    swizzle: u32,
}

#[cfg(feature = "zig-texture")]
#[repr(C)]
struct ZigMip {
    width: u32,
    height: u32,
    depth: u32,
    pitch: u32,
    rows: u32,
    depth_pitch: u32,
    offset: u64,
    has_tail: u32,
    tail_offset: u32,
    tail_x: u32,
    tail_y: u32,
}

#[cfg(feature = "zig-texture")]
#[repr(C)]
struct ZigLayout {
    block: [u32; 3],
    thick: u32,
    slices: u32,
    first_tail_mip: u32,
    slice_size: u64,
    size: u64,
    alignment: u64,
    mips: [ZigMip; 16],
}

/// Convert the Zig layout into the existing public Rust representation.
/// The address patterns remain Rust-owned and use the shared Zig spread routine.
#[cfg(feature = "zig-texture")]
fn zig_layout(d: Desc) -> Option<Layout> {
    let input = ZigDesc {
        dimension: match d.dimension { Dimension::Tex1d => 0, Dimension::Tex2d => 1, Dimension::Tex3d => 2 },
        width: d.width, height: d.height, depth: d.depth, mips: d.mips,
        element_bytes: d.element_bytes, block: d.block, samples: d.samples, swizzle: d.swizzle.0,
    };
    let mut out = std::mem::MaybeUninit::<ZigLayout>::uninit();
    // Zig validates the description and initializes the whole output on success.
    if unsafe { larp_zig_texture_layout(&input, out.as_mut_ptr()) } == 0 { return None; }
    let out = unsafe { out.assume_init() };
    let mips = out.mips.into_iter().take(d.mips as usize).map(|m| Mip {
        width: m.width, height: m.height, depth: m.depth,
        pitch: m.pitch, rows: m.rows, depth_pitch: m.depth_pitch, offset: m.offset,
        tail: (m.has_tail != 0).then_some(Tail { offset: m.tail_offset, x: m.tail_x, y: m.tail_y }),
    }).collect();
    let thick = out.thick != 0;
    let block_log2 = d.swizzle.block_log2()?;
    let addressable = block_log2 != 0 && !d.swizzle.xor() && d.samples == 1;
    let pattern = if addressable {
        let kind = if thick { 2 } else { usize::from(d.swizzle.display()) };
        pattern(kind, d.element_bytes.trailing_zeros(), block_log2).map(|bits| spread(&bits))
    } else { Default::default() };
    Some(Layout { desc: d, block: out.block, thick, slices: out.slices,
        slice_size: out.slice_size, size: out.size, alignment: out.alignment,
        first_tail_mip: out.first_tail_mip, mips, pattern })
}

#[cfg(feature = "zig-texture")]
#[repr(C)]
#[derive(Clone, Copy, Default)]
struct ZigMipFootprint { offset: u64, pitch: u32, rows: u32, tail: u32 }

#[cfg(feature = "zig-texture")]
#[repr(C)]
struct ZigBytesFrom {
    first: u32, declared_mips: u32, slices: u32, thick: u32, dimension_3d: u32,
    samples: u32, element_bytes: u32, size: u64, alignment: u64,
}

#[cfg(feature = "zig-texture")]
fn zig_bytes_from(layout: &Layout, first: u32) -> Option<u64> {
    // A layout created by the library has at most MAX_MIPS; preserve the
    // Rust fallback for a caller that has mutated the public mip vector.
    if layout.mips.len() > MAX_MIPS as usize { return None; }
    let mut mips = [ZigMipFootprint::default(); MAX_MIPS as usize];
    for (dst, src) in mips.iter_mut().zip(&layout.mips) {
        *dst = ZigMipFootprint { offset: src.offset, pitch: src.pitch, rows: src.rows, tail: u32::from(src.tail.is_some()) };
    }
    let request = ZigBytesFrom {
        first, declared_mips: layout.desc.mips, slices: layout.slices, thick: u32::from(layout.thick),
        dimension_3d: u32::from(layout.desc.dimension == Dimension::Tex3d), samples: layout.desc.samples,
        element_bytes: layout.desc.element_bytes, size: layout.size, alignment: layout.alignment,
    };
    let mut output = 0u64;
    // The C-layout request and initialized footprint array outlive the call.
    (unsafe { larp_zig_texture_bytes_from(&request, mips.as_ptr(), layout.mips.len(), &mut output) } != 0).then_some(output)
}

#[cfg(feature = "zig-texture")]
fn zig_plan_runs(layout: &Layout, mip: &Mip) -> Option<Vec<CopyRun>> {
    let width = mip.width as usize;
    if width == 0 { return None; }
    // Zig initializes exactly the returned number of entries. Reserving
    // uninitialized capacity avoids zeroing up to width records when most
    // layouts use far fewer, especially at large texture widths.
    let mut runs: Vec<CopyRun> = Vec::with_capacity(width);
    let pattern = &layout.pattern[0];
    // SAFETY: allocation has room for width C-layout entries; Zig does not
    // read the output, retains no pointers, and writes each returned entry.
    let count = unsafe { larp_zig_texture_plan_runs(width, layout.desc.element_bytes as usize,
        layout.block[0] as usize, usize::try_from(layout.alignment).ok()?,
        mip.tail.map_or(0, |tail| tail.x) as usize,
        pattern.as_ptr(), pattern.len(), runs.as_mut_ptr(), width) };
    if count == 0 || count > width { return None; }
    // SAFETY: a successful Zig return guarantees entries 0..count were
    // initialized; count was checked against the allocated capacity.
    unsafe { runs.set_len(count); }
    Some(runs)
}

#[cfg(feature = "zig-texture")]
#[repr(C)]
struct ZigOffset {
    x: usize, y: usize, z: usize,
    width: usize, height: usize, depth: usize,
    pitch: usize, element_bytes: usize,
    block_width: usize, block_height: usize, block_depth: usize,
    alignment: usize, slice_size: usize, mip_offset: usize,
    tail_x: usize, tail_y: usize, thick: usize, linear: usize,
}

#[cfg(feature = "zig-texture")]
fn zig_offset(layout: &Layout, mip: &Mip, x: u32, y: u32, z: u32, depth: u32) -> Option<u64> {
    let input = ZigOffset {
        x: x as usize, y: y as usize, z: z as usize,
        width: mip.width as usize, height: mip.height as usize, depth: depth as usize,
        pitch: mip.pitch as usize, element_bytes: layout.desc.element_bytes as usize,
        block_width: layout.block[0] as usize, block_height: layout.block[1] as usize,
        block_depth: layout.block[2] as usize, alignment: usize::try_from(layout.alignment).ok()?,
        slice_size: usize::try_from(layout.slice_size).ok()?, mip_offset: usize::try_from(mip.offset).ok()?,
        tail_x: mip.tail.map_or(0, |tail| tail.x) as usize,
        tail_y: mip.tail.map_or(0, |tail| tail.y) as usize,
        thick: usize::from(layout.thick), linear: usize::from(layout.desc.swizzle == Swizzle::LINEAR),
    };
    let mut output = 0usize;
    let [px, py, pz] = &layout.pattern;
    // All pattern pointers and the output remain valid and disjoint for the call.
    let valid = unsafe { larp_zig_texture_offset(&input, px.as_ptr(), px.len(), py.as_ptr(), py.len(), pz.as_ptr(), pz.len(), &mut output) };
    (valid != 0).then_some(output as u64)
}

#[cfg(feature = "zig-texture")]
#[repr(C)]
struct ZigPattern { lengths: [u32; 3], bits: [[u32; 16]; 3] }

#[cfg(feature = "zig-texture")]
#[repr(C)]
struct ZigFormat { bytes: u32, block: u32, stencil: u32 }

#[cfg(feature = "zig-texture")]
fn zig_pattern(kind: usize, element_log2: u32, block_log2: u32) -> Option<[Vec<u32>; 3]> {
    let mut out = std::mem::MaybeUninit::<ZigPattern>::uninit();
    let kind = u32::try_from(kind).ok()?;
    // Zig validates inputs and initializes the complete C-layout result.
    if unsafe { larp_zig_texture_pattern(kind, element_log2, block_log2, out.as_mut_ptr()) } == 0 { return None; }
    let out = unsafe { out.assume_init() };
    Some(std::array::from_fn(|axis| out.bits[axis][..out.lengths[axis] as usize].to_vec()))
}

#[cfg(feature = "zig-texture")]
fn zig_format(dxgi: u32) -> Option<Format> {
    let mut out = std::mem::MaybeUninit::<ZigFormat>::uninit();
    if unsafe { larp_zig_texture_format(dxgi, out.as_mut_ptr()) } == 0 { return None; }
    let out = unsafe { out.assume_init() };
    Some(Format { bytes: out.bytes, block: out.block, stencil: out.stencil != 0 })
}

#[cfg(feature = "zig-texture")]
unsafe extern "C" {
    fn larp_zig_texture_bytes_from(input: *const ZigBytesFrom, mips: *const ZigMipFootprint, len: usize, output: *mut u64) -> u8;
    fn larp_zig_texture_plan_runs(width: usize, element_bytes: usize, block_width: usize, alignment: usize,
        tail_x: usize, pattern: *const u32, pattern_len: usize, runs: *mut CopyRun, runs_len: usize) -> usize;
    fn larp_zig_texture_offset(input: *const ZigOffset, px: *const u32, nx: usize, py: *const u32, ny: usize, pz: *const u32, nz: usize, output: *mut usize) -> u8;
    fn larp_zig_texture_pattern(kind: u32, element_log2: u32, block_log2: u32, out: *mut ZigPattern) -> u8;
    fn larp_zig_texture_format(dxgi: u32, out: *mut ZigFormat) -> u8;
    fn larp_zig_texture_layout(d: *const ZigDesc, out: *mut ZigLayout) -> u8;
    fn larp_zig_walk_small(w: *const ZigWalk, width: usize, tail_x: usize,
        src: *const u8, src_len: usize, dst: *mut u8, dst_len: usize,
        x: *const u32, x_len: usize, y: *const u32, y_len: usize,
        z: *const u32, z_len: usize, detile: bool) -> u8;
    fn larp_zig_walk(w: *const ZigWalk, src: *const u8, src_len: usize, dst: *mut u8, dst_len: usize, runs: *const CopyRun, runs_len: usize, y_pattern: *const u32, y_len: usize, z_pattern: *const u32, z_len: usize, detile: bool) -> u8;
    fn larp_zig_spread(bits: *const u32, bits_len: usize, output: *mut u32, output_len: usize) -> u8;
    fn larp_zig_copy_runs(src: *const u8, src_len: usize, dst: *mut u8, dst_len: usize, runs: *const CopyRun, run_count: usize, tiled_row: usize, linear_row: usize, detile: bool) -> u8;
}

fn copy_run<const DETILE: bool>(
    src: &[u8],
    dst: &mut [u8],
    tiled: usize,
    linear: usize,
    len: usize,
) {
    let (from, to) = if DETILE {
        (tiled, linear)
    } else {
        (linear, tiled)
    };
    dst[to..][..len].copy_from_slice(&src[from..][..len]);
}

/// A row of equal runs is contiguous in linear memory. Treat it as a
/// slice of arrays so only the tiled chunk needs a bounds check per copy.
/// Use the byte ranges for irregular runs and the last run of each row.
fn copy_runs<const N: usize, const DETILE: bool>(
    src: &[u8],
    dst: &mut [u8],
    runs: &[CopyRun],
    tiled_row: usize,
    linear_row: usize,
) {
    #[cfg(feature = "zig-texture")]
    {
        // Rust slices guarantee valid, non-overlapping source and destination;
        // CopyRun has the same C layout as Zig's Run. Zig validates ranges.
        let copied = unsafe {
            larp_zig_copy_runs(src.as_ptr(), src.len(), dst.as_mut_ptr(), dst.len(), runs.as_ptr(), runs.len(), tiled_row, linear_row, DETILE)
        };
        if copied != 0 { return; }
    }
    if N == 0 {
        for &CopyRun { tiled, linear, len } in runs {
            copy_run::<DETILE>(src, dst, tiled_row + tiled, linear_row + linear, len);
        }
    } else if DETILE {
        let tiled = src.as_chunks::<N>().0;
        let linear = dst[linear_row..][..runs.len() * N].as_chunks_mut::<N>().0;
        for (out, run) in linear.iter_mut().zip(runs) {
            *out = tiled[(tiled_row + run.tiled) / N];
        }
    } else {
        let tiled = dst.as_chunks_mut::<N>().0;
        let linear = src[linear_row..][..runs.len() * N].as_chunks::<N>().0;
        for (input, run) in linear.iter().zip(runs) {
            tiled[(tiled_row + run.tiled) / N] = *input;
        }
    }
}

/// What a DXGI format stores per element: bytes, texels per element side
/// (4 for block compression), and whether its stencil is a second plane
/// (the GPU keeps depth and stencil apart).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Format {
    pub bytes: u32,
    pub block: u32,
    pub stencil: bool,
}

/// By DXGI format number. `None` for 96-bit, 1-bit, packed 4:2:2 and video
/// formats.
///
/// shortcut: those formats have no layout here; add them when a title uses
/// one.
pub fn format(dxgi: u32) -> Option<Format> {
    #[cfg(feature = "zig-texture")]
    { zig_format(dxgi) }
    #[cfg(not(feature = "zig-texture"))]
    { format_rust(dxgi) }
}

#[cfg(any(test, not(feature = "zig-texture")))]
fn format_rust(dxgi: u32) -> Option<Format> {
    let (bytes, block, stencil) = match dxgi {
        1..=4 => (16, 1, false),
        9..=18 => (8, 1, false),
        19..=22 | 44..=47 => (4, 1, true),
        23..=43 | 67 | 87..=93 | 116 | 117 => (4, 1, false),
        48..=59 | 85 | 86 | 115 => (2, 1, false),
        118..=120 => (2, 1, true),
        60..=65 => (1, 1, false),
        70..=72 | 79..=81 => (8, 4, false),
        73..=78 | 82..=84 | 94..=99 => (16, 4, false),
        _ => return None,
    };
    Some(Format {
        bytes,
        block,
        stencil,
    })
}

/// A texture as the console allocates it: a D3D12-style description with
/// a swizzle mode.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct TextureDesc {
    pub dimension: Dimension,
    /// In texels.
    pub width: u32,
    pub height: u32,
    /// Depth of a 3D texture, else the array size.
    pub depth_or_array: u32,
    /// 0: the full chain.
    pub mips: u32,
    /// DXGI format number.
    pub format: u32,
    pub samples: u32,
    pub swizzle: Swizzle,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Plane {
    /// From the start of the texture.
    pub offset: u64,
    pub stencil: bool,
    pub layout: Layout,
}

/// Every data plane of a texture (depth, then stencil), placed one after
/// the other.
///
/// shortcut: no compression metadata planes (HTILE, CMASK, FMASK, DCC);
/// the console adds them to render targets and depth buffers unless the
/// description denies them, so those are smaller here than on the console.
/// The host GPU renders them, so nothing reads that memory; add the planes
/// if a title sizes a pool from console sizes and runs out.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Texture {
    pub planes: Vec<Plane>,
    pub size: u64,
    pub alignment: u64,
}

impl Texture {
    pub fn new(desc: &TextureDesc) -> Result<Texture, Error> {
        let f = format(desc.format).ok_or(Error::Invalid)?;
        let depth3d = if desc.dimension == Dimension::Tex3d {
            desc.depth_or_array
        } else {
            1
        };
        let mips = match desc.mips {
            0 => 32 - desc.width.max(desc.height).max(depth3d).max(1).leading_zeros(),
            n => n,
        };
        let plane = |bytes| Desc {
            dimension: desc.dimension,
            width: desc.width,
            height: desc.height,
            depth: desc.depth_or_array,
            mips,
            element_bytes: bytes,
            block: f.block,
            samples: desc.samples.max(1),
            swizzle: desc.swizzle,
        };
        let mut planes = vec![Plane {
            offset: 0,
            stencil: false,
            layout: Layout::new(&plane(f.bytes))?,
        }];
        if f.stencil {
            let layout = Layout::new(&plane(1))?;
            let offset = planes[0].layout.size.next_multiple_of(layout.alignment);
            planes.push(Plane {
                offset,
                stencil: true,
                layout,
            });
        }
        let last = &planes[planes.len() - 1];
        let size = last.offset + last.layout.size;
        let alignment = planes.iter().map(|p| p.layout.alignment).max().unwrap_or(1);
        Ok(Texture {
            planes,
            size,
            alignment,
        })
    }
}

#[cfg(test)]
mod zig_spread_tests {
    use super::{pattern, spread};

    #[test]
    fn tables_match_original_bit_scattering() {
        for kind in 0..3 {
            for element_log2 in 0..5 {
                for block_log2 in [8, 12, 16] {
                    for bits in pattern(kind, element_log2, block_log2) {
                        let expected: Vec<u32> = (0..1u32 << bits.len())
                            .map(|c| bits.iter().enumerate().map(|(i, &to)| ((c >> i) & 1) << to).sum())
                            .collect();
                        assert_eq!(spread(&bits), expected, "kind={kind}, element={element_log2}, block={block_log2}, bits={bits:?}");
                    }
                }
            }
        }
    }
}

#[cfg(all(test, feature = "zig-texture"))]
mod zig_walk_tests {
    use super::*;
    use std::sync::atomic::Ordering;

    #[test]
    fn traversal_executes_in_zig_for_linear_tiled_and_thick_3d() {
        for (dimension, swizzle) in [(Dimension::Tex2d, Swizzle::LINEAR),
            (Dimension::Tex2d, Swizzle::SW_64KB_D), (Dimension::Tex3d, Swizzle::SW_64KB_S)] {
            let d = Desc { dimension, width: 65, height: 13, depth: 3, mips: 4,
                element_bytes: 4, block: 1, samples: 1, swizzle };
            let layout = Layout::new(&d).unwrap();
            for mip in 0..d.mips {
                let m = &layout.mips[mip as usize];
                let row = m.width as usize * d.element_bytes as usize;
                let plane = row * m.height as usize;
                let input = vec![17; plane * m.depth as usize];
                let mut tiled = vec![0; layout.size as usize];
                let before = ZIG_WALK_CALLS.load(Ordering::Relaxed);
                layout.tile(&mut tiled, mip, 0, &input, row, plane).unwrap();
                assert_eq!(ZIG_WALK_CALLS.load(Ordering::Relaxed), before + 1, "{d:?} mip {mip}");
                let mut output = vec![0; input.len()];
                layout.detile(&tiled, mip, 0, &mut output, row, plane).unwrap();
                assert_eq!(ZIG_WALK_CALLS.load(Ordering::Relaxed), before + 2);
                assert_eq!(input, output);
            }
        }
    }
}

#[cfg(all(test, feature = "zig-texture"))]
mod zig_layout_tests {
    use super::*;

    #[test]
    fn zig_validation_matches_original_for_invalid_and_valid_descriptions() {
        let base = Desc { dimension: Dimension::Tex2d, width: 65, height: 33, depth: 3, mips: 6,
            element_bytes: 4, block: 1, samples: 1, swizzle: Swizzle::LINEAR };
        let mut cases = Vec::new();
        for v in [0, 1, 16384, 16385, u32::MAX] {
            cases.push(Desc { width: v, ..base });
            cases.push(Desc { height: v, ..base });
            cases.push(Desc { depth: v, ..base });
        }
        for v in [0, 1, 2, 15, 16, 17, 32, u32::MAX] { cases.push(Desc { mips: v, ..base }); }
        for v in [0, 1, 2, 3, 4, 8, 16, 32, u32::MAX] { cases.push(Desc { element_bytes: v, ..base }); }
        for v in [0, 1, 2, 4, 8, u32::MAX] { cases.push(Desc { block: v, ..base }); }
        for dimension in [Dimension::Tex1d, Dimension::Tex2d, Dimension::Tex3d] {
            for swizzle in 0..=33 {
                for samples in [0, 1, 2, 3, 4, 8, 16] {
                    for mips in [1, 2] {
                        cases.push(Desc { dimension, swizzle: Swizzle(swizzle), samples, mips,
                            height: if dimension == Dimension::Tex1d { 1 } else { base.height }, ..base });
                    }
                }
            }
        }
        for desc in cases {
            assert_eq!(Layout::new(&desc), Layout::new_rust(&desc), "{desc:?}");
        }
    }

    #[test]
    fn zig_layout_matches_original_for_many_valid_descriptions() {
        let mut count = 0;
        for dimension in [Dimension::Tex1d, Dimension::Tex2d, Dimension::Tex3d] {
            for swizzle in [0, 1, 2, 5, 6, 9, 10, 17, 18, 21, 22, 23, 24, 25, 26, 27] {
                for &(width, height, depth) in &[(1, 1, 1), (17, 13, 3), (257, 129, 7), (1024, 513, 16), (3, 2, 13), (16384, 1, 2)] {
                    for mips in [1, 3, 8, 16] {
                        for element_bytes in [1, 2, 4, 8, 16] {
                            for block in [1, 4] {
                                for samples in [1, 2, 4, 8] {
                                    let d = Desc { dimension, width, height: if dimension == Dimension::Tex1d { 1 } else { height }, depth, mips, element_bytes, block, samples, swizzle: Swizzle(swizzle) };
                                    if Layout::new(&d).is_err() { continue; }
                                    let log = d.swizzle.block_log2().unwrap();
                                    let expected = if log == 0 { Layout::linear(d) } else { Layout::tiled(d, log) };
                                    let actual = zig_layout(d).expect("Zig rejected valid Rust layout");
                                    assert_eq!(actual, expected, "{d:?}");
                                    count += 1;
                                }
                            }
                        }
                    }
                }
            }
        }
        assert!(count > 10000, "only {count} cases tested");
    }
}

#[cfg(all(test, feature = "zig-texture"))]
mod zig_texture_metadata_tests {
    use super::*;

    #[test]
    fn all_patterns_match_the_original() {
        for kind in 0..3 {
            for element in 0..5 {
                for block in 8..=16 {
                    assert_eq!(zig_pattern(kind, element, block).unwrap(), pattern_rust(kind, element, block),
                        "kind={kind} element={element} block={block}");
                }
            }
        }
        assert!(zig_pattern(3, 0, 8).is_none());
        assert!(zig_pattern(0, 5, 8).is_none());
    }

    #[test]
    fn resident_bytes_match_original_for_varied_layouts() {
        for dimension in [Dimension::Tex1d, Dimension::Tex2d, Dimension::Tex3d] {
            for swizzle in [Swizzle::LINEAR, Swizzle::SW_256B_S, Swizzle::SW_4KB_S, Swizzle::SW_64KB_D, Swizzle::SW_64KB_Z_X] {
                for depth in [1, 3] {
                    for width in [1, 65, 257] {
                        for bytes in [1, 4, 16] {
                            let d = Desc { dimension, width, height: if dimension == Dimension::Tex1d { 1 } else { 33 }, depth, mips: 6,
                                element_bytes: bytes, block: 1, samples: 1, swizzle };
                            let Ok(layout) = Layout::new(&d) else { continue };
                            for first in 0..=8 {
                                assert_eq!(zig_bytes_from(&layout, first), Some(layout.bytes_from_rust(first)), "{d:?} first={first}");
                                assert_eq!(layout.bytes_from(first), layout.bytes_from_rust(first), "fast path: {d:?} first={first}");
                            }
                        }
                    }
                }
            }
        }
    }

    /// Compares the new whole-layout shortcut against the previous Zig FFI
    /// path. Run explicitly in release mode; timings are not correctness tests.
    #[test]
    #[ignore = "benchmark"]
    fn resident_bytes_fast_path_benchmark() {
        use std::{hint::black_box, time::Instant};
        let desc = Desc { dimension: Dimension::Tex2d, width: 1024, height: 512, depth: 1,
            mips: 10, element_bytes: 4, block: 1, samples: 1, swizzle: Swizzle::SW_64KB_D };
        let layout = Layout::new(&desc).unwrap();
        let count = 1_000_000;
        for name in ["old Zig FFI", "fast path"] {
            let start = Instant::now();
            let mut result = 0u64;
            for _ in 0..count {
                let layout = black_box(&layout);
                let first = black_box(0);
                result ^= if name == "old Zig FFI" {
                    zig_bytes_from(layout, first).unwrap()
                } else { layout.bytes_from(first) };
            }
            black_box(result);
            println!("{name}: {:.2} ns/call", start.elapsed().as_nanos() as f64 / count as f64);
        }
    }

    #[test]
    #[ignore = "benchmark"]
    fn zig_small_texture_copy_benchmark() {
        use std::{hint::black_box, time::Instant};
        let desc = Desc { dimension: Dimension::Tex2d, width: 128, height: 128, depth: 1,
            mips: 1, element_bytes: 4, block: 1, samples: 1, swizzle: Swizzle::SW_64KB_D };
        let layout = Layout::new(&desc).unwrap();
        let tiled = vec![42u8; layout.size as usize];
        let mut linear = vec![0u8; 128 * 128 * 4];
        let count = 20_000;
        let start = Instant::now();
        for _ in 0..count {
            black_box(&layout).detile(black_box(&tiled), 0, 0, black_box(&mut linear), 512, 65536).unwrap();
        }
        black_box(linear);
        println!("128x128 detile: {:.1} ns/call", start.elapsed().as_nanos() as f64 / count as f64);
    }

    #[test]
    #[ignore = "benchmark"]
    fn zig_run_plan_allocation_benchmark() {
        use std::{hint::black_box, time::Instant};
        let desc = Desc { dimension: Dimension::Tex2d, width: 16384, height: 64, depth: 1,
            mips: 1, element_bytes: 4, block: 1, samples: 1, swizzle: Swizzle::SW_64KB_D };
        let layout = Layout::new(&desc).unwrap();
        let mip = &layout.mips[0];
        let width = mip.width as usize;
        let iterations = 10_000;
        for old in [true, false] {
            let start = Instant::now();
            for _ in 0..iterations {
                let layout = black_box(&layout);
                let mip = black_box(mip);
                let runs = if old {
                    let mut runs = vec![CopyRun { tiled: 0, linear: 0, len: 0 }; width];
                    let pattern = &layout.pattern[0];
                    let count = unsafe { larp_zig_texture_plan_runs(width, layout.desc.element_bytes as usize,
                        layout.block[0] as usize, layout.alignment as usize,
                        mip.tail.map_or(0, |tail| tail.x) as usize,
                        pattern.as_ptr(), pattern.len(), runs.as_mut_ptr(), runs.len()) };
                    runs.truncate(count);
                    runs
                } else { zig_plan_runs(layout, mip).unwrap() };
                black_box(runs);
            }
            println!("{}: {:.1} ns/call", if old { "zeroed" } else { "uninitialized" },
                start.elapsed().as_nanos() as f64 / iterations as f64);
        }
    }

    #[test]
    fn small_tiled_copy_uses_zig_stack_path() {
        let desc = Desc { dimension: Dimension::Tex2d, width: 256, height: 17, depth: 1,
            mips: 1, element_bytes: 4, block: 1, samples: 1, swizzle: Swizzle::SW_64KB_D };
        let layout = Layout::new(&desc).unwrap();
        let tiled = vec![42u8; layout.size as usize];
        let mut linear = vec![0u8; 256 * 17 * 4];
        let before = ZIG_SMALL_WALK_CALLS.load(std::sync::atomic::Ordering::Relaxed);
        layout.detile(&tiled, 0, 0, &mut linear, 1024, 1024 * 17).unwrap();
        assert!(ZIG_SMALL_WALK_CALLS.load(std::sync::atomic::Ordering::Relaxed) > before);
        assert!(linear.iter().all(|&v| v == 42));
    }

    #[test]
    fn run_plan_rejects_invalid_pattern_without_reading_output() {
        let desc = Desc { dimension: Dimension::Tex2d, width: 65, height: 33, depth: 1,
            mips: 1, element_bytes: 4, block: 1, samples: 1, swizzle: Swizzle::SW_64KB_D };
        let mut layout = Layout::new(&desc).unwrap();
        layout.pattern[0].clear();
        assert_eq!(zig_plan_runs(&layout, &layout.mips[0]), None);
    }

    #[test]
    fn run_plans_match_original_for_tiled_textures() {
        for dimension in [Dimension::Tex2d, Dimension::Tex3d] {
            for swizzle in [Swizzle::SW_256B_S, Swizzle::SW_256B_D, Swizzle::SW_4KB_S,
                Swizzle::SW_4KB_D, Swizzle::SW_64KB_S, Swizzle::SW_64KB_D] {
                for bytes in [1, 2, 4, 8, 16] {
                    for width in [1, 3, 17, 65, 257] {
                        let d = Desc { dimension, width, height: 33, depth: 3, mips: 6,
                            element_bytes: bytes, block: 1, samples: 1, swizzle };
                        let Ok(layout) = Layout::new(&d) else { continue };
                        if !layout.addressable() { continue; }
                        for mip in &layout.mips {
                            let n = bytes as usize;
                            let mut expected = Vec::new();
                            let mut first_linear = 0;
                            let mut first_tiled = layout.column(mip, 0) as usize;
                            for x in 1..mip.width {
                                let offset = layout.column(mip, x) as usize;
                                let at = x as usize * n;
                                if offset != first_tiled + (at - first_linear) {
                                    expected.push(CopyRun { tiled: first_tiled, linear: first_linear, len: at - first_linear });
                                    first_tiled = offset; first_linear = at;
                                }
                            }
                            expected.push(CopyRun { tiled: first_tiled, linear: first_linear, len: mip.width as usize * n - first_linear });
                            assert_eq!(zig_plan_runs(&layout, mip), Some(expected), "{d:?} {mip:?}");
                        }
                    }
                }
            }
        }
    }

    #[test]
    fn element_offsets_match_original_across_layouts() {
        for dimension in [Dimension::Tex2d, Dimension::Tex3d] {
            for swizzle in [Swizzle::LINEAR, Swizzle::SW_256B_S, Swizzle::SW_256B_D,
                Swizzle::SW_4KB_S, Swizzle::SW_4KB_D, Swizzle::SW_64KB_S, Swizzle::SW_64KB_D] {
                for bytes in [1, 2, 4, 8, 16] {
                    let d = Desc { dimension, width: 65, height: 33, depth: 7, mips: 6,
                        element_bytes: bytes, block: 1, samples: 1, swizzle };
                    let Ok(layout) = Layout::new(&d) else { continue };
                    if !layout.addressable() { continue; }
                    for m in &layout.mips {
                        let depth = if dimension == Dimension::Tex3d { m.depth } else { layout.slices };
                        for z in [0, depth - 1] {
                            for y in [0, m.height - 1] {
                                for x in [0, m.width - 1] {
                                    let (slice, inner) = layout.split(z);
                                    let base = u64::from(slice) * layout.slice_size + m.offset;
                                    let expected = if swizzle == Swizzle::LINEAR {
                                        base + (u64::from(y) * u64::from(m.pitch) + u64::from(x)) * u64::from(bytes)
                                    } else { base + layout.row(m, y, inner) + layout.column(m, x) };
                                    assert_eq!(zig_offset(&layout, m, x, y, z, depth), Some(expected), "{d:?} {x} {y} {z}");
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    #[test]
    fn dxgi_formats_match_the_original() {
        for dxgi in (0..=300).chain([u32::MAX]) {
            assert_eq!(zig_format(dxgi), format_rust(dxgi), "DXGI {dxgi}");
        }
    }
}
