//! Zero-copy POSIX shm_open/mmap double-buffered frame region & SPSC PCM ring (0600, Darwin <31B names).

use std::ffi::CString;
use std::mem::size_of;
use std::ptr;
use std::sync::atomic::{AtomicU32, AtomicU64, Ordering};

use crate::protocol::{NdFrameMeta, NdInspectMeta, NDFR_MAGIC, NDPC_MAGIC};

const O_CREAT: i32 = 0x0200;
const O_EXCL: i32 = 0x0800;
const O_RDWR: i32 = 0x0002;
const EEXIST: i32 = 17;
const PROT_READ: i32 = 0x01;
const PROT_WRITE: i32 = 0x02;
const MAP_SHARED: i32 = 0x0001;
const MAP_FAILED: *mut u8 = (-1isize) as *mut u8;

extern "C" {
    // Darwin shm_open is variadic; AAPCS64 passes varargs on the stack, not in x2.
    fn shm_open(name: *const i8, oflag: i32, ...) -> i32;
    fn shm_unlink(name: *const i8) -> i32;
    fn ftruncate(fd: i32, length: i64) -> i32;
    fn nd_shm_size(fd: i32) -> i64;
    fn mmap(addr: *mut u8, len: usize, prot: i32, flags: i32, fd: i32, offset: i64) -> *mut u8;
    fn munmap(addr: *mut u8, len: usize) -> i32;
    fn close(fd: i32) -> i32;
}

pub const DEFAULT_FRAME_SLOT_CAP: usize = 32 * 1024 * 1024;
pub const DEFAULT_INSPECT_CAP: usize = 8 * 1024 * 1024;
pub const DEFAULT_PCM_RING_CAP: usize = 1024 * 1024;

#[repr(C)]
pub struct NdShmFrameHeader {
    pub magic: u32,
    pub version: u32,
    pub slot_count: u32,
    pub reserved0: u32,
    pub slot_capacity: u64,
    pub inspect_offset: u64,
    pub inspect_capacity: u64,
    pub write_seq: AtomicU64,
    pub active_slot: AtomicU32,
    pub reader_slot: AtomicU32,
    pub pad: [u8; 72],
}

#[repr(C)]
pub struct NdShmPcmHeader {
    pub magic: u32,
    pub version: u32,
    pub sample_rate: u32,
    pub channels: u16,
    pub format: u16,
    pub capacity_bytes: u32,
    pub reserved0: u32,
    pub write_pos: AtomicU64,
    pub read_pos: AtomicU64,
    pub generation: AtomicU64,
    pub pad: [u8; 16],
}

const _: () = assert!(size_of::<NdShmFrameHeader>() == 128);
const _: () = assert!(size_of::<NdShmPcmHeader>() == 64);

fn validate_shm_name(name: &str) -> Result<CString, String> {
    if !name.starts_with('/') || name.len() >= 31 || name.len() < 2 {
        return Err(format!("macOS shm_open name must start with '/' and be <31 bytes: {name:?}"));
    }
    CString::new(name).map_err(|_| "shm name contains NUL".into())
}

struct MappedShm {
    name: CString,
    ptr: *mut u8,
    len: usize,
    owner: bool,
}

unsafe impl Send for MappedShm {}
unsafe impl Sync for MappedShm {}

