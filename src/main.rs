#![deny(clippy::unwrap_used, clippy::expect_used)]

#[cfg(not(target_os = "macos"))]
compile_error!("thermal-lpm targets macOS only");

use std::env;
use std::ffi::{CString, c_char, c_int, c_void};
use std::fmt;
use std::fs::{self, File, Permissions};
use std::io::{self, Write};
use std::mem::MaybeUninit;
use std::os::unix::ffi::OsStrExt;
use std::os::unix::fs::PermissionsExt;
use std::os::unix::io::AsRawFd;
use std::os::unix::net::UnixDatagram;
use std::path::{Path, PathBuf};
use std::process::Command;
use std::time::{SystemTime, UNIX_EPOCH};

// ============================================================================
// Configuration & CLI
// ============================================================================

const DEFAULT_DEBOUNCE_SEC: u64 = 45;
const DEFAULT_COOLDOWN_SEC: u64 = 120;
const DEFAULT_SOCKET_PATH: &str = "/var/run/thermal-lpm/control.sock";
const DEFAULT_STATE_PATH: &str = "/var/db/thermal-lpm.state";
/// macOS `admin` group GID (used to grant local admin users access to the root IPC socket).
const MACOS_ADMIN_GID: u32 = 80;

#[derive(Debug, Clone)]
struct Config {
    dry_run: bool,
    debounce_ms: u64,
    cooldown_ms: u64,
    socket_path: PathBuf,
    state_path: PathBuf,
}

impl Config {
    fn from_args() -> Result<Self, String> {
        let mut dry_run = false;
        let mut debounce_sec = DEFAULT_DEBOUNCE_SEC;
        let mut cooldown_sec = DEFAULT_COOLDOWN_SEC;
        let mut socket_path: Option<PathBuf> = None;
        let mut state_path = PathBuf::from(DEFAULT_STATE_PATH);

        let mut args = env::args().skip(1);
        while let Some(arg) = args.next() {
            match arg.as_str() {
                "--dry-run" => dry_run = true,
                "--debounce-sec" => {
                    let v = args.next().ok_or("Missing value for --debounce-sec")?;
                    debounce_sec = v.parse().map_err(|_| "Invalid --debounce-sec")?;
                }
                "--cooldown-sec" => {
                    let v = args.next().ok_or("Missing value for --cooldown-sec")?;
                    cooldown_sec = v.parse().map_err(|_| "Invalid --cooldown-sec")?;
                }
                "--socket" => {
                    let v = args.next().ok_or("Missing value for --socket")?;
                    socket_path = Some(PathBuf::from(v));
                }
                "--state-file" => {
                    let v = args.next().ok_or("Missing value for --state-file")?;
                    state_path = PathBuf::from(v);
                }
                "-h" | "--help" => {
                    return Err(
                        "Usage: thermal-lpm [--dry-run] [--debounce-sec N] [--cooldown-sec N] [--socket PATH] [--state-file PATH]"
                            .to_string(),
                    );
                }
                other => return Err(format!("Unknown argument: {other}")),
            }
        }

        let resolved_socket = socket_path.unwrap_or_else(|| {
            if dry_run {
                PathBuf::from(format!("/tmp/thermal-lpm-dryrun-{}/control.sock", sys::euid()))
            } else {
                PathBuf::from(DEFAULT_SOCKET_PATH)
            }
        });

        Ok(Self {
            dry_run,
            debounce_ms: debounce_sec.saturating_mul(1_000),
            cooldown_ms: cooldown_sec.saturating_mul(1_000),
            socket_path: resolved_socket,
            state_path,
        })
    }
}

// ============================================================================
// Logging
// ============================================================================

fn utc_timestamp() -> String {
    let secs = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_secs();
    let sec = secs % 60;
    let min = (secs / 60) % 60;
    let hour = (secs / 3600) % 24;
    let days = (secs / 86400) as i64;
    let z = days + 719468;
    let era = (if z >= 0 { z } else { z - 146096 }) / 146097;
    let doe = (z - era * 146097) as u32;
    let yoe = (doe - doe / 1460 + doe / 36524 - doe / 146096) / 365;
    let mut y = yoe as i64 + era * 400;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153;
    let d = doy - (153 * mp + 2) / 5 + 1;
    let m = if mp < 10 { mp + 3 } else { mp - 9 };
    if m <= 2 {
        y += 1;
    }
    format!("{y:04}-{m:02}-{d:02} {hour:02}:{min:02}:{sec:02} UTC")
}

macro_rules! log_info {
    ($($arg:tt)*) => {{
        eprintln!("[{}] {}", utc_timestamp(), format_args!($($arg)*));
    }};
}

// ============================================================================
// Darwin FFI & RAII Wrappers
// ============================================================================

mod sys {
    use super::*;

    pub const NOTIFY_STATUS_OK: u32 = 0;
    pub const NOTIFY_THERMAL: &[u8] = b"com.apple.system.thermalpressurelevel\0";
    // Unofficial Darwin notification (FB9742239); fires on active LPM transitions.
    pub const NOTIFY_LPM: &[u8] = b"com.apple.system.lowpowermode\0";

    pub const EVFILT_READ: i16 = -1;
    pub const EVFILT_SIGNAL: i16 = -6;
    pub const EVFILT_TIMER: i16 = -7;

    pub const EV_ADD: u16 = 0x0001;
    pub const EV_DELETE: u16 = 0x0002;
    pub const EV_ENABLE: u16 = 0x0004;
    pub const EV_ONESHOT: u16 = 0x0010;

    /// Darwin <sys/event.h>: allow XNU maximum timer coalescing for background work.
    pub const NOTE_BACKGROUND: u32 = 0x0000_0040;
    /// Darwin <sys/event.h>: timer continues advancing across system sleep.
    pub const NOTE_MACH_CONTINUOUS_TIME: u32 = 0x0000_0080;

    /// Darwin <time.h>: monotonic clock that advances across system sleep.
    const CLOCK_MONOTONIC_RAW: c_int = 4;

    pub const SIGINT: c_int = 2;
    pub const SIGTERM: c_int = 15;
    const SIG_IGN: usize = 1;

    /// Darwin <sys/fcntl.h>
    const F_SETFD: c_int = 2;
    const F_GETFL: c_int = 3;
    const F_SETFL: c_int = 4;
    const FD_CLOEXEC: c_int = 1;
    const O_NONBLOCK: c_int = 0x0004;

    #[repr(C)]
    #[derive(Clone, Copy, Debug)]
    pub struct Kevent {
        pub ident: usize,
        pub filter: i16,
        pub flags: u16,
        pub fflags: u32,
        pub data: isize,
        pub udata: *mut c_void,
    }

