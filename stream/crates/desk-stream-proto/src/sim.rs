//! Host-side video packetiser following [03 §V-4, §V-5, §V-6]. Used by tests, fuzz targets and
//! loopback tools to produce datagrams exactly as the host lays them out.
// Indices below are bounded by the packet size validated in `Packetizer::new`.
#![allow(clippy::indexing_slicing)]

use crate::crypto::GcmKey;
use crate::error::{Error, Result};
use crate::fec;
use crate::video::{flags, ENCRYPTION_PREFIX_LEN, FRAME_HEADER_LEN, PAYLOAD_OFFSET, RTP_AREA_LEN};

/// One packet with the facts a test needs without parsing (or decrypting) it.
#[derive(Debug, Clone)]
pub struct SimPacket {
    /// FEC block index.
    pub block: u8,
    /// Shard index within the block.
    pub shard: u16,
    /// Data shards in the block.
    pub data_shards: u16,
    /// Total shards (data + parity) in the block.
    pub block_shards: u16,
    /// Datagram bytes.
    pub bytes: Vec<u8>,
}

/// Packetiser state for one stream.
#[derive(Debug)]
pub struct Packetizer {
    /// Packet size `S`.
    pub packet_size: usize,
    /// Host FEC percentage (1–255).
    pub fec_percent: usize,
    /// Client `minRequiredFecPackets`.
    pub min_fec: usize,
    key: Option<GcmKey>,
    seq: u32,
    iv_counter: u64,
}

impl Packetizer {
    /// New stream.
    pub fn new(packet_size: usize, fec_percent: usize, min_fec: usize, key: Option<&[u8; 16]>) -> Result<Self> {
        if !(64..=crate::video::MAX_PACKET_SIZE).contains(&packet_size)
            || !(1..=255).contains(&fec_percent)
            || min_fec > 64
        {
            return Err(Error::invalid_argument("packetizer: bad parameters"));
        }
        Ok(Self { packet_size, fec_percent, min_fec, key: key.map(GcmKey::new).transpose()?, seq: 0, iv_counter: 0 })
    }

    /// Packetises one frame (codec bitstream without the frame header).
    pub fn frame(
        &mut self,
        frame_index: u32,
        frame_type: u8,
        timestamp: u32,
        bitstream: &[u8],
    ) -> Result<Vec<Vec<u8>>> {
        Ok(self.frame_with_meta(frame_index, frame_type, timestamp, bitstream)?.into_iter().map(|p| p.bytes).collect())
    }

    /// Like [`Self::frame`], with per-packet metadata.
    pub fn frame_with_meta(
        &mut self,
        frame_index: u32,
        frame_type: u8,
        timestamp: u32,
        bitstream: &[u8],
    ) -> Result<Vec<SimPacket>> {
        let d_len = self.packet_size - (PAYLOAD_OFFSET - RTP_AREA_LEN);
        let b_len = self.packet_size + RTP_AREA_LEN;
        let mut f = Vec::with_capacity(FRAME_HEADER_LEN + bitstream.len());
        let total = FRAME_HEADER_LEN + bitstream.len();
        let n = total.div_ceil(d_len);
        let last = match total % d_len {
            0 => d_len,
            r => r,
        };
        f.push(1);
        f.extend_from_slice(&123u16.to_le_bytes());
        f.push(frame_type);
        f.extend_from_slice(&(last as u16).to_le_bytes());
        f.extend_from_slice(&[0, 0]);
        f.extend_from_slice(bitstream);

        let mut pct = self.fec_percent;
        let max_data = 255 * 100 / (100 + pct);
        let mut blocks = n.div_ceil(max_data);
        if blocks > 4 {
            pct = 0;
            blocks = 4;
        }
        let a = ((n * b_len) / blocks).div_ceil(b_len);
        let mut out = Vec::new();
        let mut chunk_idx = 0;
        for blk in 0..blocks {
            let d = if blk + 1 == blocks { n - (blocks - 1) * a } else { a };
            let mut p = (d * pct).div_ceil(100);
            let mut bpct = pct;
            if pct != 0 && p < self.min_fec {
                p = self.min_fec;
                bpct = 100 * p / d;
            }
            let mut shards: Vec<Vec<u8>> = Vec::with_capacity(d + p);
            for k in 0..d {
                let mut pkt = vec![0u8; b_len];
                let start = chunk_idx * d_len;
                let end = (start + d_len).min(f.len());
                pkt[PAYLOAD_OFFSET..PAYLOAD_OFFSET + (end - start)].copy_from_slice(&f[start..end]);
                chunk_idx += 1;
                let mut fl = flags::PIC_DATA;
                if k == 0 {
                    fl |= flags::SOF;
                }
                if k + 1 == d {
                    fl |= flags::EOF;
                }
                pkt[24] = fl;
                pkt[26] = 0x10;
                shards.push(pkt);
            }
            if p > 0 {
                let mut parity = vec![vec![0u8; b_len]; p];
                {
                    let dr: Vec<&[u8]> = shards.iter().map(|s| &s[PAYLOAD_OFFSET..]).collect();
                    let mut pr: Vec<&mut [u8]> = parity.iter_mut().map(|s| &mut s[PAYLOAD_OFFSET..]).collect();
                    fec::encode(&dr, &mut pr)?;
                }
                shards.extend(parity);
            }
            let block_shards = shards.len() as u16;
            for (k, mut pkt) in shards.into_iter().enumerate() {
                let seq = self.seq;
                self.seq = self.seq.wrapping_add(1);
                pkt[0] = 0x90;
                pkt[2..4].copy_from_slice(&(seq as u16).to_be_bytes());
                pkt[4..8].copy_from_slice(&timestamp.to_be_bytes());
                if k < d {
                    pkt[16..20].copy_from_slice(&(seq << 8).to_le_bytes());
                }
                pkt[20..24].copy_from_slice(&frame_index.to_le_bytes());
                pkt[27] = ((blk as u8) << 4) | (((blocks - 1) as u8) << 6);
                let fec_info = ((bpct as u32 & 0xff) << 4) | ((k as u32) << 12) | ((d as u32) << 22);
                pkt[28..32].copy_from_slice(&fec_info.to_le_bytes());
                out.push(SimPacket {
                    block: blk as u8,
                    shard: k as u16,
                    data_shards: d as u16,
                    block_shards,
                    bytes: self.wrap(pkt, frame_index)?,
                });
            }
        }
        Ok(out)
    }

    fn wrap(&mut self, mut pkt: Vec<u8>, frame_index: u32) -> Result<Vec<u8>> {
        let Some(key) = &self.key else { return Ok(pkt) };
        let mut iv = [0u8; 12];
        iv[..8].copy_from_slice(&self.iv_counter.to_le_bytes());
        iv[11] = b'V';
        self.iv_counter += 1;
        let tag = key.seal(iv, &mut pkt)?;
        let mut out = Vec::with_capacity(ENCRYPTION_PREFIX_LEN + pkt.len());
        out.extend_from_slice(&iv);
        out.extend_from_slice(&frame_index.to_le_bytes());
        out.extend_from_slice(&tag);
        out.extend_from_slice(&pkt);
        Ok(out)
    }
}