impl MappedShm {
    /// Creates a new 0600 POSIX SHM object, or attaches to an existing matching segment
    /// without calling `ftruncate` (Darwin returns EINVAL on already-sized shm objects).
    fn create_or_attach(name: &str, len: usize) -> Result<(Self, bool), String> {
        let cname = validate_shm_name(name)?;
        unsafe {
            for attempt in 0..2 {
                let fd = shm_open(cname.as_ptr(), O_CREAT | O_EXCL | O_RDWR, 0o600u32);
                if fd >= 0 {
                    if ftruncate(fd, len as i64) != 0 {
                        let err = std::io::Error::last_os_error();
                        close(fd);
                        shm_unlink(cname.as_ptr());
                        return Err(format!("ftruncate failed for {name}: {err}"));
                    }
                    let ptr = mmap(ptr::null_mut(), len, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
                    close(fd);
                    if ptr == MAP_FAILED {
                        shm_unlink(cname.as_ptr());
                        return Err(format!("mmap failed for {name}: {}", std::io::Error::last_os_error()));
                    }
                    return Ok((Self { name: cname, ptr, len, owner: true }, true));
                }

                let err = std::io::Error::last_os_error();
                if err.raw_os_error() != Some(EEXIST) {
                    return Err(format!("shm_open create failed for {name}: {err}"));
                }

                // Attach without O_CREAT or ftruncate; verify size via real C fstat().
                let efd = shm_open(cname.as_ptr(), O_RDWR, 0u32);
                if efd < 0 {
                    if attempt == 0 {
                        continue;
                    }
                    return Err(format!("shm_open attach failed for {name}: {}", std::io::Error::last_os_error()));
                }
                let sz = nd_shm_size(efd);
                if sz >= len as i64 {
                    let ptr = mmap(ptr::null_mut(), len, PROT_READ | PROT_WRITE, MAP_SHARED, efd, 0);
                    close(efd);
                    if ptr == MAP_FAILED {
                        return Err(format!("mmap attach failed for {name}: {}", std::io::Error::last_os_error()));
                    }
                    return Ok((Self { name: cname, ptr, len, owner: false }, false));
                }
                close(efd);
                if attempt == 0 {
                    shm_unlink(cname.as_ptr());
                    continue;
                }
                return Err(format!("existing shm {name} size {sz} < required {len}"));
            }
            Err(format!("shm_open failed for {name}"))
        }
    }
}

impl Drop for MappedShm {
    fn drop(&mut self) {
        unsafe {
            munmap(self.ptr, self.len);
            if self.owner {
                shm_unlink(self.name.as_ptr());
            }
        }
    }
}

#[allow(dead_code)]
pub struct FrameShm {
    map: MappedShm,
    pub name: String,
    pub slot_cap: usize,
    pub inspect_offset: usize,
    pub inspect_cap: usize,
}

impl FrameShm {
    pub fn create(name: &str, slot_cap: usize, inspect_cap: usize) -> Result<Self, String> {
        let stride = size_of::<NdFrameMeta>() + slot_cap;
        let inspect_offset = size_of::<NdShmFrameHeader>() + 2 * stride;
        let total = inspect_offset + size_of::<NdInspectMeta>() + inspect_cap;
        let (map, created) = MappedShm::create_or_attach(name, total)?;
        let hdr = unsafe { &mut *(map.ptr as *mut NdShmFrameHeader) };
        if created || hdr.magic != NDFR_MAGIC || hdr.version != 2 {
            hdr.magic = NDFR_MAGIC;
            hdr.version = 2;
            hdr.slot_count = 2;
            hdr.reserved0 = 0;
            hdr.slot_capacity = slot_cap as u64;
            hdr.inspect_offset = inspect_offset as u64;
            hdr.inspect_capacity = inspect_cap as u64;
            hdr.write_seq = AtomicU64::new(0);
            hdr.active_slot = AtomicU32::new(0);
            hdr.reader_slot = AtomicU32::new(u32::MAX);
        }
        Ok(Self {
            map,
            name: name.to_string(),
            slot_cap,
            inspect_offset,
            inspect_cap,
        })
    }

    fn header(&self) -> &NdShmFrameHeader {
        unsafe { &*(self.map.ptr as *const NdShmFrameHeader) }
    }

    fn slot_offset(&self, slot: u32) -> usize {
        size_of::<NdShmFrameHeader>() + (slot as usize) * (size_of::<NdFrameMeta>() + self.slot_cap)
    }

    /// Lock-free publish of raw pixel bytes into the inactive double-buffer slot.
    #[cfg_attr(not(test), allow(dead_code))]
    pub fn write_frame(&self, mut meta: NdFrameMeta, pixels: &[u8]) -> Result<NdFrameMeta, String> {
        if pixels.len() > self.slot_cap {
            return Err(format!("frame bytes {} exceed slot_cap {}", pixels.len(), self.slot_cap));
        }
        let hdr = self.header();
        let active = hdr.active_slot.load(Ordering::Acquire);
        let target = if active == 0 { 1 } else { 0 };
        meta.slot_idx = target;
        meta.data_len = pixels.len() as u32;
        let off = self.slot_offset(target);
        unsafe {
            ptr::copy_nonoverlapping(
                &meta as *const NdFrameMeta as *const u8,
                self.map.ptr.add(off),
                size_of::<NdFrameMeta>(),
            );
            ptr::copy_nonoverlapping(
                pixels.as_ptr(),
                self.map.ptr.add(off + size_of::<NdFrameMeta>()),
                pixels.len(),
            );
        }
        hdr.active_slot.store(target, Ordering::Release);
        hdr.write_seq.fetch_add(1, Ordering::Release);
        Ok(meta)
    }

    /// Pin active slot for zero-copy read; caller gets `(meta, &[u8])` slice valid until released.
    pub fn read_active<R>(&self, f: impl FnOnce(NdFrameMeta, &[u8]) -> R) -> Option<R> {
        let hdr = self.header();
        if hdr.write_seq.load(Ordering::Acquire) == 0 {
            return None;
        }
        let slot = hdr.active_slot.load(Ordering::Acquire).min(1);
        hdr.reader_slot.store(slot, Ordering::Release);
        let off = self.slot_offset(slot);
        let res = unsafe {
            let mut meta = NdFrameMeta::default();
            ptr::copy_nonoverlapping(
                self.map.ptr.add(off),
                &mut meta as *mut NdFrameMeta as *mut u8,
                size_of::<NdFrameMeta>(),
            );
            let len = (meta.data_len as usize).min(self.slot_cap);
            let slice = std::slice::from_raw_parts(self.map.ptr.add(off + size_of::<NdFrameMeta>()), len);
            f(meta, slice)
        };
        hdr.reader_slot.store(u32::MAX, Ordering::Release);
        Some(res)
    }