    #[link(name = "System")]
    unsafe extern "C" {
        fn notify_register_file_descriptor(
            name: *const c_char,
            notify_fd: *mut c_int,
            flags: c_int,
            out_token: *mut c_int,
        ) -> u32;
        fn notify_get_state(token: c_int, state64: *mut u64) -> u32;
        fn notify_cancel(token: c_int) -> u32;

        fn kqueue() -> c_int;
        fn kevent(
            kq: c_int,
            changelist: *const Kevent,
            nchanges: c_int,
            eventlist: *mut Kevent,
            nevents: c_int,
            timeout: *const c_void,
        ) -> c_int;

        fn signal(sig: c_int, handler: usize) -> usize;
        fn fcntl(fd: c_int, cmd: c_int, ...) -> c_int;
        fn read(fd: c_int, buf: *mut c_void, count: usize) -> isize;
        fn close(fd: c_int) -> c_int;
        fn chown(path: *const c_char, owner: u32, group: u32) -> c_int;
        fn geteuid() -> u32;
        fn clock_gettime_nsec_np(clock_id: c_int) -> u64;
        fn sysctlbyname(
            name: *const c_char,
            oldp: *mut c_void,
            oldlenp: *mut usize,
            newp: *const c_void,
            newlen: usize,
        ) -> c_int;
    }

    pub fn euid() -> u32 {
        unsafe { geteuid() }
    }

    pub fn is_root() -> bool {
        euid() == 0
    }

    pub fn ignore_signal(sig: c_int) {
        unsafe {
            signal(sig, SIG_IGN);
        }
    }

    pub fn set_cloexec(fd: c_int) -> io::Result<()> {
        if unsafe { fcntl(fd, F_SETFD, FD_CLOEXEC) } < 0 {
            return Err(io::Error::last_os_error());
        }
        Ok(())
    }

    pub fn set_nonblock(fd: c_int) -> io::Result<()> {
        let flags = unsafe { fcntl(fd, F_GETFL) };
        if flags < 0 {
            return Err(io::Error::last_os_error());
        }
        if unsafe { fcntl(fd, F_SETFL, flags | O_NONBLOCK) } < 0 {
            return Err(io::Error::last_os_error());
        }
        Ok(())
    }

    fn set_group(path: &Path, gid: u32) {
        if let Ok(c_path) = CString::new(path.as_os_str().as_bytes()) {
            // u32::MAX == (uid_t)-1 leaves the owner unchanged.
            let _ = unsafe { chown(c_path.as_ptr(), u32::MAX, gid) };
        }
    }

    /// Monotonic milliseconds that continue advancing while the MacBook sleeps.
    pub fn continuous_now_ms() -> u64 {
        unsafe { clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW) / 1_000_000 }
    }

    /// Unique UUID generated by XNU on every macOS boot (invalidates pre-reboot state).
    pub fn boot_session_uuid() -> Option<String> {
        let key = b"kern.bootsessionuuid\0";
        let mut buf = [0u8; 64];
        let mut len = buf.len();
        let rc = unsafe {
            sysctlbyname(
                key.as_ptr().cast::<c_char>(),
                buf.as_mut_ptr().cast::<c_void>(),
                &mut len,
                std::ptr::null(),
                0,
            )
        };
        if rc != 0 || len == 0 {
            return None;
        }
        let end = buf[..len].iter().position(|&b| b == 0).unwrap_or(len);
        std::str::from_utf8(&buf[..end]).ok().map(str::to_owned)
    }

    /// RAII wrapper for a `notifyd` file-descriptor subscription.
    /// `notify_cancel` owns and closes the underlying fd — never call `close(fd)`.
    pub struct NotifySub {
        fd: c_int,
        token: c_int,
    }

    impl NotifySub {
        pub fn register(key: &[u8]) -> io::Result<Self> {
            let mut fd: c_int = -1;
            let mut token: c_int = 0;
            let status = unsafe {
                notify_register_file_descriptor(
                    key.as_ptr().cast::<c_char>(),
                    &mut fd,
                    0,
                    &mut token,
                )
            };
            if status != NOTIFY_STATUS_OK || fd < 0 {
                return Err(io::Error::other(format!(
                    "notify_register_file_descriptor failed with status {status}"
                )));
            }
            if let Err(e) = set_cloexec(fd).and_then(|()| set_nonblock(fd)) {
                unsafe { notify_cancel(token) };
                return Err(e);
            }
            Ok(Self { fd, token })
        }

        pub fn fd(&self) -> c_int {
            self.fd
        }

        /// Drains all queued notification tokens until `WouldBlock`. Returns `Ok(false)` on EOF.
        pub fn drain(&self) -> io::Result<bool> {
            let mut buf = [0u8; 64];
            loop {
                let n = unsafe { read(self.fd, buf.as_mut_ptr().cast::<c_void>(), buf.len()) };
                if n > 0 {
                    continue;
                }
                if n == 0 {
                    return Ok(false);
                }
                let err = io::Error::last_os_error();
                match err.kind() {
                    io::ErrorKind::WouldBlock => return Ok(true),
                    io::ErrorKind::Interrupted => continue,
                    _ => return Err(err),
                }
            }
        }

        pub fn state(&self) -> io::Result<u64> {
            let mut val: u64 = 0;
            let status = unsafe { notify_get_state(self.token, &mut val) };
            if status != NOTIFY_STATUS_OK {
                return Err(io::Error::other(format!(
                    "notify_get_state failed with status {status}"
                )));
            }
            Ok(val)
        }
    }

    impl Drop for NotifySub {
        fn drop(&mut self) {
            unsafe {
                notify_cancel(self.token);
            }
        }
    }

    /// RAII wrapper for a Darwin `kqueue` descriptor.
    pub struct Kqueue(c_int);

    impl Kqueue {
        pub fn new() -> io::Result<Self> {
            let fd = unsafe { kqueue() };
            if fd < 0 {
                return Err(io::Error::last_os_error());
            }
            if let Err(e) = set_cloexec(fd) {
                unsafe { close(fd) };
                return Err(e);
            }
            Ok(Self(fd))
        }

        pub fn register_read(&self, fd: c_int) -> io::Result<()> {
            self.apply_change(Kevent {
                ident: fd as usize,
                filter: EVFILT_READ,
                flags: EV_ADD | EV_ENABLE,
                fflags: 0,
                data: 0,
                udata: std::ptr::null_mut(),
            })
        }

        pub fn register_signal(&self, sig: c_int) -> io::Result<()> {
            self.apply_change(Kevent {
                ident: sig as usize,
                filter: EVFILT_SIGNAL,
                flags: EV_ADD | EV_ENABLE,
                fflags: 0,
                data: 0,
                udata: std::ptr::null_mut(),
            })
        }

        pub fn arm_continuous_timer(&self, id: usize, delay_ms: u64) -> io::Result<()> {
            let clamped = delay_ms.min(isize::MAX as u64) as isize;
            self.apply_change(Kevent {
                ident: id,
                filter: EVFILT_TIMER,
                flags: EV_ADD | EV_ENABLE | EV_ONESHOT,
                fflags: NOTE_MACH_CONTINUOUS_TIME | NOTE_BACKGROUND,
                data: clamped,
                udata: std::ptr::null_mut(),
            })
        }

        pub fn cancel_timer(&self, id: usize) {
            // Ignoring ENOENT: cancelling an already-fired/unarmed timer is benign.
            let _ = self.apply_change(Kevent {
                ident: id,
                filter: EVFILT_TIMER,
                flags: EV_DELETE,
                fflags: 0,
                data: 0,
                udata: std::ptr::null_mut(),
            });
        }

        fn apply_change(&self, ev: Kevent) -> io::Result<()> {
            let rc = unsafe {
                kevent(
                    self.0,
                    &ev,
                    1,
                    std::ptr::null_mut(),
                    0,
                    std::ptr::null(),
                )
            };
            if rc < 0 {
                Err(io::Error::last_os_error())
            } else {
                Ok(())
            }
        }

        /// Blocks indefinitely with zero timer wakeups until the kernel delivers an event.
        pub fn wait_event(&self) -> io::Result<Kevent> {
            let mut ev = MaybeUninit::<Kevent>::uninit();
            loop {
                let n = unsafe {
                    kevent(
                        self.0,
                        std::ptr::null(),
                        0,
                        ev.as_mut_ptr(),
                        1,
                        std::ptr::null(),
                    )
                };
                if n < 0 {
                    let err = io::Error::last_os_error();
                    if err.kind() == io::ErrorKind::Interrupted {
                        continue;
                    }
                    return Err(err);
                }
                if n > 0 {
                    return Ok(unsafe { ev.assume_init() });
                }
            }
        }
    }

    impl Drop for Kqueue {
        fn drop(&mut self) {
            unsafe {
                close(self.0);
            }
        }
    }

    /// RAII wrapper for the non-blocking `SOCK_DGRAM` IPC socket.
    /// Access control is enforced at the Darwin VFS layer via parent directory permissions.
    pub struct IpcSocket {
        socket: UnixDatagram,
        path: PathBuf,
    }

    impl IpcSocket {
        pub fn bind(path: &Path, dry_run: bool) -> io::Result<Self> {
            let (dir_mode, sock_mode) = if dry_run {
                (0o700, 0o600)
            } else {
                (0o750, 0o660)
            };

            if let Some(parent) = path.parent() {
                fs::create_dir_all(parent)?;
                fs::set_permissions(parent, Permissions::from_mode(dir_mode))?;
                if !dry_run && is_root() {
                    set_group(parent, MACOS_ADMIN_GID);
                }
            }

            let _ = fs::remove_file(path);
            let socket = UnixDatagram::bind(path)?;
            socket.set_nonblocking(true)?;
            fs::set_permissions(path, Permissions::from_mode(sock_mode))?;
            if !dry_run && is_root() {
                set_group(path, MACOS_ADMIN_GID);
            }

            Ok(Self {
                socket,
                path: path.to_path_buf(),
            })
        }

        pub fn fd(&self) -> c_int {
            self.socket.as_raw_fd()
        }

        pub fn inner(&self) -> &UnixDatagram {
            &self.socket
        }
    }

    impl Drop for IpcSocket {
        fn drop(&mut self) {
            let _ = fs::remove_file(&self.path);
        }
    }
}

