//! Video datagrams ([03]): parsing, AES-GCM decryption, FEC recovery and reassembly of
//! complete access units, with a preallocated buffer pool so the hot path does not allocate.
//!
//! Wire layout (settled by observation, resolutions.md R-4):
//!
//! ```text
//! [encrypted only] iv(12) | frameNumber u32 LE | tag(16)          -- 32-byte prefix
//! RTP: 0x90 | 0x00 | seq u16 BE | timestamp u32 BE | ssrc u32     -- 12 bytes
//! reserved u32 (zero)                                             -- R = 16
//! streamPacketIndex u32 LE | frameIndex u32 LE | flags u8 | reserved u8
//!   | multiFecFlags u8 | multiFecBlocks u8 | fecInfo u32 LE        -- H = 16
//! payload (D = S - 16 bytes)
//! ```

use std::collections::VecDeque;

use crate::crypto::{GcmKey, TAG_LEN};
use crate::error::{Error, Result};
use crate::fec;
use crate::util::Reader;

/// RTP area at the start of every packet (`R`).
pub const RTP_AREA_LEN: usize = 16;
/// Per-packet video header (`H`).
pub const VIDEO_HEADER_LEN: usize = 16;
/// Offset of the payload inside a plaintext packet.
pub const PAYLOAD_OFFSET: usize = RTP_AREA_LEN + VIDEO_HEADER_LEN;
/// Frame header at the start of each frame's byte stream.
pub const FRAME_HEADER_LEN: usize = 8;
/// Encryption prefix (`iv ‖ frameNumber ‖ tag`).
pub const ENCRYPTION_PREFIX_LEN: usize = 32;
/// Largest FEC block count per frame.
pub const MAX_BLOCKS: usize = 4;
/// Shard indices are 10-bit.
pub const MAX_SHARDS_PER_BLOCK: usize = 1024;
/// Largest negotiated packet size `S` we accept.
pub const MAX_PACKET_SIZE: usize = 1500;

/// `flags` bits.
pub mod flags {
    /// Packet carries picture data.
    pub const PIC_DATA: u8 = 0x01;
    /// Last data packet of an FEC block.
    pub const EOF: u8 = 0x02;
    /// First data packet of an FEC block.
    pub const SOF: u8 = 0x04;
}

/// `frameType` values from the frame header.
pub mod frame_type {
    /// P-frame.
    pub const P: u8 = 1;
    /// IDR.
    pub const IDR: u8 = 2;
    /// P-frame with intra refresh.
    pub const INTRA_REFRESH: u8 = 4;
    /// First P-frame after reference-frame invalidation.
    pub const AFTER_RFI: u8 = 5;
}

/// Fields of one video packet.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct PacketHeader {
    /// RTP sequence number.
    pub sequence: u16,
    /// RTP timestamp (90 kHz).
    pub timestamp: u32,
    /// Frame index (1 = first frame of the session).
    pub frame_index: u32,
    /// `flags` (valid on data packets only).
    pub flags: u8,
    /// FEC block index within the frame.
    pub block_index: u8,
    /// FEC blocks in the frame.
    pub block_count: u8,
    /// FEC percentage of this block.
    pub fec_percent: u8,
    /// Shard index within the block.
    pub shard_index: u16,
    /// Data shards in the block.
    pub data_shards: u16,
}

impl PacketHeader {
    /// Whether this is a parity shard.
    pub fn is_parity(&self) -> bool {
        self.shard_index >= self.data_shards
    }
}

