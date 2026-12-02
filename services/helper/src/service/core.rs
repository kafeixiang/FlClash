use crate::service::logs::{lock_surviving_poison, log_message};
use crate::service::protocol::StopDecision;
use sha2::{Digest, Sha256};
use std::collections::VecDeque;
use std::fs::{File, OpenOptions};
use std::io::{BufRead, BufReader, Error, Read, Write};
#[cfg(windows)]
use std::os::windows::fs::OpenOptionsExt;
#[cfg(windows)]
use std::os::windows::io::AsRawHandle;
use std::path::{Path, PathBuf};
use std::process::{Child, Command, ExitStatus, Stdio};
use std::sync::Mutex;
use std::thread;
use std::time::{Duration, Instant};
#[cfg(windows)]
use windows_sys::Win32::Foundation::{CloseHandle, HANDLE};
#[cfg(windows)]
use windows_sys::Win32::Storage::FileSystem::FILE_SHARE_READ;
#[cfg(windows)]
use windows_sys::Win32::System::JobObjects::{
    AssignProcessToJobObject, CreateJobObjectW, JobObjectExtendedLimitInformation,
    SetInformationJobObject, JOBOBJECT_EXTENDED_LIMIT_INFORMATION,
    JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE,
};

pub(super) const EXPECTED_CORE_SHA256: &str = env!("CORE_SHA256");
const CORE_EXIT_TIMEOUT: Duration = Duration::from_millis(1500);
const CORE_GRACEFUL_EXIT_TIMEOUT: Duration = Duration::from_millis(3000);
const CORE_EXIT_POLL_INTERVAL: Duration = Duration::from_millis(20);
const MAX_CANCELLED_SESSIONS: usize = 8;

pub(super) static MANAGED_CORE: Mutex<CoreManager> = Mutex::new(CoreManager::new());

pub(super) struct CoreManager<P = Child, J = CoreJob> {
    next_op_id: u64,
    shutting_down: bool,
    cancelled_sessions: VecDeque<String>,
    slot: CoreSlot<P, J>,
}

impl<P, J> CoreManager<P, J> {
    pub(super) const fn new() -> Self {
        Self {
            next_op_id: 1,
            shutting_down: false,
            cancelled_sessions: VecDeque::new(),
            slot: CoreSlot::Idle,
        }
    }

    fn record_cancelled(&mut self, session_id: &str) {
        if self.cancelled_sessions.iter().any(|id| id == session_id) {
            return;
        }
        if self.cancelled_sessions.len() >= MAX_CANCELLED_SESSIONS {
            self.cancelled_sessions.pop_front();
        }
        self.cancelled_sessions.push_back(session_id.to_string());
    }

    fn take_cancelled(&mut self, session_id: &str) -> bool {
        if let Some(pos) = self
            .cancelled_sessions
            .iter()
            .position(|id| id == session_id)
        {
            self.cancelled_sessions.remove(pos);
            true
        } else {
            false
        }
    }

    fn is_verifying(&self, op_id: u64) -> bool {
        !self.shutting_down
            && matches!(&self.slot, CoreSlot::Verifying { op_id: current, .. } if *current == op_id)
    }

    fn is_spawning_active(&self, op_id: u64) -> bool {
        !self.shutting_down
            && matches!(
                &self.slot,
                CoreSlot::Spawning { op_id: current, cancelled: false, .. } if *current == op_id
            )
    }

    fn clear_in_flight(&mut self, op_id: u64) {
        if matches!(
            &self.slot,
            CoreSlot::Verifying { op_id: current, .. } | CoreSlot::Spawning { op_id: current, .. }
            if *current == op_id
        ) {
            self.slot = CoreSlot::Idle;
        }
    }
}

impl<P: CoreProcess, J> CoreManager<P, J> {
    fn cancel_slot(&mut self, fail_on_spawning: bool) -> Result<StopDecision, Error> {
        match std::mem::replace(&mut self.slot, CoreSlot::Idle) {
            CoreSlot::Idle | CoreSlot::Verifying { .. } => Ok(StopDecision::NotRunning),
            CoreSlot::Spawning {
                op_id, session_id, ..
            } => {
                self.slot = CoreSlot::Spawning {
                    op_id,
                    session_id,
                    cancelled: true,
                };
                if fail_on_spawning {
                    Err(Error::other(
                        "Core start is in progress; cancellation requested",
                    ))
                } else {
                    Ok(StopDecision::NotRunning)
                }
            }
            CoreSlot::Running(core) => {
                retire_core(&mut self.slot, core)?;
                Ok(StopDecision::Stop)
            }
        }
    }
}

enum CoreSlot<P = Child, J = CoreJob> {
    Idle,
    Verifying {
        op_id: u64,
        session_id: String,
    },
    Spawning {
        op_id: u64,
        session_id: String,
        cancelled: bool,
    },
    Running(ManagedCore<P, J>),
}

impl<P, J> CoreSlot<P, J> {
    fn session_id(&self) -> Option<&str> {
        match self {
            Self::Idle => None,
            Self::Verifying { session_id, .. } | Self::Spawning { session_id, .. } => {
                Some(session_id.as_str())
            }
            Self::Running(core) => Some(core.session_id.as_str()),
        }
    }
}

/// The process a [`ManagedCore`] owns; tests stand in one whose exit they hold.
pub(super) trait CoreProcess {
    fn id(&self) -> u32;
    fn try_wait(&mut self) -> Result<Option<ExitStatus>, Error>;
    fn kill(&mut self) -> Result<(), Error>;
    fn request_exit(&mut self) -> bool;
}

impl CoreProcess for Child {
    fn id(&self) -> u32 {
        Child::id(self)
    }

    fn try_wait(&mut self) -> Result<Option<ExitStatus>, Error> {
        Child::try_wait(self)
    }

    fn kill(&mut self) -> Result<(), Error> {
        Child::kill(self)
    }

    /// Only the TUN device dies with the process; SIGTERM lets the Core remove
    /// the policy routes sing-tun installed for it.
    #[cfg(target_os = "linux")]
    fn request_exit(&mut self) -> bool {
        // SAFETY: the child is unreaped, so its pid cannot have been recycled.
        unsafe { libc::kill(self.id() as libc::pid_t, libc::SIGTERM) == 0 }
    }

    #[cfg(not(target_os = "linux"))]
    fn request_exit(&mut self) -> bool {
        false
    }
}

pub(super) struct ManagedCore<P = Child, J = CoreJob> {
    pub(super) op_id: u64,
    pub(super) session_id: String,
    pub(super) child: P,
    _job: Option<J>,
}

#[derive(Debug)]
pub(super) enum StartFailure {
    Release(Error),
    InProgress,
    Cancelled,
    Verification(Error),
    Launch(Error),
    Confine(Error),
}

fn retire_core<P: CoreProcess, J>(
    slot: &mut CoreSlot<P, J>,
    mut core: ManagedCore<P, J>,
) -> Result<(), Error> {
    match core.terminate() {
        Ok(()) => {
            *slot = CoreSlot::Idle;
            Ok(())
        }
        Err(error) => {
            *slot = CoreSlot::Running(core);
            Err(error)
        }
    }
}

struct VerifyingClaim<'a, P: CoreProcess, J>(&'a Mutex<CoreManager<P, J>>, u64);

impl<'a, P: CoreProcess, J> VerifyingClaim<'a, P, J> {
    fn reserve(
        manager: &'a Mutex<CoreManager<P, J>>,
        session_id: &str,
    ) -> Result<Self, StartFailure> {
        let mut guard = lock_surviving_poison(manager);
        if guard.shutting_down || guard.take_cancelled(session_id) {
            return Err(StartFailure::Cancelled);
        }
        match std::mem::replace(&mut guard.slot, CoreSlot::Idle) {
            slot @ (CoreSlot::Verifying { .. } | CoreSlot::Spawning { .. }) => {
                guard.slot = slot;
                return Err(StartFailure::InProgress);
            }
            CoreSlot::Running(core) => {
                retire_core(&mut guard.slot, core).map_err(StartFailure::Release)?;
            }
            CoreSlot::Idle => {}
        }
        let op_id = guard.next_op_id;
        guard.next_op_id += 1;
        guard.slot = CoreSlot::Verifying {
            op_id,
            session_id: session_id.to_string(),
        };
        Ok(Self(manager, op_id))
    }