// ============================================================================
// Power Profile Mask, pmset & Crash-Safe State Persistence
// ============================================================================

#[derive(Clone, Copy, PartialEq, Eq, Default)]
pub struct ProfileMask(u8);

impl ProfileMask {
    pub const NONE: Self = Self(0);
    pub const BATTERY: Self = Self(1 << 0);
    pub const AC: Self = Self(1 << 1);
    pub const ALL: Self = Self(Self::BATTERY.0 | Self::AC.0);

    pub const fn from_bits(bits: u8) -> Self {
        Self(bits & Self::ALL.0)
    }

    pub const fn bits(self) -> u8 {
        self.0
    }

    pub const fn is_empty(self) -> bool {
        self.0 == 0
    }

    pub const fn contains(self, other: Self) -> bool {
        (self.0 & other.0) == other.0
    }

    pub const fn union(self, other: Self) -> Self {
        Self(self.0 | other.0)
    }

    pub const fn intersection(self, other: Self) -> Self {
        Self(self.0 & other.0)
    }

    pub const fn difference(self, other: Self) -> Self {
        Self(self.0 & !other.0)
    }
}

impl fmt::Display for ProfileMask {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match *self {
            Self::NONE => f.write_str("none"),
            Self::BATTERY => f.write_str("battery"),
            Self::AC => f.write_str("ac"),
            _ => f.write_str("battery+ac"),
        }
    }
}

impl fmt::Debug for ProfileMask {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        fmt::Display::fmt(self, f)
    }
}

fn parse_pmset_custom(output: &str) -> ProfileMask {
    let mut mask = ProfileMask::NONE;
    let mut section = "";

    for line in output.lines() {
        let trimmed = line.trim();
        if trimmed.starts_with("Battery Power:") {
            section = "battery";
        } else if trimmed.starts_with("AC Power:") {
            section = "ac";
        } else {
            let mut tokens = trimmed.split_whitespace();
            if tokens.next() == Some("lowpowermode") && tokens.next() == Some("1") {
                match section {
                    "battery" => mask = mask.union(ProfileMask::BATTERY),
                    "ac" => mask = mask.union(ProfileMask::AC),
                    _ => {}
                }
            }
        }
    }
    mask
}

fn query_pmset_lpm() -> io::Result<ProfileMask> {
    let out = Command::new("/usr/bin/pmset")
        .env_clear()
        .args(["-g", "custom"])
        .output()?;
    if !out.status.success() {
        return Err(io::Error::other(format!(
            "pmset -g custom exited with {}",
            out.status
        )));
    }
    Ok(parse_pmset_custom(&String::from_utf8_lossy(&out.stdout)))
}

fn query_pmset_or_log() -> Option<ProfileMask> {
    match query_pmset_lpm() {
        Ok(mask) => Some(mask),
        Err(e) => {
            log_info!("pmset query failed; skipping mutation (fail-closed): {e}");
            None
        }
    }
}