/// Parses the RTP area and video header of a plaintext packet.
pub fn parse_header(packet: &[u8]) -> Result<PacketHeader> {
    if packet.len() <= PAYLOAD_OFFSET || packet.len() > MAX_PACKET_SIZE + RTP_AREA_LEN {
        return Err(Error::malformed("video: bad packet length"));
    }
    let mut r = Reader::new(packet);
    let vpxcc = r.u8()?;
    if vpxcc & 0xc0 != 0x80 {
        return Err(Error::malformed("video: not RTP version 2"));
    }
    let _mpt = r.u8()?;
    let sequence = r.u16_be()?;
    let timestamp = r.u32_be()?;
    let _ssrc = r.u32_be()?;
    let _reserved = r.u32_le()?;
    let _stream_packet_index = r.u32_le()?;
    let frame_index = r.u32_le()?;
    let flags = r.u8()?;
    let _reserved2 = r.u8()?;
    let _multi_fec_flags = r.u8()?;
    let mfb = r.u8()?;
    let fec_info = r.u32_le()?;
    let block_index = (mfb >> 4) & 0x03;
    let block_count = (mfb >> 6) + 1;
    let shard_index = ((fec_info >> 12) & 0x3ff) as u16;
    let data_shards = (fec_info >> 22) as u16;
    if data_shards == 0 {
        return Err(Error::malformed("video: zero data shards"));
    }
    if block_index >= block_count {
        return Err(Error::malformed("video: FEC block index out of range"));
    }
    Ok(PacketHeader {
        sequence,
        timestamp,
        frame_index,
        flags,
        block_index,
        block_count,
        fec_percent: ((fec_info >> 4) & 0xff) as u8,
        shard_index,
        data_shards,
    })
}

/// Decrypts an `ENC_VIDEO` datagram in place. On success the plaintext packet is
/// `datagram[ENCRYPTION_PREFIX_LEN..]`.
pub fn decrypt_in_place(key: &GcmKey, datagram: &mut [u8]) -> Result<()> {
    if datagram.len() <= ENCRYPTION_PREFIX_LEN + PAYLOAD_OFFSET {
        return Err(Error::malformed("video: encrypted datagram too short"));
    }
    let (prefix, body) = datagram.split_at_mut(ENCRYPTION_PREFIX_LEN);
    let mut nonce = [0u8; 12];
    nonce.copy_from_slice(prefix.get(..12).unwrap_or_default());
    if nonce[11] != b'V' {
        return Err(Error::crypto("video: nonce is not a video nonce"));
    }
    key.open(nonce, prefix.get(16..16 + TAG_LEN).unwrap_or_default(), body)
}

/// One complete access unit, borrowed from the pool for the duration of the callback.
#[derive(Debug)]
pub struct AccessUnit<'a> {
    /// Frame index.
    pub frame_index: u32,
    /// `frameType` from the frame header.
    pub frame_type: u8,
    /// RTP timestamp (90 kHz).
    pub timestamp: u32,
    /// Host processing latency in 0.1 ms units (0 = unknown).
    pub host_latency_100us: u16,
    /// Data shards rebuilt by FEC for this frame.
    pub recovered_shards: u16,
    /// Codec bitstream (Annex-B for H.264/HEVC, OBUs for AV1), frame header and padding removed.
    pub data: &'a [u8],
}

impl AccessUnit<'_> {
    /// IDR frame.
    pub fn is_idr(&self) -> bool {
        self.frame_type == frame_type::IDR
    }
}

/// Output of the reassembler.
#[derive(Debug)]
pub enum Event<'a> {
    /// A complete frame, in frame-index order.
    Frame(AccessUnit<'a>),
    /// Frames `first..=last` cannot be delivered (lost or unrecoverable).
    FramesLost {
        /// First lost frame index.
        first: u32,
        /// Last lost frame index.
        last: u32,
    },
}

/// Counters maintained by the reassembler (monotonic).
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub struct Counters {
    /// Datagrams handed to [`Reassembler::ingest`].
    pub packets: u64,
    /// Payload bytes received (datagram lengths).
    pub bytes: u64,
    /// Datagrams rejected (malformed, failed authentication, wrong size).
    pub invalid: u64,
    /// Duplicate shards.
    pub duplicates: u64,
    /// Shards for frames already declared lost or delivered more than one frame ago.
    pub late: u64,
    /// Shards (normally parity) arriving after their frame was already complete.
    pub surplus: u64,
    /// Data shards rebuilt by FEC.
    pub recovered: u64,
    /// Frames delivered.
    pub frames: u64,
    /// Frames declared lost.
    pub frames_lost: u64,
    /// Frames that needed FEC.
    pub frames_recovered: u64,
    /// Valid, non-duplicate packets (for loss estimation).
    pub unique: u64,
    /// Packets expected from the RTP sequence span (first..=highest seen).
    pub expected: u64,
}

impl Counters {
    /// Packets that never arrived, estimated from RTP sequence numbers.
    pub fn missing(&self) -> u64 {
        self.expected.saturating_sub(self.unique)
    }
}

