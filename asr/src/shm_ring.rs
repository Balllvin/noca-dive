//! POSIX shared-memory SPSC audio PCM ring matching `NdShmPcmHeader` (64 B, magic "NDPC", v2).

use crate::binproto::{PCM_FMT_F32LE, PCM_FMT_S16LE};
use std::ffi::CString;
use std::sync::atomic::{AtomicU64, Ordering};

pub const NDPC_MAGIC: u32 = 0x4E44_5043; // "NDPC"
pub const NDPC_VERSION: u32 = 2;
pub const SHM_HEADER_LEN: usize = 64;
pub const DEFAULT_RING_BYTES: usize = 1_048_576; // 1 MiB power-of-two

pub struct ShmPcmConsumer {
    name: CString,
    ptr: *mut u8,
    total_len: usize,
    capacity: usize,
    format: u16,
    last_gen: u64,
    owner: bool,
    byte_scratch: Vec<u8>,
}

unsafe impl Send for ShmPcmConsumer {}

impl ShmPcmConsumer {
    /// Creates (or opens if already existing) a `0600` POSIX SHM ring at `name` (`< 31` bytes on Darwin).
    pub fn open_or_create(name: &str, sample_rate: u32, format: u16) -> Result<Self, String> {
        if !name.starts_with('/') || name.len() >= 31 {
            return Err(format!(
                "invalid SHM ring name '{name}': must start with '/' and be < 31 bytes on macOS"
            ));
        }
        if format != PCM_FMT_S16LE && format != PCM_FMT_F32LE {
            return Err(format!("unsupported SHM PCM format {format}"));
        }
        let cname = CString::new(name).map_err(|_| "SHM name contains NUL byte".to_owned())?;
        let mut owner = false;
        let mut fd = unsafe {
            libc::shm_open(
                cname.as_ptr(),
                libc::O_RDWR | libc::O_CREAT | libc::O_EXCL,
                0o600 as libc::c_uint,
            )
        };
        if fd >= 0 {
            owner = true;
        } else {
            fd = unsafe { libc::shm_open(cname.as_ptr(), libc::O_RDWR, 0o600 as libc::c_uint) };
            if fd < 0 {
                return Err(format!(
                    "shm_open('{name}') failed: {}",
                    std::io::Error::last_os_error()
                ));
            }
        }

        let total_len = SHM_HEADER_LEN + DEFAULT_RING_BYTES;
        if owner {
            let rc = unsafe { libc::ftruncate(fd, total_len as libc::off_t) };
            if rc != 0 {
                let err = std::io::Error::last_os_error();
                unsafe {
                    libc::close(fd);
                    libc::shm_unlink(cname.as_ptr());
                }
                return Err(format!("ftruncate('{name}') failed: {err}"));
            }
        }

        let ptr = unsafe {
            libc::mmap(
                std::ptr::null_mut(),
                total_len,
                libc::PROT_READ | libc::PROT_WRITE,
                libc::MAP_SHARED,
                fd,
                0,
            )
        };
        unsafe { libc::close(fd) };
        if ptr == libc::MAP_FAILED {
            let err = std::io::Error::last_os_error();
            if owner {
                unsafe { libc::shm_unlink(cname.as_ptr()) };
            }
            return Err(format!("mmap('{name}') failed: {err}"));
        }
        let base = ptr.cast::<u8>();

        if owner {
            unsafe {
                std::ptr::write_bytes(base, 0, SHM_HEADER_LEN);
                std::ptr::copy_nonoverlapping(NDPC_MAGIC.to_le_bytes().as_ptr(), base, 4);
                std::ptr::copy_nonoverlapping(NDPC_VERSION.to_le_bytes().as_ptr(), base.add(4), 4);
                std::ptr::copy_nonoverlapping(sample_rate.to_le_bytes().as_ptr(), base.add(8), 4);
                std::ptr::copy_nonoverlapping(1u16.to_le_bytes().as_ptr(), base.add(12), 2);
                std::ptr::copy_nonoverlapping(format.to_le_bytes().as_ptr(), base.add(14), 2);
                std::ptr::copy_nonoverlapping(
                    (DEFAULT_RING_BYTES as u32).to_le_bytes().as_ptr(),
                    base.add(16),
                    4,
                );
            }
            return Ok(Self {
                name: cname,
                ptr: base,
                total_len,
                capacity: DEFAULT_RING_BYTES,
                format,
                last_gen: 0,
                owner,
                byte_scratch: Vec::with_capacity(16_384),
            });
        }

        // Validate existing producer header.
        let hdr = unsafe { std::slice::from_raw_parts(base, SHM_HEADER_LEN) };
        let magic = u32::from_le_bytes(hdr[0..4].try_into().unwrap());
        let ver = u32::from_le_bytes(hdr[4..8].try_into().unwrap());
        let cap = u32::from_le_bytes(hdr[16..20].try_into().unwrap()) as usize;
        let fmt = u16::from_le_bytes(hdr[14..16].try_into().unwrap());
        if magic != NDPC_MAGIC || ver != NDPC_VERSION || !cap.is_power_of_two() || cap > DEFAULT_RING_BYTES {
            unsafe { libc::munmap(ptr, total_len) };
            return Err(format!(
                "invalid NDPC SHM header on '{name}': magic=0x{magic:08x} ver={ver} cap={cap}"
            ));
        }
        let generation = unsafe { (*base.add(40).cast::<AtomicU64>()).load(Ordering::Acquire) };
        Ok(Self {
            name: cname,
            ptr: base,
            total_len,
            capacity: cap,
            format: fmt,
            last_gen: generation,
            owner,
            byte_scratch: Vec::with_capacity(16_384),
        })
    }