    #[allow(dead_code)]
    pub fn read_inspect<R>(&self, f: impl FnOnce(NdInspectMeta, &[u8]) -> R) -> R {
        unsafe {
            let mut meta = NdInspectMeta::default();
            ptr::copy_nonoverlapping(
                self.map.ptr.add(self.inspect_offset),
                &mut meta as *mut NdInspectMeta as *mut u8,
                size_of::<NdInspectMeta>(),
            );
            let len = (meta.data_len as usize).min(self.inspect_cap);
            let slice = std::slice::from_raw_parts(
                self.map.ptr.add(self.inspect_offset + size_of::<NdInspectMeta>()),
                len,
            );
            f(meta, slice)
        }
    }
}

pub struct PcmRingShm {
    map: MappedShm,
    pub name: String,
    pub capacity: usize,
}

impl PcmRingShm {
    pub fn create(name: &str, capacity: usize, sample_rate: u32) -> Result<Self, String> {
        if !capacity.is_power_of_two() || capacity < 4096 {
            return Err("PCM ring capacity must be power-of-two >= 4096".into());
        }
        let (map, created) = MappedShm::create_or_attach(name, size_of::<NdShmPcmHeader>() + capacity)?;
        let hdr = unsafe { &mut *(map.ptr as *mut NdShmPcmHeader) };
        if created || hdr.magic != NDPC_MAGIC || hdr.version != 2 {
            hdr.magic = NDPC_MAGIC;
            hdr.version = 2;
            hdr.sample_rate = sample_rate;
            hdr.channels = 1;
            hdr.format = 1; // s16le
            hdr.capacity_bytes = capacity as u32;
            hdr.reserved0 = 0;
            hdr.write_pos = AtomicU64::new(0);
            hdr.read_pos = AtomicU64::new(0);
            hdr.generation = AtomicU64::new(1);
        }
        Ok(Self { map, name: name.to_string(), capacity })
    }

    fn header(&self) -> &NdShmPcmHeader {
        unsafe { &*(self.map.ptr as *const NdShmPcmHeader) }
    }

    pub fn generation(&self) -> u64 {
        self.header().generation.load(Ordering::Acquire)
    }

    /// Write raw PCM bytes without base64 or JSON; returns `(bytes_written, generation)`.
    pub fn push(&self, pcm: &[u8]) -> (usize, u64) {
        let hdr = self.header();
        let gen = hdr.generation.load(Ordering::Acquire);
        let wp = hdr.write_pos.load(Ordering::Relaxed);
        let rp = hdr.read_pos.load(Ordering::Acquire);
        let free = self.capacity.saturating_sub((wp - rp) as usize);
        let n = pcm.len().min(free);
        if n == 0 {
            return (0, gen);
        }
        let mask = self.capacity - 1;
        let idx = (wp as usize) & mask;
        let first = n.min(self.capacity - idx);
        unsafe {
            let base = self.map.ptr.add(size_of::<NdShmPcmHeader>());
            ptr::copy_nonoverlapping(pcm.as_ptr(), base.add(idx), first);
            if n > first {
                ptr::copy_nonoverlapping(pcm.as_ptr().add(first), base, n - first);
            }
        }
        hdr.write_pos.store(wp + n as u64, Ordering::Release);
        (n, gen)
    }

    /// Read available raw PCM bytes into `out`.
    pub fn pop(&self, out: &mut Vec<u8>, max_bytes: usize) -> (usize, u64) {
        let hdr = self.header();
        let gen = hdr.generation.load(Ordering::Acquire);
        let wp = hdr.write_pos.load(Ordering::Acquire);
        let rp = hdr.read_pos.load(Ordering::Relaxed);
        let avail = ((wp - rp) as usize).min(max_bytes);
        if avail == 0 {
            return (0, gen);
        }
        let mask = self.capacity - 1;
        let idx = (rp as usize) & mask;
        let first = avail.min(self.capacity - idx);
        out.clear();
        out.reserve(avail);
        unsafe {
            let base = self.map.ptr.add(size_of::<NdShmPcmHeader>());
            out.extend_from_slice(std::slice::from_raw_parts(base.add(idx), first));
            if avail > first {
                out.extend_from_slice(std::slice::from_raw_parts(base, avail - first));
            }
        }
        hdr.read_pos.store(rp + avail as u64, Ordering::Release);
        (avail, gen)
    }

    /// Instant <1 us barge-in flush: bumps generation and discards unread PCM.
    pub fn flush_barge_in(&self) -> u64 {
        let hdr = self.header();
        let wp = hdr.write_pos.load(Ordering::Acquire);
        hdr.read_pos.store(wp, Ordering::Release);
        hdr.generation.fetch_add(1, Ordering::AcqRel) + 1
    }
}