    fn into_spawning<V>(
        self,
        verified: Result<V, Error>,
        session_id: &str,
    ) -> Result<(SpawningClaim<'a, P, J>, V), StartFailure> {
        let (manager, op_id) = (self.0, self.1);
        let mut guard = lock_surviving_poison(manager);
        let active = guard.is_verifying(op_id);
        std::mem::forget(self);
        if !active {
            return Err(StartFailure::Cancelled);
        }
        match verified {
            Ok(verified) => {
                guard.slot = CoreSlot::Spawning {
                    op_id,
                    session_id: session_id.to_string(),
                    cancelled: false,
                };
                Ok((SpawningClaim(manager, op_id), verified))
            }
            Err(error) => {
                guard.slot = CoreSlot::Idle;
                Err(StartFailure::Verification(error))
            }
        }
    }
}

impl<P: CoreProcess, J> Drop for VerifyingClaim<'_, P, J> {
    fn drop(&mut self) {
        lock_surviving_poison(self.0).clear_in_flight(self.1);
    }
}

struct SpawningClaim<'a, P: CoreProcess, J>(&'a Mutex<CoreManager<P, J>>, u64);

impl<'a, P: CoreProcess, J> SpawningClaim<'a, P, J> {
    fn into_owned<B: FnMut(&mut P) -> Result<J, Error>>(
        self,
        spawned: Result<P, Error>,
        session_id: String,
        bind: B,
    ) -> Result<OwnedSpawn<'a, P, J, B>, StartFailure> {
        let (manager, op_id) = (self.0, self.1);
        std::mem::forget(self);
        match spawned {
            Ok(child) => Ok(OwnedSpawn {
                manager,
                core: Some(ManagedCore {
                    op_id,
                    session_id,
                    child,
                    _job: None,
                }),
                bind,
            }),
            Err(error) => {
                let mut guard = lock_surviving_poison(manager);
                let active = guard.is_spawning_active(op_id);
                guard.clear_in_flight(op_id);
                Err(if active {
                    StartFailure::Launch(error)
                } else {
                    StartFailure::Cancelled
                })
            }
        }
    }
}

impl<P: CoreProcess, J> Drop for SpawningClaim<'_, P, J> {
    fn drop(&mut self) {
        lock_surviving_poison(self.0).clear_in_flight(self.1);
    }
}

struct OwnedSpawn<'a, P: CoreProcess, J, B: FnMut(&mut P) -> Result<J, Error>> {
    manager: &'a Mutex<CoreManager<P, J>>,
    core: Option<ManagedCore<P, J>>,
    bind: B,
}

impl<P: CoreProcess, J, B: FnMut(&mut P) -> Result<J, Error>> OwnedSpawn<'_, P, J, B> {
    fn commit(
        mut self,
        watch: impl FnOnce(&mut P, u64) -> Result<(), Error>,
        deliver: impl FnOnce(&mut P) -> Result<(), Error>,
    ) -> Result<u32, StartFailure> {
        let mut guard = lock_surviving_poison(self.manager);
        let op_id = self.core.as_ref().expect("core owned").op_id;
        if !guard.is_spawning_active(op_id) {
            let mut core = self.core.take().expect("core owned");
            core._job = (self.bind)(&mut core.child).ok();
            return match retire_core(&mut guard.slot, core) {
                Ok(()) => Err(StartFailure::Cancelled),
                Err(error) => Err(StartFailure::Release(error)),
            };
        }
        let result = {
            let core = self.core.as_mut().expect("core owned");
            prepare_core_with(
                &mut core.child,
                &mut self.bind,
                |c| watch(c, op_id),
                deliver,
            )
        };
        let mut core = self.core.take().expect("core owned");
        match result {
            Ok(job) => {
                let pid = core.child.id();
                core._job = Some(job);
                guard.slot = CoreSlot::Running(core);
                Ok(pid)
            }
            Err(error) => {
                let _ = retire_core(&mut guard.slot, core);
                Err(StartFailure::Confine(error))
            }
        }
    }
}

impl<P: CoreProcess, J, B: FnMut(&mut P) -> Result<J, Error>> Drop for OwnedSpawn<'_, P, J, B> {
    fn drop(&mut self) {
        let Some(mut core) = self.core.take() else {
            return;
        };
        if core._job.is_none() {
            core._job = (self.bind)(&mut core.child).ok();
        }
        let mut guard = lock_surviving_poison(self.manager);
        let _ = retire_core(&mut guard.slot, core);
    }
}

/// Releases any prior Core first, runs verification and spawn outside the lock,
/// then commits or retires the spawned Core under its start operation identity.
pub(super) fn start_managed_core<P: CoreProcess, J, V>(
    manager: &Mutex<CoreManager<P, J>>,
    session_id: String,
    verify: impl FnOnce() -> Result<V, Error>,
    spawn: impl FnOnce(V) -> Result<P, Error>,
    bind: impl FnMut(&mut P) -> Result<J, Error>,
    watch: impl FnOnce(&mut P, u64) -> Result<(), Error>,
    deliver: impl FnOnce(&mut P) -> Result<(), Error>,
) -> Result<u32, StartFailure> {
    let claim = VerifyingClaim::reserve(manager, &session_id)?;
    let (spawning, verified) = claim.into_spawning(verify(), &session_id)?;
    spawning
        .into_owned(spawn(verified), session_id, bind)?
        .commit(watch, deliver)
}

pub(super) fn stop_managed_core<P: CoreProcess, J>(
    manager: &Mutex<CoreManager<P, J>>,
    session_id: &str,
) -> Result<StopDecision, Error> {
    let mut guard = lock_surviving_poison(manager);
    match guard.slot.session_id() {
        None => {
            guard.record_cancelled(session_id);
            Ok(StopDecision::NotRunning)
        }
        Some(current) if current != session_id => Ok(StopDecision::SessionMismatch),
        Some(_) => guard.cancel_slot(true),
    }
}

impl<P: CoreProcess, J> ManagedCore<P, J> {
    fn terminate(&mut self) -> Result<(), Error> {
        if self.child.request_exit() && self.wait_for_exit(CORE_GRACEFUL_EXIT_TIMEOUT)? {
            return Ok(());
        }
        let _ = self.child.kill();
        if self.wait_for_exit(CORE_EXIT_TIMEOUT)? {
            return Ok(());
        }
        Err(Error::other("Core did not exit after termination"))
    }

    fn wait_for_exit(&mut self, timeout: Duration) -> Result<bool, Error> {
        let deadline = Instant::now() + timeout;
        loop {
            if self.child.try_wait()?.is_some() {
                return Ok(true);
            }
            if Instant::now() >= deadline {
                return Ok(false);
            }
            thread::sleep(CORE_EXIT_POLL_INTERVAL);
        }
    }
}

/// Unix needs nothing bound: the Helper's own service takes the Core down.
#[cfg(not(windows))]
pub(super) struct CoreJob;

#[cfg(not(windows))]
impl CoreJob {
    pub(super) fn bind(_: &Child) -> Result<Self, Error> {
        Ok(Self)
    }
}

/// Windows has no cgroup to take the Core down with a crashed Helper, so the
/// Core lives in a job that the kernel kills when the Helper's handle closes.
#[cfg(windows)]
pub(super) struct CoreJob(HANDLE);

// SAFETY: Windows kernel job handles are process-wide and safe to close from any thread.
#[cfg(windows)]
unsafe impl Send for CoreJob {}

#[cfg(windows)]
impl CoreJob {
    pub(super) fn bind(child: &Child) -> Result<Self, Error> {
        Self::bind_handle(child.as_raw_handle())
    }

    fn bind_handle(process: HANDLE) -> Result<Self, Error> {
        // SAFETY: plain kernel32 calls on handles this process owns; the job
        // handle is closed by Drop and the process handle stays with `child`.
        unsafe {
            let job = CreateJobObjectW(std::ptr::null(), std::ptr::null());
            if job.is_null() {
                return Err(Error::last_os_error());
            }
            let job = Self(job);
            let mut limits: JOBOBJECT_EXTENDED_LIMIT_INFORMATION = std::mem::zeroed();
            limits.BasicLimitInformation.LimitFlags = JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE;
            if SetInformationJobObject(
                job.0,
                JobObjectExtendedLimitInformation,
                &limits as *const _ as *const _,
                std::mem::size_of::<JOBOBJECT_EXTENDED_LIMIT_INFORMATION>() as u32,
            ) == 0
            {
                return Err(Error::last_os_error());
            }
            if AssignProcessToJobObject(job.0, process) == 0 {
                return Err(Error::last_os_error());
            }
            Ok(job)
        }
    }
}