    /// Zero-alloc drain into caller-supplied `out: &mut Vec<f32>`. Returns number of decoded samples.
    pub fn drain_into(&mut self, out: &mut Vec<f32>) -> usize {
        out.clear();
        let (write_pos_ptr, read_pos_ptr, gen_ptr) = unsafe {
            (
                self.ptr.add(24).cast::<AtomicU64>(),
                self.ptr.add(32).cast::<AtomicU64>(),
                self.ptr.add(40).cast::<AtomicU64>(),
            )
        };
        let generation = unsafe { (*gen_ptr).load(Ordering::Acquire) };
        let wp = unsafe { (*write_pos_ptr).load(Ordering::Acquire) };
        if generation != self.last_gen {
            self.last_gen = generation;
            unsafe { (*read_pos_ptr).store(wp, Ordering::Release) };
            return 0;
        }
        let mut rp = unsafe { (*read_pos_ptr).load(Ordering::Relaxed) };
        let avail = wp.saturating_sub(rp) as usize;
        if avail == 0 {
            return 0;
        }
        // If producer lapped us, snap forward cleanly rather than reading torn bytes.
        let avail = if avail > self.capacity {
            rp = wp - self.capacity as u64;
            self.capacity
        } else {
            avail
        };
        let frame_bytes = if self.format == PCM_FMT_F32LE { 4 } else { 2 };
        let readable = (avail / frame_bytes) * frame_bytes;
        if readable == 0 {
            return 0;
        }
        let mask = self.capacity - 1;
        let data_base = unsafe { self.ptr.add(SHM_HEADER_LEN) };
        self.byte_scratch.clear();
        self.byte_scratch.reserve(readable);
        let start = (rp as usize) & mask;
        let first = readable.min(self.capacity - start);
        unsafe {
            self.byte_scratch.extend_from_slice(std::slice::from_raw_parts(data_base.add(start), first));
            if first < readable {
                self.byte_scratch.extend_from_slice(std::slice::from_raw_parts(data_base, readable - first));
            }
            (*read_pos_ptr).store(rp + readable as u64, Ordering::Release);
        }
        match self.format {
            PCM_FMT_F32LE => {
                out.reserve(readable / 4);
                for c in self.byte_scratch.chunks_exact(4) {
                    out.push(f32::from_le_bytes([c[0], c[1], c[2], c[3]]).clamp(-1.0, 1.0));
                }
            }
            _ => {
                out.reserve(readable / 2);
                for c in self.byte_scratch.chunks_exact(2) {
                    out.push(i16::from_le_bytes([c[0], c[1]]) as f32 / 32768.0);
                }
            }
        }
        out.len()
    }
}

impl Drop for ShmPcmConsumer {
    fn drop(&mut self) {
        unsafe {
            libc::munmap(self.ptr.cast::<libc::c_void>(), self.total_len);
            if self.owner {
                libc::shm_unlink(self.name.as_ptr());
            }
        }
    }
}