/// Reassembler settings.
#[derive(Debug, Clone)]
pub struct Config {
    /// Negotiated packet size `S` (largest accepted; the host may use less).
    pub packet_size: usize,
    /// Session key when `ENC_VIDEO` is enabled.
    pub key: Option<[u8; 16]>,
    /// Shard buffers preallocated in the pool (also the in-flight limit).
    pub pool_shards: usize,
    /// Largest access unit accepted.
    pub max_frame_bytes: usize,
    /// Frames buffered while waiting for missing shards.
    pub max_frames_in_flight: usize,
    /// An incomplete oldest frame is declared lost after this long with no progress.
    pub frame_timeout_ms: u64,
}

impl Config {
    /// Sensible defaults for a packet size.
    pub fn new(packet_size: usize, key: Option<[u8; 16]>) -> Self {
        Self {
            packet_size,
            key,
            pool_shards: 4096,
            max_frames_in_flight: 8,
            max_frame_bytes: 8 * 1024 * 1024,
            frame_timeout_ms: 250,
        }
    }
}

const NO_SLOT: u32 = u32::MAX;

#[derive(Debug)]
struct Block {
    data_shards: u16,
    fec_percent: u8,
    received_data: u16,
    received_total: u16,
    /// Slot per shard index (`NO_SLOT` if missing); sized to `MAX_SHARDS_PER_BLOCK`.
    shards: Box<[u32]>,
}

impl Block {
    fn new() -> Self {
        Self {
            data_shards: 0,
            fec_percent: 0,
            received_data: 0,
            received_total: 0,
            shards: vec![NO_SLOT; MAX_SHARDS_PER_BLOCK].into_boxed_slice(),
        }
    }
    fn reset(&mut self) {
        self.data_shards = 0;
        self.fec_percent = 0;
        self.received_data = 0;
        self.received_total = 0;
        // Shard entries are cleared by `Reassembler::release_frame` as slots are returned.
    }
    fn known(&self) -> bool {
        self.data_shards > 0
    }
    fn complete(&self) -> bool {
        self.known() && self.received_total >= self.data_shards
    }
}

#[derive(Debug)]
struct Frame {
    index: u32,
    block_count: u8,
    timestamp: u32,
    packet_len: usize,
    last_progress_ms: u64,
    blocks: [Block; MAX_BLOCKS],
}

impl Frame {
    fn new() -> Self {
        Self {
            index: 0,
            block_count: 0,
            timestamp: 0,
            packet_len: 0,
            last_progress_ms: 0,
            blocks: std::array::from_fn(|_| Block::new()),
        }
    }
    fn complete(&self) -> bool {
        self.block_count > 0 && self.blocks.iter().take(usize::from(self.block_count)).all(Block::complete)
    }
}

/// Signed distance `a - b` with wrap-around.
fn frame_delta(a: u32, b: u32) -> i64 {
    i64::from(a.wrapping_sub(b) as i32)
}

/// Reassembles frames from video datagrams.
///
/// Usage on the receive thread:
///
/// ```ignore
/// loop {
///     let n = socket.recv(reassembler.recv_buffer())?;
///     reassembler.ingest(n, now_ms, |ev| match ev { Event::Frame(au) => ..., Event::FramesLost{..} => ... });
/// }
/// ```
#[derive(Debug)]
pub struct Reassembler {
    cfg: Config,
    key: Option<GcmKey>,
    slot_len: usize,
    pool: Vec<Box<[u8]>>,
    lens: Vec<u16>,
    free: Vec<u32>,
    reserved: u32,
    frames: VecDeque<Frame>,
    spare_frames: Vec<Frame>,
    next_frame: Option<u32>,
    au: Vec<u8>,
    fec_scratch: fec::Scratch,
    counters: Counters,
    seq_first: Option<u64>,
    seq_highest: u64,
}