/// Applies Low Power Mode synchronously. Returns `true` if all targeted calls succeeded.
fn apply_pmset_lpm(profiles: ProfileMask, enable: bool, dry_run: bool) -> bool {
    if profiles.is_empty() {
        return true;
    }
    let val = if enable { "1" } else { "0" };
    let targets = [
        (profiles.contains(ProfileMask::BATTERY), "-b"),
        (profiles.contains(ProfileMask::AC), "-c"),
    ];

    let mut all_ok = true;
    for (active, flag) in targets {
        if !active {
            continue;
        }
        if dry_run {
            log_info!("[dry-run] would run: /usr/bin/pmset {flag} lowpowermode {val}");
            continue;
        }
        match Command::new("/usr/bin/pmset")
            .env_clear()
            .args([flag, "lowpowermode", val])
            .status()
        {
            Ok(s) if s.success() => log_info!("pmset {flag} lowpowermode {val}"),
            Ok(s) => {
                log_info!("pmset {flag} lowpowermode {val} failed: {s}");
                all_ok = false;
            }
            Err(e) => {
                log_info!("failed to spawn pmset ({flag}): {e}");
                all_ok = false;
            }
        }
    }
    all_ok
}

/// Loads daemon-owned profiles from a prior crash in the *same* macOS boot session.
fn load_crash_recovery_state(path: &Path, current_boot: Option<&str>) -> ProfileMask {
    let Ok(content) = fs::read_to_string(path) else {
        return ProfileMask::NONE;
    };
    let mut file_boot = None;
    let mut owned = ProfileMask::NONE;

    for line in content.lines() {
        if let Some(v) = line.strip_prefix("boot=") {
            file_boot = Some(v.trim());
        } else if let Some(v) = line.strip_prefix("owned=") {
            if let Ok(bits) = v.trim().parse::<u8>() {
                owned = ProfileMask::from_bits(bits);
            }
        }
    }

    match (current_boot, file_boot) {
        (Some(cur), Some(saved)) if cur == saved => owned,
        _ => {
            let _ = fs::remove_file(path);
            ProfileMask::NONE
        }
    }
}

/// Atomically persists daemon-owned profiles via temp-file + fsync + rename.
fn persist_owned_state(path: &Path, boot_uuid: Option<&str>, owned: ProfileMask, dry_run: bool) {
    if dry_run {
        return;
    }
    if owned.is_empty() {
        let _ = fs::remove_file(path);
        return;
    }
    let tmp_path = path.with_extension("tmp");
    let boot = boot_uuid.unwrap_or("unknown");
    let payload = format!("boot={boot}\nowned={}\n", owned.bits());

    let write_res = (|| -> io::Result<()> {
        let mut f = File::create(&tmp_path)?;
        f.write_all(payload.as_bytes())?;
        f.sync_all()?;
        fs::rename(&tmp_path, path)?;
        Ok(())
    })();

    if let Err(e) = write_res {
        log_info!("Failed to persist state file {}: {e}", path.display());
        let _ = fs::remove_file(&tmp_path);
    }
}

// ============================================================================
// Sans-I/O Functional Core (Closed State Machine)
// ============================================================================

mod core {
    use super::ProfileMask;
    use std::fmt;

    #[derive(Debug, Clone, Copy, PartialEq, Eq)]
    pub enum TimerId {
        Debounce = 1,
        Cooldown = 2,
        Snooze = 3,
    }

    impl TimerId {
        pub fn from_ident(ident: usize) -> Option<Self> {
            match ident {
                1 => Some(Self::Debounce),
                2 => Some(Self::Cooldown),
                3 => Some(Self::Snooze),
                _ => None,
            }
        }
    }

    #[derive(Debug, Clone, Copy, PartialEq, Eq)]
    pub enum Phase {
        Idle,
        Debouncing,
        Throttled { owned: ProfileMask },
        CoolingDown { owned: ProfileMask },
        Snoozed { until_ms: u64 },
    }