#[cfg(windows)]
impl Drop for CoreJob {
    fn drop(&mut self) {
        // SAFETY: the handle came from CreateJobObjectW and is closed once.
        unsafe {
            CloseHandle(self.0);
        }
    }
}

pub(super) struct VerifiedCore {
    path: PathBuf,
    directory: PathBuf,
    _handle: File,
}

impl VerifiedCore {
    pub(super) fn open() -> Result<Self, Error> {
        let path = core_path()?;
        let directory = path
            .parent()
            .ok_or_else(|| Error::other("Core executable has no parent directory"))?
            .to_path_buf();
        let handle = open_verified_core(&path, EXPECTED_CORE_SHA256)?;
        Ok(Self {
            path,
            directory,
            _handle: handle,
        })
    }

    pub(super) fn spawn(&self, address: &str) -> Result<Child, Error> {
        let mut command = Command::new(&self.path);
        command
            .current_dir(&self.directory)
            .stdin(Stdio::piped())
            .stderr(Stdio::piped())
            .arg(address);
        #[cfg(target_os = "linux")]
        adopt_core_owner(&mut command)?;
        #[cfg(all(feature = "windows-service", target_os = "windows"))]
        home_owner::apply_home_owner_sid(&mut command, super::windows::core_owner_sid()?)?;
        command.spawn()
    }
}

pub(super) fn prepare_core_with<P, J>(
    child: &mut P,
    bind: impl FnOnce(&mut P) -> Result<J, Error>,
    watch: impl FnOnce(&mut P) -> Result<(), Error>,
    deliver: impl FnOnce(&mut P) -> Result<(), Error>,
) -> Result<J, Error> {
    let job = bind(child)?;
    watch(child)?;
    deliver(child)?;
    Ok(job)
}

pub(super) fn watch_output(child: &mut Child, op_id: u64) -> Result<(), Error> {
    let Some(stderr) = child.stderr.take() else {
        return Ok(());
    };
    thread::Builder::new()
        .name("core-output".to_string())
        .spawn(move || {
            for line in BufReader::new(stderr).lines() {
                match line {
                    Ok(output) => log_message(output),
                    Err(_) => break,
                }
            }
            reap_exited_core(op_id);
        })?;
    Ok(())
}

/// The session ID is the Core's IPC token: one line on its standard input, which
/// is then closed, so it never appears in the argument list or the environment.
pub(super) fn hand_over_session(child: &mut Child, session_id: &str) -> Result<(), Error> {
    let Some(mut stdin) = child.stdin.take() else {
        return Err(Error::other("Core has no standard input"));
    };
    writeln!(stdin, "{session_id}")
}

/// The Core hands files back to its real UID only when that differs from its
/// effective one, so the child needs a setuid Core's split credentials.
#[cfg(target_os = "linux")]
fn adopt_core_owner(command: &mut Command) -> Result<(), Error> {
    use std::os::unix::process::CommandExt;

    let (uid, gid) = super::linux::core_owner()?;
    // SAFETY: async-signal-safe calls touching only this child, before exec.
    unsafe {
        command.pre_exec(move || {
            if libc::setresgid(gid, 0, 0) != 0 || libc::setresuid(uid, 0, 0) != 0 {
                return Err(Error::last_os_error());
            }
            Ok(())
        });
    }
    Ok(())
}

/// LocalSystem has no real/effective UID split, so the elevated Windows Core
/// reads the owning user's SID from this variable when checking home ownership.
#[cfg(any(all(feature = "windows-service", target_os = "windows"), test))]
mod home_owner {
    use std::io::Error;
    use std::process::Command;

    pub(super) const HOME_OWNER_SID_ENV: &str = "CONCORD_HOME_OWNER_SID";

    pub(super) fn apply_home_owner_sid(
        command: &mut Command,
        owner_sid: &str,
    ) -> Result<(), Error> {
        if !crate::service::owner::is_valid_owner_sid(owner_sid) {
            return Err(Error::other("Core owner SID is invalid or disallowed"));
        }
        command.env(HOME_OWNER_SID_ENV, owner_sid);
        Ok(())
    }
}

fn core_path() -> Result<PathBuf, Error> {
    let helper_path = std::env::current_exe()?;
    let directory = helper_path
        .parent()
        .ok_or_else(|| Error::other("helper executable has no parent directory"))?;
    Ok(directory.join(env!("CORE_NAME")))
}

fn open_core(path: &Path) -> Result<File, Error> {
    let mut options = OpenOptions::new();
    options.read(true);
    #[cfg(windows)]
    options.share_mode(FILE_SHARE_READ);
    options.open(path)
}

fn sha256_file(file: &mut File) -> Result<String, Error> {
    let mut hasher = Sha256::new();
    let mut buffer = [0; 4096];

    loop {
        let bytes_read = file.read(&mut buffer)?;
        if bytes_read == 0 {
            break;
        }
        hasher.update(&buffer[..bytes_read]);
    }

    Ok(format!("{:x}", hasher.finalize()))
}

fn open_verified_core(path: &Path, expected_sha256: &str) -> Result<File, Error> {
    if expected_sha256.is_empty() {
        return Err(Error::other("expected Core SHA256 is empty"));
    }
    let mut core_file = open_core(path)?;
    if sha256_file(&mut core_file)? != expected_sha256 {
        return Err(Error::other("Core executable SHA256 mismatch"));
    }
    Ok(core_file)
}

pub(super) fn probe_helper_path() -> Result<PathBuf, Error> {
    open_core(&core_path()?)?;
    std::env::current_exe()
}

/// A Core whose app went away exits on its own, and stays a zombie until it is
/// waited on; without this nothing waits before the next start or stop.
pub(super) fn reap_exited_core(op_id: u64) {
    let deadline = Instant::now() + CORE_EXIT_TIMEOUT;
    loop {
        {
            let mut guard = lock_surviving_poison(&MANAGED_CORE);
            let CoreSlot::Running(core) = &mut guard.slot else {
                return;
            };
            if core.op_id != op_id {
                return;
            }
            match core.child.try_wait() {
                Ok(Some(status)) => {
                    log_message(format!("Core exited on its own: {status}"));
                    guard.slot = CoreSlot::Idle;
                    return;
                }
                Ok(None) => {}
                Err(_) => return,
            }
        }
        if Instant::now() >= deadline {
            return;
        }
        thread::sleep(CORE_EXIT_POLL_INTERVAL);
    }
}

pub(super) fn shutdown_managed_core<P: CoreProcess, J>(
    manager: &Mutex<CoreManager<P, J>>,
) -> Result<(), Error> {
    let mut guard = lock_surviving_poison(manager);
    guard.shutting_down = true;
    guard.cancel_slot(false).map(|_| ())
}

pub(super) fn ensure_core_sha256_configured() -> anyhow::Result<()> {
    if EXPECTED_CORE_SHA256.is_empty() {
        anyhow::bail!("expected Core SHA256 is empty");
    }
    Ok(())
}

pub(super) fn release_managed_core_on_shutdown() {
    if let Err(error) = shutdown_managed_core(&MANAGED_CORE) {
        log_message(format!(
            "Helper could not stop the managed Core on shutdown: {error}"
        ));
    }
}

#[cfg(test)]
pub(super) mod test_support {
    use super::*;

    static PROCESS_STATE: Mutex<()> = Mutex::new(());