impl Reassembler {
    /// Allocates the pool. All later operation is allocation-free in the common case.
    pub fn new(cfg: Config) -> Result<Self> {
        if !(64..=MAX_PACKET_SIZE).contains(&cfg.packet_size) || cfg.pool_shards < 64 || cfg.max_frames_in_flight == 0 {
            return Err(Error::invalid_argument("video: bad reassembler configuration"));
        }
        let key = cfg.key.as_ref().map(GcmKey::new).transpose()?;
        // One extra byte detects datagrams larger than any valid packet (std recv truncates).
        let slot_len = cfg.packet_size + RTP_AREA_LEN + ENCRYPTION_PREFIX_LEN + 1;
        let pool: Vec<Box<[u8]>> = (0..cfg.pool_shards).map(|_| vec![0u8; slot_len].into_boxed_slice()).collect();
        let mut free: Vec<u32> = (0..cfg.pool_shards as u32).rev().collect();
        let reserved = free.pop().unwrap_or(0);
        Ok(Self {
            lens: vec![0; cfg.pool_shards],
            spare_frames: (0..cfg.max_frames_in_flight).map(|_| Frame::new()).collect(),
            frames: VecDeque::with_capacity(cfg.max_frames_in_flight),
            au: Vec::with_capacity(512 * 1024),
            key,
            slot_len,
            pool,
            free,
            reserved,
            next_frame: None,
            fec_scratch: fec::Scratch::default(),
            counters: Counters::default(),
            seq_first: None,
            seq_highest: 0,
            cfg,
        })
    }

    /// Counters so far.
    pub fn counters(&self) -> Counters {
        self.counters
    }

    /// The buffer to receive the next datagram into.
    pub fn recv_buffer(&mut self) -> &mut [u8] {
        let r = self.reserved as usize;
        // `reserved` always indexes the pool; fall back to an empty slice defensively.
        self.pool.get_mut(r).map_or(&mut [], |b| &mut b[..])
    }

    fn release_frame(&mut self, mut f: Frame) {
        for b in &mut f.blocks {
            if b.received_total > 0 || b.known() {
                for s in b.shards.iter_mut().filter(|s| **s != NO_SLOT) {
                    self.free.push(*s);
                    *s = NO_SLOT;
                }
            }
            b.reset();
        }
        f.block_count = 0;
        self.spare_frames.push(f);
    }

    /// Picks a fresh slot for the next receive, evicting the oldest frame if the pool is empty.
    fn reserve_next<F: FnMut(Event<'_>)>(&mut self, out: &mut F) {
        if let Some(s) = self.free.pop() {
            self.reserved = s;
            return;
        }
        if let Some(f) = self.frames.pop_front() {
            let idx = f.index;
            self.release_frame(f);
            self.counters.frames_lost += 1;
            self.next_frame = Some(idx.wrapping_add(1));
            out(Event::FramesLost { first: idx, last: idx });
        }
        // The current slot was just consumed; if nothing could be freed reuse it (drop packet).
        if let Some(s) = self.free.pop() {
            self.reserved = s;
        }
    }

    /// Processes the datagram of length `len` just received into [`Self::recv_buffer`].
    pub fn ingest<F: FnMut(Event<'_>)>(&mut self, len: usize, now_ms: u64, mut out: F) {
        self.counters.packets += 1;
        self.counters.bytes += len as u64;
        let slot = self.reserved;
        match self.ingest_slot(slot, len, now_ms, &mut out) {
            Ok(true) => self.reserve_next(&mut out),
            Ok(false) => {} // slot not kept: reuse it
            Err(_) => self.counters.invalid += 1,
        }
    }