    impl fmt::Display for Phase {
        fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
            match self {
                Self::Idle => f.write_str("idle"),
                Self::Debouncing => f.write_str("debouncing"),
                Self::Throttled { .. } => f.write_str("throttled"),
                Self::CoolingDown { .. } => f.write_str("cooling_down"),
                Self::Snoozed { .. } => f.write_str("snoozed"),
            }
        }
    }

    #[derive(Debug, Clone, Copy, PartialEq, Eq)]
    pub enum Event {
        ThermalChanged {
            level: u64,
            current_pmset: ProfileMask,
        },
        TimerFired {
            id: TimerId,
            current_pmset: ProfileMask,
        },
        ExternalLpmChanged {
            current_pmset: ProfileMask,
        },
        SnoozeRequested {
            duration_ms: u64,
            now_ms: u64,
        },
        ResumeRequested {
            current_pmset: ProfileMask,
        },
        Shutdown,
    }

    #[derive(Debug, Clone, PartialEq, Eq)]
    pub enum Action {
        ArmTimer { id: TimerId, delay_ms: u64 },
        CancelTimer(TimerId),
        SetLpm { profiles: ProfileMask, enable: bool },
        PersistOwned(ProfileMask),
        Log(String),
    }

    pub struct Controller {
        phase: Phase,
        pressure: u64,
        debounce_ms: u64,
        cooldown_ms: u64,
    }

    impl Controller {
        pub fn new(debounce_ms: u64, cooldown_ms: u64, recovered_owned: ProfileMask) -> Self {
            let phase = if recovered_owned.is_empty() {
                Phase::Idle
            } else {
                Phase::Throttled {
                    owned: recovered_owned,
                }
            };
            Self {
                phase,
                pressure: 0,
                debounce_ms,
                cooldown_ms,
            }
        }

        pub fn phase(&self) -> Phase {
            self.phase
        }

        pub fn pressure(&self) -> u64 {
            self.pressure
        }

        pub fn owned_profiles(&self) -> ProfileMask {
            match self.phase {
                Phase::Throttled { owned } | Phase::CoolingDown { owned } => owned,
                _ => ProfileMask::NONE,
            }
        }

        pub fn snooze_remaining_sec(&self, now_ms: u64) -> u64 {
            match self.phase {
                Phase::Snoozed { until_ms } => until_ms.saturating_sub(now_ms) / 1_000,
                _ => 0,
            }
        }

        pub fn handle(&mut self, event: Event) -> Vec<Action> {
            let mut actions = Vec::new();
            match event {
                Event::ThermalChanged {
                    level,
                    current_pmset,
                } => {
                    let prev = self.pressure;
                    self.pressure = level;
                    if prev != level {
                        actions.push(Action::Log(format!(
                            "Thermal pressure: [{prev}] {} -> [{level}] {}",
                            describe_pressure(prev),
                            describe_pressure(level),
                        )));
                    }
                    self.evaluate_thermal(current_pmset, &mut actions);
                }

                Event::TimerFired { id, current_pmset } => match (id, self.phase) {
                    (TimerId::Debounce, Phase::Debouncing) => {
                        if self.pressure >= 1 {
                            self.engage_throttle(current_pmset, &mut actions);
                        } else {
                            self.phase = Phase::Idle;
                        }
                    }
                    (TimerId::Cooldown, Phase::CoolingDown { owned }) => {
                        if self.pressure == 0 {
                            self.release_throttle(owned, &mut actions);
                            self.phase = Phase::Idle;
                        } else {
                            self.phase = Phase::Throttled { owned };
                        }
                    }
                    (TimerId::Snooze, Phase::Snoozed { .. }) => {
                        actions.push(Action::Log("Snooze expired; resuming thermal control".into()));
                        self.phase = Phase::Idle;
                        self.evaluate_thermal(current_pmset, &mut actions);
                    }
                    _ => {}
                },

                Event::ExternalLpmChanged { current_pmset } => {
                    // Synchronous pmset execution means our own writes are already reflected
                    // in `current_pmset` before kevent re-enters; any missing owned bit is a
                    // genuine user override.
                    match self.phase {
                        Phase::Idle => {
                            self.evaluate_thermal(current_pmset, &mut actions);
                        }
                        Phase::Throttled { owned } => {
                            let still_owned = owned.intersection(current_pmset);
                            if still_owned != owned {
                                actions.push(Action::Log(format!(
                                    "User manually disabled LPM; releasing ownership ({owned} -> {still_owned})"
                                )));
                                actions.push(Action::PersistOwned(still_owned));
                                self.phase = if still_owned.is_empty() {
                                    Phase::Idle
                                } else {
                                    Phase::Throttled { owned: still_owned }
                                };
                            }
                        }
                        Phase::CoolingDown { owned } => {
                            let still_owned = owned.intersection(current_pmset);
                            if still_owned != owned {
                                actions.push(Action::Log(format!(
                                    "User manually disabled LPM during cooldown ({owned} -> {still_owned})"
                                )));
                                actions.push(Action::PersistOwned(still_owned));
                                if still_owned.is_empty() {
                                    actions.push(Action::CancelTimer(TimerId::Cooldown));
                                    self.phase = Phase::Idle;
                                } else {
                                    self.phase = Phase::CoolingDown { owned: still_owned };
                                }
                            }
                        }
                        Phase::Debouncing if ProfileMask::ALL.difference(current_pmset).is_empty() => {
                            actions.push(Action::CancelTimer(TimerId::Debounce));
                            self.phase = Phase::Idle;
                            actions.push(Action::Log(
                                "User enabled LPM on all profiles during debounce; cancelling timer".into(),
                            ));
                        }
                        Phase::Debouncing | Phase::Snoozed { .. } => {}
                    }
                }

                Event::SnoozeRequested {
                    duration_ms,
                    now_ms,
                } => {
                    match self.phase {
                        Phase::Debouncing => {
                            actions.push(Action::CancelTimer(TimerId::Debounce));
                        }
                        Phase::Throttled { owned } => {
                            self.release_throttle(owned, &mut actions);
                        }
                        Phase::CoolingDown { owned } => {
                            actions.push(Action::CancelTimer(TimerId::Cooldown));
                            self.release_throttle(owned, &mut actions);
                        }
                        Phase::Snoozed { .. } => {
                            actions.push(Action::CancelTimer(TimerId::Snooze));
                        }
                        Phase::Idle => {}
                    }
                    self.phase = Phase::Snoozed {
                        until_ms: now_ms.saturating_add(duration_ms),
                    };
                    actions.push(Action::ArmTimer {
                        id: TimerId::Snooze,
                        delay_ms: duration_ms,
                    });
                    actions.push(Action::Log(format!(
                        "Snoozed thermal LPM control for {}s",
                        duration_ms / 1_000
                    )));
                }

                Event::ResumeRequested { current_pmset } => {
                    if let Phase::Snoozed { .. } = self.phase {
                        actions.push(Action::CancelTimer(TimerId::Snooze));
                        actions.push(Action::Log("Snooze cleared; resuming thermal control".into()));
                        self.phase = Phase::Idle;
                        self.evaluate_thermal(current_pmset, &mut actions);
                    }
                }

                Event::Shutdown => match self.phase {
                    Phase::Throttled { owned } | Phase::CoolingDown { owned } => {
                        self.release_throttle(owned, &mut actions);
                        self.phase = Phase::Idle;
                    }
                    _ => {}
                },
            }
            actions
        }

        fn evaluate_thermal(&mut self, current_pmset: ProfileMask, actions: &mut Vec<Action>) {
            match self.phase {
                Phase::Snoozed { .. } => {}
                // In evaluate_thermal -> Phase::Idle:
                Phase::Idle => {
                    if self.pressure == 0 {
                        return;
                    }
                    if ProfileMask::ALL.difference(current_pmset).is_empty() {
                        actions.push(Action::Log(
                            "User already has LPM enabled on all profiles; no action needed".into(),
                        ));
                        return;
                    }
                    if self.pressure >= 2 || self.debounce_ms == 0 {
                        self.engage_throttle(current_pmset, actions);
                    } else {
                        self.phase = Phase::Debouncing;
                        actions.push(Action::ArmTimer {
                            id: TimerId::Debounce,
                            delay_ms: self.debounce_ms,
                        });
                        actions.push(Action::Log(format!(
                            "Level 1 detected; debouncing for {}s before enabling LPM",
                            self.debounce_ms / 1_000
                        )));
                    }
                },
                Phase::Debouncing => {
                    if self.pressure >= 2 {
                        actions.push(Action::CancelTimer(TimerId::Debounce));
                        self.engage_throttle(current_pmset, actions);
                    } else if self.pressure == 0 {
                        actions.push(Action::CancelTimer(TimerId::Debounce));
                        self.phase = Phase::Idle;
                        actions.push(Action::Log("Burst subsided before debounce elapsed".into()));
                    }
                }
                Phase::Throttled { owned } => {
                    if self.pressure == 0 {
                        if self.cooldown_ms == 0 {
                            self.release_throttle(owned, actions);
                            self.phase = Phase::Idle;
                        } else {
                            self.phase = Phase::CoolingDown { owned };
                            actions.push(Action::ArmTimer {
                                id: TimerId::Cooldown,
                                delay_ms: self.cooldown_ms,
                            });
                            actions.push(Action::Log(format!(
                                "Thermal nominal; arming {}s continuous cooldown",
                                self.cooldown_ms / 1_000
                            )));
                        }
                    }
                }
                Phase::CoolingDown { owned } => {
                    if self.pressure >= 1 {
                        actions.push(Action::CancelTimer(TimerId::Cooldown));
                        self.phase = Phase::Throttled { owned };
                        actions.push(Action::Log(
                            "Thermal pressure returned; cancelled cooldown".into(),
                        ));
                    }
                }
            }
        }

        fn engage_throttle(&mut self, current_pmset: ProfileMask, actions: &mut Vec<Action>) {
            let to_own = ProfileMask::ALL.difference(current_pmset);
            if to_own.is_empty() {
                actions.push(Action::Log(
                    "User already has LPM enabled on all profiles; no action needed".into(),
                ));
                self.phase = Phase::Idle;
                return;
            }
            self.phase = Phase::Throttled { owned: to_own };
            // Write-ahead: persist ownership BEFORE mutating pmset so SIGKILL stays recoverable.
            actions.push(Action::PersistOwned(to_own));
            actions.push(Action::SetLpm {
                profiles: to_own,
                enable: true,
            });
        }

        fn release_throttle(&mut self, owned: ProfileMask, actions: &mut Vec<Action>) {
            actions.push(Action::SetLpm {
                profiles: owned,
                enable: false,
            });
            actions.push(Action::PersistOwned(ProfileMask::NONE));
        }
    }

    pub fn describe_pressure(level: u64) -> &'static str {
        match level {
            0 => "Nominal",
            1 => "Moderate",
            2 => "Heavy",
            3 => "Trapping",
            4 => "Sleeping",
            _ => "Unknown",
        }
    }
}