    pub(in crate::service) fn lock_process_state() -> std::sync::MutexGuard<'static, ()> {
        PROCESS_STATE
            .lock()
            .unwrap_or_else(|error| error.into_inner())
    }

    pub(in crate::service) fn spawn_placeholder_core() -> Child {
        #[cfg(windows)]
        let mut command = {
            let mut command = Command::new("cmd");
            command.args(["/c", "exit"]);
            command
        };
        #[cfg(not(windows))]
        let mut command = Command::new("true");
        command
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .spawn()
            .expect("spawn placeholder Core")
    }

    pub(in crate::service) fn spawn_running_core() -> Child {
        #[cfg(windows)]
        let mut command = {
            let mut command = Command::new("ping");
            command.args(["-n", "60", "127.0.0.1"]);
            command
        };
        #[cfg(not(windows))]
        let mut command = {
            let mut command = Command::new("sleep");
            command.arg("60");
            command
        };
        command
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .spawn()
            .expect("spawn running Core")
    }

    pub(in crate::service) fn managed(session_id: &str, child: Child) -> ManagedCore {
        let job = CoreJob::bind(&child).expect("bind CoreJob");
        ManagedCore {
            op_id: 1,
            session_id: session_id.to_string(),
            child,
            _job: Some(job),
        }
    }

    pub(in crate::service) fn install_core(session_id: &str, child: Child) -> u64 {
        let mut guard = lock_surviving_poison(&MANAGED_CORE);
        guard.shutting_down = false;
        guard.cancelled_sessions.clear();
        let op_id = guard.next_op_id;
        guard.next_op_id += 1;
        let mut core = managed(session_id, child);
        core.op_id = op_id;
        guard.slot = CoreSlot::Running(core);
        op_id
    }

    pub(in crate::service) fn adopt_core(session_id: &str) -> u64 {
        install_core(session_id, spawn_running_core())
    }

    pub(in crate::service) fn is_idle(manager: &Mutex<CoreManager>) -> bool {
        matches!(lock_surviving_poison(manager).slot, CoreSlot::Idle)
    }

    pub(in crate::service) fn running_session(manager: &Mutex<CoreManager>) -> Option<String> {
        match &lock_surviving_poison(manager).slot {
            CoreSlot::Running(core) => Some(core.session_id.clone()),
            _ => None,
        }
    }

    pub(in crate::service) fn running_child_is_alive(manager: &Mutex<CoreManager>) -> bool {
        match &mut lock_surviving_poison(manager).slot {
            CoreSlot::Running(core) => core.child.try_wait().unwrap().is_none(),
            _ => false,
        }
    }

    pub(in crate::service) fn reset_global_core() {
        let mut guard = lock_surviving_poison(&MANAGED_CORE);
        guard.cancel_slot(false).unwrap();
        guard.shutting_down = false;
        guard.cancelled_sessions.clear();
    }
}

#[cfg(test)]
mod tests {
    use super::home_owner::{apply_home_owner_sid, HOME_OWNER_SID_ENV};
    use super::test_support::{
        adopt_core, install_core, is_idle, lock_process_state, managed, reset_global_core,
        running_child_is_alive, spawn_placeholder_core, spawn_running_core,
    };
    use super::*;
    use std::io::ErrorKind;
    use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
    use std::sync::{Arc, Barrier};

    const SESSION_A: &str = "0123456789abcdef0123456789abcdef";
    const SESSION_B: &str = "fedcba9876543210fedcba9876543210";

    #[derive(Clone)]
    struct HeldCore {
        exited: Arc<AtomicBool>,
        kills: Arc<AtomicUsize>,
    }

    impl HeldCore {
        fn new(exited: bool) -> (Self, Arc<AtomicBool>, Arc<AtomicUsize>) {
            let exited = Arc::new(AtomicBool::new(exited));
            let kills = Arc::new(AtomicUsize::new(0));
            (
                Self {
                    exited: exited.clone(),
                    kills: kills.clone(),
                },
                exited,
                kills,
            )
        }
    }

    impl CoreProcess for HeldCore {
        fn id(&self) -> u32 {
            42
        }

        fn try_wait(&mut self) -> Result<Option<ExitStatus>, Error> {
            Ok(self.exited.load(Ordering::SeqCst).then(ExitStatus::default))
        }

        fn kill(&mut self) -> Result<(), Error> {
            self.kills.fetch_add(1, Ordering::SeqCst);
            Ok(())
        }

        fn request_exit(&mut self) -> bool {
            false
        }
    }

    struct TrackedJob(Arc<AtomicBool>);

    impl Drop for TrackedJob {
        fn drop(&mut self) {
            self.0.store(true, Ordering::SeqCst);
        }
    }

    fn running_session_of<P, J>(manager: &Mutex<CoreManager<P, J>>) -> Option<String> {
        match &lock_surviving_poison(manager).slot {
            CoreSlot::Running(core) => Some(core.session_id.clone()),
            _ => None,
        }
    }

    fn is_idle_of<P, J>(manager: &Mutex<CoreManager<P, J>>) -> bool {
        matches!(lock_surviving_poison(manager).slot, CoreSlot::Idle)
    }

    #[cfg(unix)]
    fn is_pid_alive(pid: u32) -> bool {
        Command::new("kill")
            .args(["-0", &pid.to_string()])
            .stderr(Stdio::null())
            .status()
            .unwrap()
            .success()
    }