    /// Returns `Ok(true)` if the slot was stored in a frame.
    fn ingest_slot<F: FnMut(Event<'_>)>(&mut self, slot: u32, len: usize, now_ms: u64, out: &mut F) -> Result<bool> {
        if len >= self.slot_len || len > usize::from(u16::MAX) {
            return Err(Error::too_large("video: datagram larger than negotiated"));
        }
        let buf = self.pool.get_mut(slot as usize).ok_or_else(|| Error::malformed("video: slot"))?;
        let dgram = buf.get_mut(..len).ok_or_else(|| Error::malformed("video: length"))?;
        let packet: &[u8] = if let Some(key) = &self.key {
            decrypt_in_place(key, dgram)?;
            dgram.get(ENCRYPTION_PREFIX_LEN..).unwrap_or_default()
        } else {
            dgram
        };
        let packet_len = packet.len();
        if packet_len > self.cfg.packet_size + RTP_AREA_LEN {
            return Err(Error::too_large("video: packet larger than negotiated"));
        }
        let h = parse_header(packet)?;
        if usize::from(h.shard_index) >= MAX_SHARDS_PER_BLOCK {
            return Err(Error::malformed("video: shard index"));
        }
        if let Some(l) = self.lens.get_mut(slot as usize) {
            *l = len as u16;
        }
        self.track_sequence(h.sequence);

        // Ordering against what was already delivered.
        let next = *self.next_frame.get_or_insert(h.frame_index);
        let delta = frame_delta(h.frame_index, next);
        if delta < 0 {
            if delta == -1 {
                self.counters.surplus += 1;
            } else {
                self.counters.late += 1;
            }
            return Ok(false);
        }
        if delta >= self.cfg.max_frames_in_flight as i64 * 4 {
            // A large jump (long outage): everything in flight and in between is lost.
            self.drop_frames_before(h.frame_index, out);
        }

        let pos = self.frame_position(h.frame_index, now_ms, out);
        let frame = self.frames.get_mut(pos).ok_or_else(|| Error::malformed("video: frame slot"))?;
        if frame.block_count == 0 {
            frame.block_count = h.block_count;
            frame.timestamp = h.timestamp;
            frame.packet_len = packet_len;
        } else if frame.block_count != h.block_count || frame.packet_len != packet_len {
            return Err(Error::malformed("video: inconsistent packets within a frame"));
        }
        let block = frame.blocks.get_mut(usize::from(h.block_index)).ok_or_else(|| Error::malformed("video: block"))?;
        if !block.known() {
            block.data_shards = h.data_shards;
            block.fec_percent = h.fec_percent;
        } else if block.data_shards != h.data_shards {
            return Err(Error::malformed("video: data shard count changed within a block"));
        }
        let entry = block.shards.get_mut(usize::from(h.shard_index)).ok_or_else(|| Error::malformed("video: shard"))?;
        if *entry != NO_SLOT {
            self.counters.duplicates += 1;
            self.counters.unique = self.counters.unique.saturating_sub(1);
            return Ok(false);
        }
        *entry = slot;
        block.received_total += 1;
        if !h.is_parity() {
            block.received_data += 1;
        }
        frame.last_progress_ms = now_ms;
        let complete = frame.complete();
        if complete {
            self.finish_frame(pos, out);
        }
        Ok(true)
    }

    /// Extends the 16-bit RTP sequence number and updates the loss estimate.
    fn track_sequence(&mut self, seq: u16) {
        self.counters.unique += 1;
        let ext = match self.seq_first {
            None => {
                self.seq_first = Some(u64::from(seq) + (1 << 32));
                self.seq_highest = u64::from(seq) + (1 << 32);
                self.seq_highest
            }
            Some(_) => {
                let hi = self.seq_highest;
                let delta = i64::from(seq.wrapping_sub(hi as u16) as i16);
                hi.saturating_add_signed(delta)
            }
        };
        if ext > self.seq_highest {
            self.seq_highest = ext;
        }
        self.counters.expected = self.seq_highest - self.seq_first.unwrap_or(self.seq_highest) + 1;
    }

    /// Finds or creates the in-flight frame with this index (kept sorted).
    fn frame_position<F: FnMut(Event<'_>)>(&mut self, index: u32, now_ms: u64, out: &mut F) -> usize {
        if let Some(p) = self.frames.iter().position(|f| f.index == index) {
            return p;
        }
        while self.frames.len() >= self.cfg.max_frames_in_flight {
            let Some(f) = self.frames.pop_front() else { break };
            let idx = f.index;
            self.release_frame(f);
            self.counters.frames_lost += 1;
            self.next_frame = Some(idx.wrapping_add(1));
            out(Event::FramesLost { first: idx, last: idx });
        }
        let mut f = self.spare_frames.pop().unwrap_or_else(Frame::new);
        f.index = index;
        f.block_count = 0;
        f.last_progress_ms = now_ms;
        let pos = self.frames.iter().position(|g| frame_delta(g.index, index) > 0).unwrap_or(self.frames.len());
        self.frames.insert(pos, f);
        pos
    }