// ============================================================================
// Imperative Shell (Event Loop & Action Executor)
// ============================================================================

fn execute_actions(
    actions: Vec<core::Action>,
    kq: &sys::Kqueue,
    cfg: &Config,
    boot_uuid: Option<&str>,
) {
    let mut disable_failed = false;

    for action in actions {
        match action {
            core::Action::ArmTimer { id, delay_ms } => {
                if let Err(e) = kq.arm_continuous_timer(id as usize, delay_ms) {
                    log_info!("Failed to arm timer {:?}: {e}", id);
                }
            }
            core::Action::CancelTimer(id) => {
                kq.cancel_timer(id as usize);
            }
            core::Action::SetLpm { profiles, enable } => {
                let ok = apply_pmset_lpm(profiles, enable, cfg.dry_run);
                if !enable && !ok {
                    disable_failed = true;
                }
            }
            core::Action::PersistOwned(owned) => {
                if owned.is_empty() && disable_failed {
                    log_info!("Keeping state file intact because disabling LPM failed");
                } else {
                    persist_owned_state(&cfg.state_path, boot_uuid, owned, cfg.dry_run);
                }
            }
            core::Action::Log(msg) => {
                log_info!("{msg}");
            }
        }
    }
}

fn handle_ipc_datagrams(
    ipc: &sys::IpcSocket,
    ctrl: &mut core::Controller,
    kq: &sys::Kqueue,
    cfg: &Config,
    boot_uuid: Option<&str>,
) {
    let mut buf = [0u8; 64];
    loop {
        match ipc.inner().recv_from(&mut buf) {
            Ok((len, addr)) => {
                let raw = String::from_utf8_lossy(&buf[..len]);
                let mut parts = raw.trim().split_whitespace();
                let now_ms = sys::continuous_now_ms();

                let reply = match parts.next() {
                    Some("snooze") => {
                        let secs = parts
                            .next()
                            .and_then(|s| s.parse::<u64>().ok())
                            .unwrap_or(3_600)
                            .clamp(60, 86_400);
                        let actions = ctrl.handle(core::Event::SnoozeRequested {
                            duration_ms: secs * 1_000,
                            now_ms,
                        });
                        execute_actions(actions, kq, cfg, boot_uuid);
                        format!("ok snoozed {secs}s\n")
                    }
                    Some("resume") => {
                        if let Some(pmset) = query_pmset_or_log() {
                            let actions = ctrl.handle(core::Event::ResumeRequested {
                                current_pmset: pmset,
                            });
                            execute_actions(actions, kq, cfg, boot_uuid);
                            "ok resumed\n".to_string()
                        } else {
                            "err pmset unavailable\n".to_string()
                        }
                    }
                    Some("status") => {
                        format!(
                            "phase={} pressure={} owned={} snooze_remaining_sec={} dry_run={}\n",
                            ctrl.phase(),
                            ctrl.pressure(),
                            ctrl.owned_profiles(),
                            ctrl.snooze_remaining_sec(now_ms),
                            cfg.dry_run
                        )
                    }
                    _ => "err commands: snooze [secs] | resume | status\n".to_string(),
                };

                if let Some(peer) = addr.as_pathname() {
                    let _ = ipc.inner().send_to(reply.as_bytes(), peer);
                }
            }
            Err(e) if e.kind() == io::ErrorKind::WouldBlock => break,
            Err(e) => {
                log_info!("IPC recv_from error: {e}");
                break;
            }
        }
    }
}