    #[cfg(unix)]
    fn spawn_closed_stdin_core() -> Child {
        let mut child = Command::new("sh")
            .args(["-c", "exec 0<&-; echo ready; exec sleep 60"])
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::null())
            .spawn()
            .expect("spawn closed-stdin shell core");
        let mut ready = String::new();
        BufReader::new(child.stdout.take().expect("piped stdout"))
            .read_line(&mut ready)
            .expect("read readiness");
        assert_eq!(ready, "ready\n");
        child
    }

    #[cfg(unix)]
    struct HeldChild {
        child: Child,
        allow_exit: Arc<AtomicBool>,
    }

    #[cfg(unix)]
    impl CoreProcess for HeldChild {
        fn id(&self) -> u32 {
            self.child.id()
        }

        fn try_wait(&mut self) -> Result<Option<ExitStatus>, Error> {
            if !self.allow_exit.load(Ordering::SeqCst) {
                return Ok(None);
            }
            self.child.try_wait()
        }

        fn kill(&mut self) -> Result<(), Error> {
            self.child.kill()
        }

        fn request_exit(&mut self) -> bool {
            false
        }
    }

    #[cfg(unix)]
    #[test]
    fn a_core_that_cannot_be_confined_is_stopped_before_it_is_given_up() {
        let _state = lock_process_state();
        let manager: Mutex<CoreManager<Child, CoreJob>> = Mutex::new(CoreManager::new());
        let mut pid = None;

        let started = start_managed_core(
            &manager,
            SESSION_A.to_string(),
            || Ok::<_, Error>(()),
            |()| {
                let child = spawn_running_core();
                pid = Some(child.id());
                Ok(child)
            },
            |_| Err(Error::other("no job")),
            |_, _| Ok(()),
            |_| Ok(()),
        );

        assert!(matches!(started, Err(StartFailure::Confine(_))));
        assert!(is_idle_of(&manager));
        assert!(
            !is_pid_alive(pid.unwrap()),
            "the unconfined Core must have exited and been reaped"
        );
    }

    #[test]
    fn an_unconfined_core_whose_exit_is_unconfirmed_holds_the_slot_until_its_stop() {
        let manager: Mutex<CoreManager<HeldCore, TrackedJob>> = Mutex::new(CoreManager::new());
        let (core, exited, _) = HeldCore::new(false);

        let started = start_managed_core(
            &manager,
            SESSION_A.to_string(),
            || Ok::<_, Error>(()),
            |()| Ok(core),
            |_| Err(Error::other("no job")),
            |_, _| unreachable!("watch must not run after bind fails"),
            |_| unreachable!("deliver must not run after bind fails"),
        );
        assert!(matches!(started, Err(StartFailure::Confine(_))));
        assert_eq!(running_session_of(&manager).as_deref(), Some(SESSION_A));

        let stopped = stop_managed_core(&manager, SESSION_B).unwrap();
        assert_eq!(stopped, StopDecision::SessionMismatch);
        assert_eq!(running_session_of(&manager).as_deref(), Some(SESSION_A));

        let mut verified = false;
        let mut spawned = false;
        let restarted = start_managed_core(
            &manager,
            SESSION_B.to_string(),
            || {
                verified = true;
                Ok::<_, Error>(())
            },
            |()| {
                spawned = true;
                Ok(HeldCore::new(true).0)
            },
            |_| Ok(TrackedJob(Arc::new(AtomicBool::new(false)))),
            |_, _| Ok(()),
            |_| Ok(()),
        );
        assert!(matches!(restarted, Err(StartFailure::Release(_))));
        assert!(!verified && !spawned);
        assert_eq!(running_session_of(&manager).as_deref(), Some(SESSION_A));

        exited.store(true, Ordering::SeqCst);
        let stopped = stop_managed_core(&manager, SESSION_A).unwrap();
        assert_eq!(stopped, StopDecision::Stop);
        assert!(is_idle_of(&manager));
    }

    #[test]
    fn stop_before_start_registers_tombstones_late_start_and_bounds_cache() {
        let manager = Arc::new(Mutex::new(CoreManager::<HeldCore, TrackedJob>::new()));
        let arrived = Arc::new(Barrier::new(2));
        let release = Arc::new(Barrier::new(2));
        let verified = Arc::new(AtomicUsize::new(0));
        let spawned = Arc::new(AtomicUsize::new(0));

        let t_manager = manager.clone();
        let t_arrived = arrived.clone();
        let t_release = release.clone();
        let t_verified = verified.clone();
        let t_spawned = spawned.clone();
        let handle = thread::spawn(move || {
            t_arrived.wait();
            t_release.wait();
            start_managed_core(
                &t_manager,
                SESSION_A.to_string(),
                || {
                    t_verified.fetch_add(1, Ordering::SeqCst);
                    Ok(())
                },
                |()| {
                    t_spawned.fetch_add(1, Ordering::SeqCst);
                    Ok(HeldCore::new(true).0)
                },
                |_| Ok(TrackedJob(Arc::new(AtomicBool::new(false)))),
                |_, _| Ok(()),
                |_| Ok(()),
            )
        });

        arrived.wait();
        assert_eq!(
            stop_managed_core(&manager, SESSION_A).unwrap(),
            StopDecision::NotRunning
        );
        release.wait();

        assert!(matches!(
            handle.join().unwrap(),
            Err(StartFailure::Cancelled)
        ));
        assert_eq!(verified.load(Ordering::SeqCst), 0);
        assert_eq!(spawned.load(Ordering::SeqCst), 0);
        assert!(is_idle_of(&manager));

        assert_eq!(
            start_managed_core(
                &manager,
                SESSION_B.to_string(),
                || Ok(()),
                |()| Ok(HeldCore::new(true).0),
                |_| Ok(TrackedJob(Arc::new(AtomicBool::new(false)))),
                |_, _| Ok(()),
                |_| Ok(()),
            )
            .unwrap(),
            42
        );
        assert_eq!(
            stop_managed_core(&manager, SESSION_B).unwrap(),
            StopDecision::Stop
        );

        let sessions: Vec<String> = (0..=MAX_CANCELLED_SESSIONS)
            .map(|i| format!("{i:032x}"))
            .collect();
        for session in &sessions {
            assert_eq!(
                stop_managed_core(&manager, session).unwrap(),
                StopDecision::NotRunning
            );
        }
        assert!(matches!(
            start_managed_core(
                &manager,
                sessions.last().unwrap().clone(),
                || Ok(()),
                |()| Ok(HeldCore::new(true).0),
                |_| Ok(TrackedJob(Arc::new(AtomicBool::new(false)))),
                |_, _| Ok(()),
                |_| Ok(()),
            ),
            Err(StartFailure::Cancelled)
        ));
        assert_eq!(
            start_managed_core(
                &manager,
                sessions[0].clone(),
                || Ok(()),
                |()| Ok(HeldCore::new(true).0),
                |_| Ok(TrackedJob(Arc::new(AtomicBool::new(false)))),
                |_, _| Ok(()),
                |_| Ok(()),
            )
            .unwrap(),
            42
        );
    }

    #[test]
    fn stop_does_not_wait_for_verification_io_and_cancels_the_start() {
        let manager = Arc::new(Mutex::new(CoreManager::<HeldCore, TrackedJob>::new()));
        let entered_verify = Arc::new(Barrier::new(2));
        let release_verify = Arc::new(Barrier::new(2));
        let spawns = Arc::new(AtomicUsize::new(0));

        let t_manager = manager.clone();
        let t_entered = entered_verify.clone();
        let t_release = release_verify.clone();
        let t_spawns = spawns.clone();
        let handle = thread::spawn(move || {
            start_managed_core(
                &t_manager,
                SESSION_A.to_string(),
                || {
                    t_entered.wait();
                    t_release.wait();
                    Ok::<_, Error>(())
                },
                |()| {
                    t_spawns.fetch_add(1, Ordering::SeqCst);
                    Ok(HeldCore::new(true).0)
                },
                |_| Ok(TrackedJob(Arc::new(AtomicBool::new(false)))),
                |_, _| Ok(()),
                |_| Ok(()),
            )
        });

        entered_verify.wait();
        assert_eq!(
            stop_managed_core(&manager, SESSION_B).unwrap(),
            StopDecision::SessionMismatch
        );
        assert_eq!(
            stop_managed_core(&manager, SESSION_A).unwrap(),
            StopDecision::NotRunning
        );
        assert!(is_idle_of(&manager));

        release_verify.wait();
        let result = handle.join().unwrap();
        assert!(matches!(result, Err(StartFailure::Cancelled)));
        assert_eq!(spawns.load(Ordering::SeqCst), 0);
        assert!(is_idle_of(&manager));
    }

    #[test]
    fn concurrent_start_observes_in_flight_verify_and_spawn_without_blocking() {
        for pause_in_spawn in [false, true] {
            let manager = Arc::new(Mutex::new(CoreManager::<HeldCore, TrackedJob>::new()));
            let entered = Arc::new(Barrier::new(2));
            let release = Arc::new(Barrier::new(2));

            let t_manager = manager.clone();
            let t_entered = entered.clone();
            let t_release = release.clone();
            let handle = thread::spawn(move || {
                start_managed_core(
                    &t_manager,
                    SESSION_A.to_string(),
                    || {
                        if !pause_in_spawn {
                            t_entered.wait();
                            t_release.wait();
                        }
                        Ok::<_, Error>(())
                    },
                    |()| {
                        if pause_in_spawn {
                            t_entered.wait();
                            t_release.wait();
                        }
                        Ok(HeldCore::new(true).0)
                    },
                    |_| Ok(TrackedJob(Arc::new(AtomicBool::new(false)))),
                    |_, _| Ok(()),
                    |_| Ok(()),
                )
            });

            entered.wait();
            let mut second_verified = false;
            let mut second_spawned = false;
            let second = start_managed_core(
                &manager,
                SESSION_B.to_string(),
                || {
                    second_verified = true;
                    Ok::<_, Error>(())
                },
                |()| {
                    second_spawned = true;
                    Ok(HeldCore::new(true).0)
                },
                |_| Ok(TrackedJob(Arc::new(AtomicBool::new(false)))),
                |_, _| Ok(()),
                |_| Ok(()),
            );
            assert!(matches!(second, Err(StartFailure::InProgress)));
            assert!(!second_verified && !second_spawned);

            release.wait();
            assert_eq!(handle.join().unwrap().unwrap(), 42);
            assert_eq!(running_session_of(&manager).as_deref(), Some(SESSION_A));
        }
    }

    #[test]
    fn stop_during_spawn_binds_job_skips_handover_and_retires_or_keeps_leftover() {
        for exit_confirmed in [true, false] {
            let manager = Arc::new(Mutex::new(CoreManager::<HeldCore, TrackedJob>::new()));
            let entered_spawn = Arc::new(Barrier::new(2));
            let release_spawn = Arc::new(Barrier::new(2));
            let (core, exited, kills) = HeldCore::new(exit_confirmed);
            let job_bound = Arc::new(AtomicBool::new(false));
            let job_dropped = Arc::new(AtomicBool::new(false));
            let watched = Arc::new(AtomicBool::new(false));
            let delivered = Arc::new(AtomicBool::new(false));

            let t_manager = manager.clone();
            let t_entered = entered_spawn.clone();
            let t_release = release_spawn.clone();
            let t_bound = job_bound.clone();
            let t_dropped = job_dropped.clone();
            let t_watched = watched.clone();
            let t_delivered = delivered.clone();
            let handle = thread::spawn(move || {
                start_managed_core(
                    &t_manager,
                    SESSION_A.to_string(),
                    || Ok::<_, Error>(()),
                    |()| {
                        t_entered.wait();
                        t_release.wait();
                        Ok(core)
                    },
                    |_| {
                        t_bound.store(true, Ordering::SeqCst);
                        Ok(TrackedJob(t_dropped.clone()))
                    },
                    |_, _| {
                        t_watched.store(true, Ordering::SeqCst);
                        Ok(())
                    },
                    |_| {
                        t_delivered.store(true, Ordering::SeqCst);
                        Ok(())
                    },
                )
            });

            entered_spawn.wait();
            assert!(stop_managed_core(&manager, SESSION_A).is_err());
            let busy = start_managed_core(
                &manager,
                SESSION_B.to_string(),
                || Ok::<_, Error>(()),
                |()| Ok(HeldCore::new(true).0),
                |_| Ok(TrackedJob(Arc::new(AtomicBool::new(false)))),
                |_, _| Ok(()),
                |_| Ok(()),
            );
            assert!(matches!(busy, Err(StartFailure::InProgress)));

            release_spawn.wait();
            let result = handle.join().unwrap();
            assert!(job_bound.load(Ordering::SeqCst));
            assert!(!watched.load(Ordering::SeqCst));
            assert!(!delivered.load(Ordering::SeqCst));
            assert!(kills.load(Ordering::SeqCst) >= 1);

            if exit_confirmed {
                assert!(matches!(result, Err(StartFailure::Cancelled)));
                assert!(is_idle_of(&manager));
                assert!(job_dropped.load(Ordering::SeqCst));
            } else {
                assert!(matches!(result, Err(StartFailure::Release(_))));
                assert_eq!(running_session_of(&manager).as_deref(), Some(SESSION_A));
                assert!(!job_dropped.load(Ordering::SeqCst));

                exited.store(true, Ordering::SeqCst);
                assert_eq!(
                    stop_managed_core(&manager, SESSION_A).unwrap(),
                    StopDecision::Stop
                );
                assert!(is_idle_of(&manager));
                assert!(job_dropped.load(Ordering::SeqCst));
            }
        }
    }

    #[test]
    fn verify_completion_after_cancellation_reports_cancelled_and_preserves_newer_core() {
        for verify_succeeds in [true, false] {
            let manager = Arc::new(Mutex::new(CoreManager::<HeldCore, TrackedJob>::new()));
            let entered = Arc::new(Barrier::new(2));
            let release = Arc::new(Barrier::new(2));
            let spawns = Arc::new(AtomicUsize::new(0));

            let t_manager = manager.clone();
            let t_entered = entered.clone();
            let t_release = release.clone();
            let t_spawns = spawns.clone();
            let handle = thread::spawn(move || {
                start_managed_core(
                    &t_manager,
                    SESSION_A.to_string(),
                    || {
                        t_entered.wait();
                        t_release.wait();
                        if verify_succeeds {
                            Ok(())
                        } else {
                            Err(Error::other("verify failed"))
                        }
                    },
                    |()| {
                        t_spawns.fetch_add(1, Ordering::SeqCst);
                        Ok(HeldCore::new(true).0)
                    },
                    |_| Ok(TrackedJob(Arc::new(AtomicBool::new(false)))),
                    |_, _| Ok(()),
                    |_| Ok(()),
                )
            });

            entered.wait();
            assert_eq!(
                stop_managed_core(&manager, SESSION_A).unwrap(),
                StopDecision::NotRunning
            );
            assert!(start_managed_core(
                &manager,
                SESSION_B.to_string(),
                || Ok::<_, Error>(()),
                |()| Ok(HeldCore::new(true).0),
                |_| Ok(TrackedJob(Arc::new(AtomicBool::new(false)))),
                |_, _| Ok(()),
                |_| Ok(()),
            )
            .is_ok());

            release.wait();
            assert!(matches!(
                handle.join().unwrap(),
                Err(StartFailure::Cancelled)
            ));
            assert_eq!(spawns.load(Ordering::SeqCst), 0);
            assert_eq!(running_session_of(&manager).as_deref(), Some(SESSION_B));
        }
    }

    #[test]
    fn shutdown_preserves_in_flight_and_unconfirmed_ownership_and_rejects_new_starts() {
        // Case 1: shutdown during verify cancels before spawn and blocks new starts.
        let manager = Arc::new(Mutex::new(CoreManager::<HeldCore, TrackedJob>::new()));
        let entered = Arc::new(Barrier::new(2));
        let release = Arc::new(Barrier::new(2));
        let spawns = Arc::new(AtomicUsize::new(0));
        let t_manager = manager.clone();
        let t_entered = entered.clone();
        let t_release = release.clone();
        let t_spawns = spawns.clone();
        let handle = thread::spawn(move || {
            start_managed_core(
                &t_manager,
                SESSION_A.to_string(),
                || {
                    t_entered.wait();
                    t_release.wait();
                    Ok::<_, Error>(())
                },
                |()| {
                    t_spawns.fetch_add(1, Ordering::SeqCst);
                    Ok(HeldCore::new(true).0)
                },
                |_| Ok(TrackedJob(Arc::new(AtomicBool::new(false)))),
                |_, _| Ok(()),
                |_| Ok(()),
            )
        });
        entered.wait();
        shutdown_managed_core(&manager).unwrap();
        release.wait();
        assert!(matches!(
            handle.join().unwrap(),
            Err(StartFailure::Cancelled)
        ));
        assert_eq!(spawns.load(Ordering::SeqCst), 0);
        let rejected = start_managed_core(
            &manager,
            SESSION_B.to_string(),
            || Ok::<_, Error>(()),
            |()| Ok(HeldCore::new(true).0),
            |_| Ok(TrackedJob(Arc::new(AtomicBool::new(false)))),
            |_, _| Ok(()),
            |_| Ok(()),
        );
        assert!(matches!(rejected, Err(StartFailure::Cancelled)));

        // Case 2: spawn has returned but commit has not taken the lock when shutdown runs;
        // unconfirmed exit keeps ownership and subsequent stop does not return NotRunning.
        let manager = Arc::new(Mutex::new(CoreManager::<HeldCore, TrackedJob>::new()));
        let entered_spawn = Arc::new(Barrier::new(2));
        let release_spawn = Arc::new(Barrier::new(2));
        let (core, exited, kills) = HeldCore::new(false);
        let job_bound = Arc::new(AtomicBool::new(false));
        let job_dropped = Arc::new(AtomicBool::new(false));
        let delivered = Arc::new(AtomicBool::new(false));

        let t_manager = manager.clone();
        let t_entered = entered_spawn.clone();
        let t_release = release_spawn.clone();
        let t_bound = job_bound.clone();
        let t_dropped = job_dropped.clone();
        let t_delivered = delivered.clone();
        let handle = thread::spawn(move || {
            start_managed_core(
                &t_manager,
                SESSION_A.to_string(),
                || Ok::<_, Error>(()),
                |()| {
                    t_entered.wait();
                    t_release.wait();
                    Ok(core)
                },
                |_| {
                    t_bound.store(true, Ordering::SeqCst);
                    Ok(TrackedJob(t_dropped.clone()))
                },
                |_, _| Ok(()),
                |_| {
                    t_delivered.store(true, Ordering::SeqCst);
                    Ok(())
                },
            )
        });
        entered_spawn.wait();
        shutdown_managed_core(&manager).unwrap();
        assert!(stop_managed_core(&manager, SESSION_A).is_err());

        release_spawn.wait();
        assert!(matches!(
            handle.join().unwrap(),
            Err(StartFailure::Release(_))
        ));
        assert!(job_bound.load(Ordering::SeqCst));
        assert!(!delivered.load(Ordering::SeqCst));
        assert!(kills.load(Ordering::SeqCst) >= 1);
        assert_eq!(running_session_of(&manager).as_deref(), Some(SESSION_A));
        assert!(!job_dropped.load(Ordering::SeqCst));

        assert!(stop_managed_core(&manager, SESSION_A).is_err());
        exited.store(true, Ordering::SeqCst);
        assert_eq!(
            stop_managed_core(&manager, SESSION_A).unwrap(),
            StopDecision::Stop
        );
        assert!(is_idle_of(&manager));
        assert!(job_dropped.load(Ordering::SeqCst));
    }

    #[test]
    fn start_releases_existing_core_before_verification() {
        let manager: Mutex<CoreManager<HeldCore, TrackedJob>> = Mutex::new(CoreManager::new());
        let (old, _, old_kills) = HeldCore::new(true);
        start_managed_core(
            &manager,
            SESSION_A.to_string(),
            || Ok::<_, Error>(()),
            |()| Ok(old),
            |_| Ok(TrackedJob(Arc::new(AtomicBool::new(false)))),
            |_, _| Ok(()),
            |_| Ok(()),
        )
        .unwrap();

        let mut old_killed_before_verify = false;
        let result = start_managed_core(
            &manager,
            SESSION_B.to_string(),
            || {
                old_killed_before_verify = old_kills.load(Ordering::SeqCst) >= 1;
                Err::<(), _>(Error::other("bad hash"))
            },
            |()| unreachable!("verify failed"),
            |_| unreachable!(),
            |_, _| unreachable!(),
            |_| unreachable!(),
        );
        assert!(matches!(result, Err(StartFailure::Verification(_))));
        assert!(old_killed_before_verify);
        assert!(is_idle_of(&manager));
    }

    #[test]
    fn prepare_core_binds_before_watching_and_handing_over_session() {
        let manager: Mutex<CoreManager<HeldCore, TrackedJob>> = Mutex::new(CoreManager::new());
        let order = Arc::new(Mutex::new(Vec::<&'static str>::new()));
        let job_dropped = Arc::new(AtomicBool::new(false));
        let o1 = order.clone();
        let o2 = order.clone();
        let o3 = order.clone();
        let dropped = job_dropped.clone();

        start_managed_core(
            &manager,
            SESSION_A.to_string(),
            || Ok::<_, Error>(()),
            |()| Ok(HeldCore::new(true).0),
            |_| {
                o1.lock().unwrap().push("bind");
                Ok(TrackedJob(dropped.clone()))
            },
            |_, _| {
                o2.lock().unwrap().push("watch");
                Ok(())
            },
            |_| {
                o3.lock().unwrap().push("deliver");
                Ok(())
            },
        )
        .unwrap();

        assert_eq!(*order.lock().unwrap(), vec!["bind", "watch", "deliver"]);
        assert!(!job_dropped.load(Ordering::SeqCst));
        stop_managed_core(&manager, SESSION_A).unwrap();
        assert!(job_dropped.load(Ordering::SeqCst));
    }

    #[test]
    fn delivery_failure_after_bind_drops_job_and_keeps_unconfirmed_core_in_slot() {
        let manager: Mutex<CoreManager<HeldCore, TrackedJob>> = Mutex::new(CoreManager::new());
        let (core, exited, kills) = HeldCore::new(false);
        let job_dropped = Arc::new(AtomicBool::new(false));
        let dropped = job_dropped.clone();

        let started = start_managed_core(
            &manager,
            SESSION_A.to_string(),
            || Ok::<_, Error>(()),
            |()| Ok(core),
            |_| Ok(TrackedJob(dropped.clone())),
            |_, _| Ok(()),
            |_| Err(Error::from(ErrorKind::BrokenPipe)),
        );

        assert!(matches!(started, Err(StartFailure::Confine(_))));
        assert!(job_dropped.load(Ordering::SeqCst));
        assert!(kills.load(Ordering::SeqCst) >= 1);
        assert_eq!(running_session_of(&manager).as_deref(), Some(SESSION_A));
        assert_eq!(
            stop_managed_core(&manager, SESSION_B).unwrap(),
            StopDecision::SessionMismatch
        );

        exited.store(true, Ordering::SeqCst);
        assert_eq!(
            stop_managed_core(&manager, SESSION_A).unwrap(),
            StopDecision::Stop
        );
        assert!(is_idle_of(&manager));
    }

    #[test]
    fn unwind_after_spawn_retires_child_and_keeps_unconfirmed_leftover() {
        struct CountedJob(Arc<AtomicUsize>);
        impl Drop for CountedJob {
            fn drop(&mut self) {
                self.0.fetch_sub(1, Ordering::SeqCst);
            }
        }

        let manager = Arc::new(Mutex::new(CoreManager::<HeldCore, CountedJob>::new()));
        let (core, exited, kills) = HeldCore::new(false);
        let live_jobs = Arc::new(AtomicUsize::new(0));

        let m = manager.clone();
        let j = live_jobs.clone();
        let panicked = std::panic::catch_unwind(std::panic::AssertUnwindSafe(move || {
            let _ = start_managed_core(
                &m,
                SESSION_A.to_string(),
                || Ok(()),
                |()| Ok(core),
                |_| {
                    j.fetch_add(1, Ordering::SeqCst);
                    Ok(CountedJob(j.clone()))
                },
                |_, _| panic!("simulated unwind during watch"),
                |_| Ok(()),
            );
        }));

        assert!(panicked.is_err());
        assert!(kills.load(Ordering::SeqCst) >= 1);
        assert_eq!(running_session_of(&manager).as_deref(), Some(SESSION_A));
        assert_eq!(
            live_jobs.load(Ordering::SeqCst),
            1,
            "unconfirmed leftover retained on unwind must hold a bound Job"
        );

        exited.store(true, Ordering::SeqCst);
        assert_eq!(
            stop_managed_core(&manager, SESSION_A).unwrap(),
            StopDecision::Stop
        );
        assert!(is_idle_of(&manager));
        assert_eq!(live_jobs.load(Ordering::SeqCst), 0);
    }

    #[cfg(unix)]
    #[test]
    fn real_broken_pipe_delivery_failure_stops_live_core_and_leaves_slot_empty() {
        let _state = lock_process_state();
        let manager: Mutex<CoreManager<Child, CoreJob>> = Mutex::new(CoreManager::new());
        let mut pid = None;

        let started = start_managed_core(
            &manager,
            SESSION_A.to_string(),
            || Ok::<_, Error>(()),
            |()| {
                let child = spawn_closed_stdin_core();
                pid = Some(child.id());
                Ok(child)
            },
            |child| CoreJob::bind(child),
            watch_output,
            |child| hand_over_session(child, SESSION_A),
        );

        let Err(StartFailure::Confine(error)) = started else {
            panic!("closed stdin pipe must fail confinement");
        };
        assert_eq!(error.kind(), ErrorKind::BrokenPipe);
        assert!(is_idle_of(&manager));
        assert!(!is_pid_alive(pid.unwrap()));
    }

    #[cfg(unix)]
    #[test]
    fn real_broken_pipe_with_unconfirmed_exit_holds_slot_until_stop() {
        let _state = lock_process_state();
        let manager: Mutex<CoreManager<HeldChild, CoreJob>> = Mutex::new(CoreManager::new());
        let allow_exit = Arc::new(AtomicBool::new(false));
        let mut pid = None;

        let started = start_managed_core(
            &manager,
            SESSION_A.to_string(),
            || Ok::<_, Error>(()),
            |()| {
                let child = spawn_closed_stdin_core();
                pid = Some(child.id());
                Ok(HeldChild {
                    child,
                    allow_exit: allow_exit.clone(),
                })
            },
            |held| CoreJob::bind(&held.child),
            |held, op_id| watch_output(&mut held.child, op_id),
            |held| hand_over_session(&mut held.child, SESSION_A),
        );

        let Err(StartFailure::Confine(error)) = started else {
            panic!("closed stdin pipe must fail confinement");
        };
        assert_eq!(error.kind(), ErrorKind::BrokenPipe);
        assert_eq!(running_session_of(&manager).as_deref(), Some(SESSION_A));

        allow_exit.store(true, Ordering::SeqCst);
        assert_eq!(
            stop_managed_core(&manager, SESSION_A).unwrap(),
            StopDecision::Stop
        );
        assert!(is_idle_of(&manager));
        assert!(!is_pid_alive(pid.unwrap()));
    }

    #[cfg(unix)]
    #[test]
    fn a_core_that_cannot_take_its_session_is_stopped_before_it_is_given_up() {
        let _state = lock_process_state();
        let manager: Mutex<CoreManager<Child, CoreJob>> = Mutex::new(CoreManager::new());
        let mut pid = None;

        let started = start_managed_core(
            &manager,
            SESSION_A.to_string(),
            || Ok::<_, Error>(()),
            |()| {
                let child = spawn_running_core();
                pid = Some(child.id());
                Ok(child)
            },
            |child| CoreJob::bind(child),
            watch_output,
            |child| hand_over_session(child, SESSION_A),
        );

        assert!(matches!(started, Err(StartFailure::Confine(_))));
        assert!(is_idle_of(&manager));
        assert!(
            !is_pid_alive(pid.unwrap()),
            "a Core without its session must have been reaped"
        );
    }

    #[test]
    fn a_core_that_exits_on_its_own_is_reaped() {
        let _state = lock_process_state();
        let op_id = install_core(SESSION_A, spawn_placeholder_core());

        reap_exited_core(op_id);

        assert!(is_idle(&MANAGED_CORE));
    }

    #[test]
    fn reaping_leaves_a_running_or_newer_core_owned() {
        let _state = lock_process_state();
        let first_op = install_core(SESSION_A, spawn_placeholder_core());

        reap_exited_core(first_op + 99);
        assert!(!is_idle(&MANAGED_CORE));

        // Reuse the exact same session_id with a newer op_id: old reaper must not reap it.
        let second_op = adopt_core(SESSION_A);
        assert_ne!(first_op, second_op);
        reap_exited_core(first_op);
        assert!(running_child_is_alive(&MANAGED_CORE));

        reap_exited_core(second_op);
        assert!(running_child_is_alive(&MANAGED_CORE));
        reset_global_core();
    }

    #[cfg(target_os = "linux")]
    fn spawn_shell_core_once_ready(script: &str) -> Child {
        let mut child = Command::new("sh")
            .args(["-c", script])
            .stdout(Stdio::piped())
            .stderr(Stdio::null())
            .spawn()
            .expect("spawn shell core");
        let mut ready = String::new();
        std::io::BufReader::new(child.stdout.take().expect("piped stdout"))
            .read_line(&mut ready)
            .expect("read readiness");
        assert_eq!(ready, "ready\n");
        child
    }

    #[cfg(target_os = "linux")]
    #[test]
    fn terminate_lets_the_core_exit_on_its_own_before_killing_it() {
        use std::os::unix::process::ExitStatusExt;

        let mut core = managed(
            SESSION_A,
            spawn_shell_core_once_ready(
                "trap 'exit 0' TERM; echo ready; while :; do sleep 0.05; done",
            ),
        );

        core.terminate().unwrap();

        let status = core.child.try_wait().unwrap().expect("Core exited");
        assert_eq!(status.code(), Some(0));
        assert_eq!(status.signal(), None);
    }

    #[cfg(target_os = "linux")]
    #[test]
    fn terminate_kills_a_core_that_ignores_the_exit_request() {
        use std::os::unix::process::ExitStatusExt;

        let mut core = managed(
            SESSION_A,
            spawn_shell_core_once_ready("trap '' TERM; echo ready; exec sleep 30"),
        );

        core.terminate().unwrap();

        let status = core.child.try_wait().unwrap().expect("Core exited");
        assert_eq!(status.signal(), Some(libc::SIGKILL));
    }

    #[cfg(windows)]
    #[test]
    fn closing_the_job_takes_the_core_down_with_the_helper() {
        let core = managed(SESSION_A, spawn_running_core());
        let ManagedCore {
            mut child, _job, ..
        } = core;

        drop(_job);

        let deadline = Instant::now() + CORE_EXIT_TIMEOUT;
        while child.try_wait().unwrap().is_none() {
            assert!(Instant::now() < deadline, "Core outlived its job");
            thread::sleep(CORE_EXIT_POLL_INTERVAL);
        }
    }

    #[cfg(windows)]
    #[test]
    fn assign_job_failure_returns_error_and_closes_job_handle() {
        use windows_sys::Win32::System::Threading::{GetCurrentProcess, GetProcessHandleCount};

        const CHILD_ENV: &str = "FLCLASH_HELPER_HANDLE_LEAK_CHILD";
        if std::env::var_os(CHILD_ENV).is_none() {
            let output = Command::new(std::env::current_exe().expect("test binary path"))
                .args([
                    "--exact",
                    "service::core::tests::assign_job_failure_returns_error_and_closes_job_handle",
                    "--test-threads=1",
                ])
                .env(CHILD_ENV, "1")
                .output()
                .expect("run isolated handle-leak check");
            assert!(
                output.status.success(),
                "isolated handle-leak check failed:\nstdout: {}\nstderr: {}",
                String::from_utf8_lossy(&output.stdout),
                String::from_utf8_lossy(&output.stderr),
            );
            return;
        }

        let count_handles = || -> u32 {
            let mut count = 0u32;
            let ok = unsafe { GetProcessHandleCount(GetCurrentProcess(), &mut count) };
            assert_ne!(ok, 0);
            count
        };

        let first_err = CoreJob::bind_handle(std::ptr::null_mut())
            .err()
            .expect("null process handle must fail AssignProcessToJobObject");
        assert_eq!(first_err.raw_os_error(), Some(6));

        let before = count_handles();
        for _ in 0..64 {
            let err = CoreJob::bind_handle(std::ptr::null_mut())
                .err()
                .expect("null process handle must fail AssignProcessToJobObject");
            assert_eq!(err.raw_os_error(), Some(6));
        }
        let after = count_handles();
        assert_eq!(
            after, before,
            "failed CoreJob::bind_handle leaked handles: before={before} after={after}"
        );
    }

    #[test]
    fn terminate_confirms_the_exit_of_a_running_core() {
        let manager = Mutex::new(CoreManager::new());
        lock_surviving_poison(&manager).slot =
            CoreSlot::Running(managed(SESSION_A, spawn_running_core()));

        assert_eq!(
            stop_managed_core(&manager, SESSION_A).unwrap(),
            StopDecision::Stop
        );
        assert!(is_idle_of(&manager));
        assert_eq!(
            stop_managed_core(&manager, SESSION_A).unwrap(),
            StopDecision::NotRunning
        );
    }

    #[test]
    fn verifies_core_sha256_in_all_build_modes() {
        let path =
            std::env::temp_dir().join(format!("flclash-helper-core-sha256-{}", std::process::id()));
        let mut file = File::create(&path).unwrap();
        file.write_all(b"test").unwrap();
        drop(file);

        assert!(open_verified_core(
            &path,
            "9f86d081884c7d659a2feaa0c55ad015a3bf4f1b2b0b822cd15d6c15b0f00a08"
        )
        .is_ok());
        assert_eq!(
            open_verified_core(&path, "invalid")
                .unwrap_err()
                .to_string(),
            "Core executable SHA256 mismatch"
        );
        std::fs::remove_file(path).unwrap();
    }

    #[test]
    fn core_path_is_fixed_beside_the_helper() {
        assert_eq!(
            core_path().unwrap().file_name().unwrap(),
            std::ffi::OsStr::new(env!("CORE_NAME"))
        );
    }

    #[cfg(unix)]
    #[test]
    fn the_session_reaches_the_core_on_standard_input_only() {
        let session = "0123456789abcdef0123456789abcdef";
        let mut child = Command::new("sh")
            .args(["-c", r#"IFS= read -r line; printf '%s|%s' "$line" "$#""#])
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .spawn()
            .expect("spawn shell core");

        hand_over_session(&mut child, session).unwrap();

        let mut output = String::new();
        child
            .stdout
            .take()
            .unwrap()
            .read_to_string(&mut output)
            .unwrap();
        child.wait().unwrap();
        assert_eq!(output, format!("{session}|0"));
    }

    #[test]
    fn a_core_without_standard_input_is_not_given_the_session() {
        let mut child = spawn_placeholder_core();

        assert!(hand_over_session(&mut child, "0123456789abcdef0123456789abcdef").is_err());
        child.wait().unwrap();
    }

    #[test]
    fn apply_home_owner_sid_passes_owner_sid_to_child_environment() {
        for owner_sid in [
            "S-1-5-21-1004336348-1177238915-682003330-1001",
            "S-1-12-1-1234567890-1234567890-1234567890-1234567890",
        ] {
            #[cfg(windows)]
            let seed_keys = [HOME_OWNER_SID_ENV, "CoNcOrD_HoMe_OwNeR_SiD"];
            #[cfg(not(windows))]
            let seed_keys = [HOME_OWNER_SID_ENV];

            for seed_key in seed_keys {
                #[cfg(windows)]
                let mut command = {
                    let mut command = Command::new("cmd");
                    command.args(["/c", "set CONCORD_HOME_OWNER_SID"]);
                    command
                };
                #[cfg(not(windows))]
                let mut command = {
                    let mut command = Command::new("sh");
                    command.args([
                        "-c",
                        r#"printf '%s=%s' CONCORD_HOME_OWNER_SID "$CONCORD_HOME_OWNER_SID""#,
                    ]);
                    command
                };
                command.env(seed_key, "S-1-5-18");
                apply_home_owner_sid(&mut command, owner_sid).unwrap();

                let output = command.output().expect("spawn child printing owner SID");
                assert!(output.status.success(), "child failed: {output:?}");
                let stdout = String::from_utf8_lossy(&output.stdout);
                assert_eq!(
                    stdout.trim().to_ascii_uppercase(),
                    format!("{HOME_OWNER_SID_ENV}={owner_sid}")
                );
            }
        }
    }

    #[test]
    fn apply_home_owner_sid_rejects_empty_malformed_and_service_sids() {
        for invalid in [
            "",
            "alice",
            "S-1-5",
            "S-1-5-21-99999999999-1-2-1001",
            "S-1-5-21-1-2-3",
            "S-1-5-21-1-2-3-1001-5",
            "S-1-12-1-1-2-3",
            "S-1-5-18",
            "S-1-5-19",
            "S-1-5-20",
            "s-1-5-18",
            "S-1-5-6",
            "S-1-5-11",
            "S-1-1-0",
            "S-1-5-32-544",
            "S-1-5-80-956008885-3418522649-1831038044-1853292631-2271478464",
            "S-1-5-82-1",
            "S-1-5-83-1-2",
            "S-1-5-90-0-1",
            "S-1-5-96-0-1",
            "S-1-5-21-1-2-3-1001 ",
        ] {
            let mut command = Command::new("true");
            assert!(
                apply_home_owner_sid(&mut command, invalid).is_err(),
                "{invalid:?}"
            );
        }
    }
}