    fn drop_frames_before<F: FnMut(Event<'_>)>(&mut self, index: u32, out: &mut F) {
        let Some(next) = self.next_frame else { return };
        while let Some(f) = self.frames.front() {
            if frame_delta(f.index, index) >= 0 {
                break;
            }
            if let Some(f) = self.frames.pop_front() {
                self.release_frame(f);
            }
        }
        let lost = frame_delta(index, next);
        if lost > 0 {
            self.counters.frames_lost += lost.unsigned_abs();
            out(Event::FramesLost { first: next, last: index.wrapping_sub(1) });
        }
        self.next_frame = Some(index);
    }

    /// Declares the oldest frame lost if it made no progress for `frame_timeout_ms`.
    pub fn poll<F: FnMut(Event<'_>)>(&mut self, now_ms: u64, mut out: F) {
        while let Some(f) = self.frames.front() {
            if now_ms.saturating_sub(f.last_progress_ms) < self.cfg.frame_timeout_ms {
                break;
            }
            let idx = f.index;
            let next = self.next_frame.unwrap_or(idx);
            if let Some(f) = self.frames.pop_front() {
                self.release_frame(f);
            }
            let first = if frame_delta(idx, next) > 0 { next } else { idx };
            self.counters.frames_lost += (frame_delta(idx, first) + 1).unsigned_abs();
            self.next_frame = Some(idx.wrapping_add(1));
            out(Event::FramesLost { first, last: idx });
        }
    }

    fn finish_frame<F: FnMut(Event<'_>)>(&mut self, pos: usize, out: &mut F) {
        // Everything older than this frame can no longer complete in order: declare it lost.
        let Some(index) = self.frames.get(pos).map(|f| f.index) else { return };
        let next = self.next_frame.unwrap_or(index);
        for _ in 0..pos {
            if let Some(f) = self.frames.pop_front() {
                self.release_frame(f);
            }
        }
        let lost = frame_delta(index, next);
        if lost > 0 {
            self.counters.frames_lost += lost.unsigned_abs();
            out(Event::FramesLost { first: next, last: index.wrapping_sub(1) });
        }
        self.next_frame = Some(index.wrapping_add(1));
        let Some(mut frame) = self.frames.pop_front() else { return };
        match self.assemble(&mut frame) {
            Ok((recovered, frame_type, latency)) => {
                self.counters.frames += 1;
                if recovered > 0 {
                    self.counters.frames_recovered += 1;
                    self.counters.recovered += u64::from(recovered);
                }
                out(Event::Frame(AccessUnit {
                    frame_index: frame.index,
                    frame_type,
                    timestamp: frame.timestamp,
                    host_latency_100us: latency,
                    recovered_shards: recovered,
                    data: &self.au,
                }));
            }
            Err(_) => {
                self.counters.frames_lost += 1;
                out(Event::FramesLost { first: frame.index, last: frame.index });
            }
        }
        self.release_frame(frame);
    }

    fn payload_offset(&self) -> usize {
        if self.key.is_some() {
            ENCRYPTION_PREFIX_LEN + PAYLOAD_OFFSET
        } else {
            PAYLOAD_OFFSET
        }
    }

    /// Runs FEC where needed and concatenates the frame into `self.au`.
    /// Returns `(recovered shards, frame type, host latency)`.
    fn assemble(&mut self, frame: &mut Frame) -> Result<(u16, u8, u16)> {
        let off = self.payload_offset();
        let end = off - PAYLOAD_OFFSET + frame.packet_len;
        let chunk = end
            .checked_sub(off)
            .filter(|&c| c > FRAME_HEADER_LEN)
            .ok_or_else(|| Error::malformed("video: payload too small"))?;
        let mut recovered = 0u16;
        for bi in 0..usize::from(frame.block_count) {
            let b = frame.blocks.get_mut(bi).ok_or_else(|| Error::malformed("video: block"))?;
            if b.received_data < b.data_shards {
                recovered += self.recover_block(b, off, end)?;
            }
        }
        let (ft, lat) = self.concat(frame, off, end, chunk)?;
        Ok((recovered, ft, lat))
    }