fn run(cfg: Config) -> io::Result<()> {
    if !cfg.dry_run && !sys::is_root() {
        return Err(io::Error::new(
            io::ErrorKind::PermissionDenied,
            "Must run as root (or pass --dry-run to observe without mutating pmset)",
        ));
    }

    // Ignore termination signals so kqueue catches them synchronously without EINTR.
    sys::ignore_signal(sys::SIGTERM);
    sys::ignore_signal(sys::SIGINT);

    let thermal_sub = sys::NotifySub::register(sys::NOTIFY_THERMAL)?;
    let lpm_sub = sys::NotifySub::register(sys::NOTIFY_LPM)?;
    let ipc = sys::IpcSocket::bind(&cfg.socket_path, cfg.dry_run)?;
    let kq = sys::Kqueue::new()?;

    kq.register_read(thermal_sub.fd())?;
    kq.register_read(lpm_sub.fd())?;
    kq.register_read(ipc.fd())?;
    kq.register_signal(sys::SIGTERM)?;
    kq.register_signal(sys::SIGINT)?;

    let boot_uuid = sys::boot_session_uuid();
    let recovered = if cfg.dry_run {
        ProfileMask::NONE
    } else {
        load_crash_recovery_state(&cfg.state_path, boot_uuid.as_deref())
    };
    if !recovered.is_empty() {
        log_info!("Recovered daemon-owned LPM profiles from prior crash: {recovered}");
    }

    let mut ctrl = core::Controller::new(cfg.debounce_ms, cfg.cooldown_ms, recovered);
    let initial_pressure = thermal_sub.state().unwrap_or(0);

    log_info!(
        "Started (dry_run={}, debounce={}s, cooldown={}s, socket={}, initial_pressure=[{}] {})",
        cfg.dry_run,
        cfg.debounce_ms / 1_000,
        cfg.cooldown_ms / 1_000,
        cfg.socket_path.display(),
        initial_pressure,
        core::describe_pressure(initial_pressure),
    );

    if let Some(initial_pmset) = query_pmset_or_log() {
        let init_actions = ctrl.handle(core::Event::ThermalChanged {
            level: initial_pressure,
            current_pmset: initial_pmset,
        });
        execute_actions(init_actions, &kq, &cfg, boot_uuid.as_deref());
    }

    loop {
        let ev = kq.wait_event()?;

        if ev.filter == sys::EVFILT_SIGNAL {
            log_info!("Received signal {}; shutting down cleanly...", ev.ident);
            break;
        }

        if ev.filter == sys::EVFILT_TIMER {
            if let Some(id) = core::TimerId::from_ident(ev.ident) {
                if let Some(pmset) = query_pmset_or_log() {
                    let actions = ctrl.handle(core::Event::TimerFired {
                        id,
                        current_pmset: pmset,
                    });
                    execute_actions(actions, &kq, &cfg, boot_uuid.as_deref());
                }
            }
            continue;
        }

        if ev.filter == sys::EVFILT_READ {
            if ev.ident == thermal_sub.fd() as usize {
                if !thermal_sub.drain()? {
                    log_info!("Thermal notification pipe closed unexpectedly");
                    break;
                }
                if let Ok(level) = thermal_sub.state() {
                    if let Some(pmset) = query_pmset_or_log() {
                        let actions = ctrl.handle(core::Event::ThermalChanged {
                            level,
                            current_pmset: pmset,
                        });
                        execute_actions(actions, &kq, &cfg, boot_uuid.as_deref());
                    }
                }
            } else if ev.ident == lpm_sub.fd() as usize {
                if !lpm_sub.drain()? {
                    log_info!("LPM notification pipe closed unexpectedly");
                    break;
                }
                if let Some(pmset) = query_pmset_or_log() {
                    let actions = ctrl.handle(core::Event::ExternalLpmChanged {
                        current_pmset: pmset,
                    });
                    execute_actions(actions, &kq, &cfg, boot_uuid.as_deref());
                }
            } else if ev.ident == ipc.fd() as usize {
                handle_ipc_datagrams(&ipc, &mut ctrl, &kq, &cfg, boot_uuid.as_deref());
            }
        }
    }

    let shutdown_actions = ctrl.handle(core::Event::Shutdown);
    execute_actions(shutdown_actions, &kq, &cfg, boot_uuid.as_deref());
    log_info!("Terminated cleanly.");
    Ok(())
}

fn main() {
    let cfg = match Config::from_args() {
        Ok(c) => c,
        Err(msg) => {
            eprintln!("{msg}");
            std::process::exit(if msg.starts_with("Usage:") { 0 } else { 2 });
        }
    };
    if let Err(e) = run(cfg) {
        log_info!("Fatal error: {e}");
        std::process::exit(1);
    }
}

// ============================================================================
// Deterministic Unit Tests (SPEC-002 Acceptance Suite)
// ============================================================================

#[cfg(test)]
#[allow(clippy::unwrap_used, clippy::expect_used)]
mod tests {
    use super::core::*;
    use super::{ProfileMask, parse_pmset_custom};

    #[test]
    fn parses_pmset_custom_with_whitespace_padding() {
        let sample = "\
Battery Power:
 lidwake              1
 lowpowermode         1
AC Power:
 lidwake              1
 lowpowermode         0
";
        assert_eq!(parse_pmset_custom(sample), ProfileMask::BATTERY);
    }

    #[test]
    fn short_level_1_burst_does_not_enable_lpm() {
        let mut ctrl = Controller::new(45_000, 120_000, ProfileMask::NONE);

        let a1 = ctrl.handle(Event::ThermalChanged {
            level: 1,
            current_pmset: ProfileMask::NONE,
        });
        assert_eq!(ctrl.phase(), Phase::Debouncing);
        assert!(a1.contains(&Action::ArmTimer {
            id: TimerId::Debounce,
            delay_ms: 45_000
        }));

        let a2 = ctrl.handle(Event::ThermalChanged {
            level: 0,
            current_pmset: ProfileMask::NONE,
        });
        assert_eq!(ctrl.phase(), Phase::Idle);
        assert!(a2.contains(&Action::CancelTimer(TimerId::Debounce)));
    }

    #[test]
    fn sustained_level_1_respects_user_battery_lpm_and_cools_down() {
        let mut ctrl = Controller::new(45_000, 120_000, ProfileMask::NONE);

        ctrl.handle(Event::ThermalChanged {
            level: 1,
            current_pmset: ProfileMask::BATTERY,
        });

        let a = ctrl.handle(Event::TimerFired {
            id: TimerId::Debounce,
            current_pmset: ProfileMask::BATTERY,
        });
        assert_eq!(ctrl.phase(), Phase::Throttled { owned: ProfileMask::AC });
        assert!(a.contains(&Action::SetLpm {
            profiles: ProfileMask::AC,
            enable: true
        }));

        let a = ctrl.handle(Event::ThermalChanged {
            level: 0,
            current_pmset: ProfileMask::ALL,
        });
        assert_eq!(
            ctrl.phase(),
            Phase::CoolingDown {
                owned: ProfileMask::AC
            }
        );
        assert!(a.contains(&Action::ArmTimer {
            id: TimerId::Cooldown,
            delay_ms: 120_000
        }));

        let a = ctrl.handle(Event::TimerFired {
            id: TimerId::Cooldown,
            current_pmset: ProfileMask::ALL,
        });
        assert_eq!(ctrl.phase(), Phase::Idle);
        assert!(a.contains(&Action::SetLpm {
            profiles: ProfileMask::AC,
            enable: false
        }));
    }

    #[test]
    fn engage_throttle_persists_write_ahead_before_mutating_pmset() {
        let mut ctrl = Controller::new(45_000, 120_000, ProfileMask::NONE);
        let actions = ctrl.handle(Event::ThermalChanged {
            level: 2,
            current_pmset: ProfileMask::NONE,
        });
        assert_eq!(
            ctrl.phase(),
            Phase::Throttled {
                owned: ProfileMask::ALL
            }
        );

        let persist_idx = actions
            .iter()
            .position(|a| *a == Action::PersistOwned(ProfileMask::ALL))
            .expect("PersistOwned must be emitted");
        let set_lpm_idx = actions
            .iter()
            .position(|a| {
                *a == Action::SetLpm {
                    profiles: ProfileMask::ALL,
                    enable: true,
                }
            })
            .expect("SetLpm(true) must be emitted");

        assert!(
            persist_idx < set_lpm_idx,
            "Write-ahead invariant violated: PersistOwned ({persist_idx}) must precede SetLpm ({set_lpm_idx})"
        );
    }

    #[test]
    fn external_lpm_echo_is_noop_and_immediate_user_disable_yields() {
        let mut ctrl = Controller::new(0, 120_000, ProfileMask::NONE);
        ctrl.handle(Event::ThermalChanged {
            level: 2,
            current_pmset: ProfileMask::NONE,
        });

        // Synchronous pmset already wrote ALL -> echo sees ALL -> no-op.
        let echo_actions = ctrl.handle(Event::ExternalLpmChanged {
            current_pmset: ProfileMask::ALL,
        });
        assert!(echo_actions.is_empty());
        assert_eq!(
            ctrl.phase(),
            Phase::Throttled {
                owned: ProfileMask::ALL
            }
        );

        // User disables LPM 100ms later -> daemon yields immediately (no blind window).
        let override_actions = ctrl.handle(Event::ExternalLpmChanged {
            current_pmset: ProfileMask::NONE,
        });
        assert_eq!(ctrl.phase(), Phase::Idle);
        assert!(override_actions.contains(&Action::PersistOwned(ProfileMask::NONE)));
    }

    #[test]
    fn external_lpm_change_in_idle_re_evaluates_hot_state() {
        // Case 1: Level 2 while user already has LPM on all profiles -> stays Idle.
        let mut ctrl = Controller::new(45_000, 120_000, ProfileMask::NONE);
        ctrl.handle(Event::ThermalChanged {
            level: 2,
            current_pmset: ProfileMask::ALL,
        });
        assert_eq!(ctrl.phase(), Phase::Idle);

        // User turns LPM off while still at Level 2 -> daemon takes over immediately.
        let a = ctrl.handle(Event::ExternalLpmChanged {
            current_pmset: ProfileMask::NONE,
        });
        assert_eq!(
            ctrl.phase(),
            Phase::Throttled {
                owned: ProfileMask::ALL
            }
        );
        assert!(a.contains(&Action::SetLpm {
            profiles: ProfileMask::ALL,
            enable: true
        }));

        // Case 2: Level 1 while user has LPM on all profiles -> stays Idle, then debounces on disable.
        let mut ctrl2 = Controller::new(45_000, 120_000, ProfileMask::NONE);
        ctrl2.handle(Event::ThermalChanged {
            level: 1,
            current_pmset: ProfileMask::ALL,
        });
        assert_eq!(ctrl2.phase(), Phase::Idle);

        let a2 = ctrl2.handle(Event::ExternalLpmChanged {
            current_pmset: ProfileMask::NONE,
        });
        assert_eq!(ctrl2.phase(), Phase::Debouncing);
        assert!(a2.contains(&Action::ArmTimer {
            id: TimerId::Debounce,
            delay_ms: 45_000
        }));
    }

    #[test]
    fn external_lpm_change_during_cooldown_revokes_partial_and_cancels_when_empty() {
        let mut ctrl = Controller::new(0, 120_000, ProfileMask::NONE);
        ctrl.handle(Event::ThermalChanged {
            level: 2,
            current_pmset: ProfileMask::NONE,
        });
        ctrl.handle(Event::ThermalChanged {
            level: 0,
            current_pmset: ProfileMask::ALL,
        });
        assert_eq!(
            ctrl.phase(),
            Phase::CoolingDown {
                owned: ProfileMask::ALL
            }
        );

        // User manually disables Battery LPM while AC remains owned.
        let a1 = ctrl.handle(Event::ExternalLpmChanged {
            current_pmset: ProfileMask::AC,
        });
        assert_eq!(
            ctrl.phase(),
            Phase::CoolingDown {
                owned: ProfileMask::AC
            }
        );
        assert!(a1.contains(&Action::PersistOwned(ProfileMask::AC)));
        assert!(!a1.contains(&Action::CancelTimer(TimerId::Cooldown)));

        // User manually disables AC LPM too -> cooldown cancels and returns to Idle.
        let a2 = ctrl.handle(Event::ExternalLpmChanged {
            current_pmset: ProfileMask::NONE,
        });
        assert_eq!(ctrl.phase(), Phase::Idle);
        assert!(a2.contains(&Action::PersistOwned(ProfileMask::NONE)));
        assert!(a2.contains(&Action::CancelTimer(TimerId::Cooldown)));
    }

    #[test]
    fn crash_recovery_transitions_cleanly_to_cooldown_at_nominal() {
        let mut ctrl = Controller::new(45_000, 120_000, ProfileMask::AC);
        assert_eq!(ctrl.phase(), Phase::Throttled { owned: ProfileMask::AC });

        // Boot/restart reports Level 0 -> enters cooldown to cleanly release recovered AC profile.
        let a = ctrl.handle(Event::ThermalChanged {
            level: 0,
            current_pmset: ProfileMask::AC,
        });
        assert_eq!(
            ctrl.phase(),
            Phase::CoolingDown {
                owned: ProfileMask::AC
            }
        );
        assert!(a.contains(&Action::ArmTimer {
            id: TimerId::Cooldown,
            delay_ms: 120_000
        }));
    }

    #[test]
    fn snooze_releases_lpm_tracks_remaining_time_and_reevaluates_on_expiry() {
        let mut ctrl = Controller::new(0, 120_000, ProfileMask::NONE);
        ctrl.handle(Event::ThermalChanged {
            level: 2,
            current_pmset: ProfileMask::NONE,
        });

        let a = ctrl.handle(Event::SnoozeRequested {
            duration_ms: 3_600_000,
            now_ms: 2_000,
        });
        assert_eq!(
            ctrl.phase(),
            Phase::Snoozed {
                until_ms: 3_602_000
            }
        );
        assert_eq!(ctrl.snooze_remaining_sec(1_802_000), 1_800);
        assert!(a.contains(&Action::SetLpm {
            profiles: ProfileMask::ALL,
            enable: false
        }));

        // Snooze expires while still at Level 2 -> re-engages immediately.
        let a = ctrl.handle(Event::TimerFired {
            id: TimerId::Snooze,
            current_pmset: ProfileMask::NONE,
        });
        assert_eq!(
            ctrl.phase(),
            Phase::Throttled {
                owned: ProfileMask::ALL
            }
        );
        assert!(a.contains(&Action::SetLpm {
            profiles: ProfileMask::ALL,
            enable: true
        }));
    }
}