    /// Rebuilds the missing data shards of one block into fresh pool slots, which are recorded
    /// in the block (and therefore released with the frame).
    fn recover_block(&mut self, b: &mut Block, off: usize, end: usize) -> Result<u16> {
        let d = usize::from(b.data_shards);
        let highest = b.shards.iter().rposition(|&s| s != NO_SLOT).map_or(0, |p| p + 1);
        let p = fec::parity_count(d, usize::from(b.fec_percent)).max(highest.saturating_sub(d));
        if p == 0 || d + p > fec::MAX_TOTAL_SHARDS {
            return Err(Error::malformed("video: block cannot be recovered"));
        }
        let mut present = Vec::with_capacity(d + p);
        let mut missing = 0u16;
        for k in 0..d + p {
            let entry = b.shards.get_mut(k).ok_or_else(|| Error::malformed("video: shard"))?;
            if *entry == NO_SLOT {
                present.push(false);
                if k < d {
                    *entry = self.free.pop().ok_or_else(|| Error::too_large("video: pool exhausted during FEC"))?;
                    missing += 1;
                }
            } else {
                present.push(true);
            }
        }
        // Disjoint &mut slices into the payload regions of the involved pool slots.
        let mut order: Vec<(u32, usize)> =
            b.shards.iter().take(d + p).enumerate().filter(|(_, &s)| s != NO_SLOT).map(|(k, &s)| (s, k)).collect();
        order.sort_unstable();
        let mut regions: Vec<Option<&mut [u8]>> = (0..d + p).map(|_| None).collect();
        let mut it = order.iter().peekable();
        for (slot_idx, buf) in self.pool.iter_mut().enumerate() {
            let Some(&&(s, k)) = it.peek() else { break };
            if s as usize == slot_idx {
                if let Some(r) = regions.get_mut(k) {
                    *r = buf.get_mut(off..end);
                }
                it.next();
            }
        }
        // Missing parity shards are not used by the solver; give them throw-away buffers.
        let mut spare: Vec<Vec<u8>> =
            (0..regions.iter().filter(|r| r.is_none()).count()).map(|_| vec![0u8; end - off]).collect();
        let mut spare_it = spare.iter_mut();
        let mut shards: Vec<&mut [u8]> = Vec::with_capacity(d + p);
        for r in regions {
            match r.or_else(|| spare_it.next().map(Vec::as_mut_slice)) {
                Some(s) => shards.push(s),
                None => return Err(Error::malformed("video: FEC region")),
            }
        }
        fec::reconstruct(&mut shards, &present, d, &mut self.fec_scratch)?;
        b.received_data = b.data_shards;
        Ok(missing)
    }

    fn concat(&mut self, frame: &Frame, off: usize, end: usize, chunk: usize) -> Result<(u8, u16)> {
        let total_data: usize =
            frame.blocks.iter().take(usize::from(frame.block_count)).map(|b| usize::from(b.data_shards)).sum();
        let first_slot = frame.blocks.first().and_then(|b| b.shards.first().copied()).unwrap_or(NO_SLOT);
        let first = self
            .pool
            .get(first_slot as usize)
            .and_then(|b| b.get(off..end))
            .ok_or_else(|| Error::malformed("video: first shard"))?;
        let mut hdr = Reader::new(first);
        let header_type = hdr.u8()?;
        let latency = hdr.u16_le()?;
        let frame_type = hdr.u8()?;
        let last_len = usize::from(hdr.u16_le()?);
        if header_type != 0x01 {
            return Err(Error::malformed("video: unknown frame header type"));
        }
        if last_len == 0 || last_len > chunk {
            return Err(Error::malformed("video: bad lastPayloadLen"));
        }
        let size = (total_data - 1) * chunk + last_len;
        if size > self.cfg.max_frame_bytes || size < FRAME_HEADER_LEN {
            return Err(Error::too_large("video: frame size out of range"));
        }
        self.au.clear();
        let mut remaining = size;
        for b in frame.blocks.iter().take(usize::from(frame.block_count)) {
            for k in 0..usize::from(b.data_shards) {
                let slot = b.shards.get(k).copied().unwrap_or(NO_SLOT);
                let data = self
                    .pool
                    .get(slot as usize)
                    .and_then(|s| s.get(off..end))
                    .ok_or_else(|| Error::malformed("video: missing shard"))?;
                let take = remaining.min(chunk);
                self.au.extend_from_slice(data.get(..take).unwrap_or_default());
                remaining -= take;
            }
        }
        self.au.drain(..FRAME_HEADER_LEN);
        Ok((frame_type, latency))
    }
}
