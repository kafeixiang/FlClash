use crate::service::logs::{lock_surviving_poison, log_message};
use crate::service::protocol::{stop_decision, StopDecision};
use sha2::{Digest, Sha256};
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

pub(super) static MANAGED_CORE: Mutex<Option<ManagedCore>> = Mutex::new(None);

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

pub(super) struct ManagedCore<P = Child> {
    pub(super) session_id: String,
    pub(super) child: P,
    _job: Option<CoreJob>,
}

/// A spawned Core the Helper could not confine. Until its exit is confirmed it
/// stays the managed Core, so a later `/stop` or `/start` retries the stop.
struct Unconfined<P> {
    error: Error,
    leftover: Option<ManagedCore<P>>,
}

pub(super) enum StartFailure<E> {
    Release(Error),
    Spawn(E),
    Confine(Error),
}

/// The managed Core is released before anything else, so a Core whose exit is
/// unconfirmed is never joined by a second one.
pub(super) fn start_managed_core<P: CoreProcess, E>(
    managed: &mut Option<ManagedCore<P>>,
    session_id: String,
    spawn: impl FnOnce() -> Result<P, E>,
    bind: impl FnOnce(&mut P) -> Result<CoreJob, Error>,
) -> Result<u32, StartFailure<E>> {
    release_managed_core(managed).map_err(StartFailure::Release)?;
    let child = spawn().map_err(StartFailure::Spawn)?;
    let pid = child.id();
    match ManagedCore::adopt(session_id, child, bind) {
        Ok(core) => {
            *managed = Some(core);
            Ok(pid)
        }
        Err(Unconfined { error, leftover }) => {
            *managed = leftover;
            Err(StartFailure::Confine(error))
        }
    }
}

pub(super) fn stop_managed_core<P: CoreProcess>(
    managed: &mut Option<ManagedCore<P>>,
    session_id: &str,
) -> Result<StopDecision, Error> {
    let decision = stop_decision(
        managed.as_ref().map(|core| core.session_id.as_str()),
        session_id,
    );
    if decision == StopDecision::Stop {
        release_managed_core(managed)?;
    }
    Ok(decision)
}

impl<P: CoreProcess> ManagedCore<P> {
    fn adopt(
        session_id: String,
        child: P,
        bind: impl FnOnce(&mut P) -> Result<CoreJob, Error>,
    ) -> Result<Self, Unconfined<P>> {
        let mut core = Self {
            session_id,
            child,
            _job: None,
        };
        match bind(&mut core.child) {
            Ok(job) => {
                core._job = Some(job);
                Ok(core)
            }
            Err(error) => {
                let leftover = match core.terminate() {
                    Ok(()) => None,
                    Err(_) => Some(core),
                };
                Err(Unconfined { error, leftover })
            }
        }
    }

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
            if AssignProcessToJobObject(job.0, child.as_raw_handle()) == 0 {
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

/// A Core that cannot be watched or given its session is stopped, unconfined.
pub(super) fn prepare_core(child: &mut Child, session_id: &str) -> Result<CoreJob, Error> {
    let job = CoreJob::bind(child)?;
    watch_output(child, session_id)?;
    hand_over_session(child, session_id)?;
    Ok(job)
}

fn watch_output(child: &mut Child, session_id: &str) -> Result<(), Error> {
    let Some(stderr) = child.stderr.take() else {
        return Ok(());
    };
    let session_id = session_id.to_string();
    thread::Builder::new()
        .name("core-output".to_string())
        .spawn(move || {
            for line in BufReader::new(stderr).lines() {
                match line {
                    Ok(output) => log_message(output),
                    Err(_) => break,
                }
            }
            reap_exited_core(&session_id);
        })?;
    Ok(())
}

/// The session ID is the Core's IPC token: one line on its standard input, which
/// is then closed, so it never appears in the argument list or the environment.
fn hand_over_session(child: &mut Child, session_id: &str) -> Result<(), Error> {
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
pub(super) fn reap_exited_core(session_id: &str) {
    let deadline = Instant::now() + CORE_EXIT_TIMEOUT;
    loop {
        {
            let mut managed = lock_surviving_poison(&MANAGED_CORE);
            let Some(core) = managed
                .as_mut()
                .filter(|core| core.session_id == session_id)
            else {
                return;
            };
            match core.child.try_wait() {
                Ok(Some(status)) => {
                    log_message(format!("Core exited on its own: {status}"));
                    *managed = None;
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

pub(super) fn release_managed_core<P: CoreProcess>(
    managed: &mut Option<ManagedCore<P>>,
) -> Result<(), Error> {
    let Some(core) = managed.as_mut() else {
        return Ok(());
    };
    core.terminate()?;
    *managed = None;
    Ok(())
}

pub(super) fn ensure_core_sha256_configured() -> anyhow::Result<()> {
    if EXPECTED_CORE_SHA256.is_empty() {
        anyhow::bail!("expected Core SHA256 is empty");
    }
    Ok(())
}

pub(super) fn release_managed_core_on_shutdown() {
    let mut managed = lock_surviving_poison(&MANAGED_CORE);
    if let Err(error) = release_managed_core(&mut managed) {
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
        match ManagedCore::adopt(session_id.to_string(), child, |child| CoreJob::bind(child)) {
            Ok(core) => core,
            Err(unconfined) => panic!("could not adopt the Core: {}", unconfined.error),
        }
    }

    pub(in crate::service) fn install_core(session_id: &str, child: Child) {
        *lock_surviving_poison(&MANAGED_CORE) = Some(managed(session_id, child));
    }

    pub(in crate::service) fn adopt_core(session_id: &str) {
        install_core(session_id, spawn_running_core());
    }

    pub(in crate::service) fn is_idle(managed: &Mutex<Option<ManagedCore>>) -> bool {
        lock_surviving_poison(managed).is_none()
    }

    pub(in crate::service) fn running_session(
        managed: &Mutex<Option<ManagedCore>>,
    ) -> Option<String> {
        lock_surviving_poison(managed)
            .as_ref()
            .map(|core| core.session_id.clone())
    }

    pub(in crate::service) fn running_child_is_alive(managed: &Mutex<Option<ManagedCore>>) -> bool {
        match lock_surviving_poison(managed).as_mut() {
            Some(core) => core.child.try_wait().unwrap().is_none(),
            None => false,
        }
    }

    pub(in crate::service) fn reset_global_core() {
        let mut guard = lock_surviving_poison(&MANAGED_CORE);
        release_managed_core(&mut guard).unwrap();
    }
}

#[cfg(test)]
mod tests {
    use super::home_owner::{apply_home_owner_sid, HOME_OWNER_SID_ENV};
    use super::test_support::{
        adopt_core, lock_process_state, managed, spawn_placeholder_core, spawn_running_core,
    };
    use super::*;
    use std::cell::Cell;
    #[cfg(target_os = "linux")]
    use std::io::BufRead;
    use std::rc::Rc;

    #[cfg(unix)]
    #[test]
    fn a_core_that_cannot_be_confined_is_stopped_before_it_is_given_up() {
        let _state = lock_process_state();
        let child = spawn_running_core();
        let pid = child.id().to_string();

        let Err(unconfined) = ManagedCore::adopt(
            "0123456789abcdef0123456789abcdef".to_string(),
            child,
            |_| Err(Error::other("no job")),
        ) else {
            panic!("a failed bind must not confine the Core");
        };

        assert!(unconfined.leftover.is_none());
        let alive = Command::new("kill")
            .args(["-0", &pid])
            .stderr(Stdio::null())
            .status()
            .unwrap()
            .success();
        assert!(
            !alive,
            "the unconfined Core must have exited and been reaped"
        );
    }

    struct HeldCore(Rc<Cell<bool>>);

    impl CoreProcess for HeldCore {
        fn id(&self) -> u32 {
            0
        }

        fn try_wait(&mut self) -> Result<Option<ExitStatus>, Error> {
            Ok(self.0.get().then(ExitStatus::default))
        }

        fn kill(&mut self) -> Result<(), Error> {
            Ok(())
        }

        fn request_exit(&mut self) -> bool {
            false
        }
    }

    #[test]
    fn an_unconfined_core_whose_exit_is_unconfirmed_holds_the_slot_until_its_stop() {
        const FIRST: &str = "0123456789abcdef0123456789abcdef";
        const OTHER: &str = "fedcba9876543210fedcba9876543210";
        let exited = Rc::new(Cell::new(false));
        let mut slot: Option<ManagedCore<HeldCore>> = None;
        let held = |slot: &Option<ManagedCore<HeldCore>>| {
            slot.as_ref().map(|core| core.session_id.clone())
        };

        let started = start_managed_core(
            &mut slot,
            FIRST.to_string(),
            || Ok::<_, Error>(HeldCore(exited.clone())),
            |_| Err(Error::other("no job")),
        );
        assert!(matches!(started, Err(StartFailure::Confine(_))));
        assert_eq!(held(&slot).as_deref(), Some(FIRST));

        let stopped = stop_managed_core(&mut slot, OTHER).unwrap();
        assert_eq!(stopped, StopDecision::SessionMismatch);
        assert_eq!(held(&slot).as_deref(), Some(FIRST));

        let mut spawned = false;
        let restarted = start_managed_core(
            &mut slot,
            OTHER.to_string(),
            || {
                spawned = true;
                Ok::<_, Error>(HeldCore(Rc::new(Cell::new(true))))
            },
            |_: &mut HeldCore| -> Result<CoreJob, Error> { unreachable!("nothing was spawned") },
        );
        assert!(matches!(restarted, Err(StartFailure::Release(_))));
        assert!(!spawned, "no Core may start while one is unconfirmed");
        assert_eq!(held(&slot).as_deref(), Some(FIRST));

        exited.set(true);
        let stopped = stop_managed_core(&mut slot, FIRST).unwrap();
        assert_eq!(stopped, StopDecision::Stop);
        assert!(slot.is_none());
    }

    #[cfg(unix)]
    #[test]
    fn a_core_that_cannot_take_its_session_is_stopped_before_it_is_given_up() {
        let _state = lock_process_state();
        let session_id = "0123456789abcdef0123456789abcdef";
        let mut slot = None;
        let mut pid = None;

        let started = start_managed_core(
            &mut slot,
            session_id.to_string(),
            || {
                let child = spawn_running_core();
                pid = Some(child.id().to_string());
                Ok::<_, Error>(child)
            },
            |child| prepare_core(child, session_id),
        );

        assert!(matches!(started, Err(StartFailure::Confine(_))));
        assert!(slot.is_none());
        let alive = Command::new("kill")
            .args(["-0", &pid.unwrap()])
            .stderr(Stdio::null())
            .status()
            .unwrap()
            .success();
        assert!(!alive, "a Core without its session must have been reaped");
    }

    #[test]
    fn a_core_that_exits_on_its_own_is_reaped() {
        let _state = lock_process_state();
        let session_id = "0123456789abcdef0123456789abcdef";
        *lock_surviving_poison(&MANAGED_CORE) = Some(managed(session_id, spawn_placeholder_core()));

        reap_exited_core(session_id);

        assert!(lock_surviving_poison(&MANAGED_CORE).is_none());
    }

    #[test]
    fn reaping_leaves_a_running_or_newer_core_owned() {
        let _state = lock_process_state();
        let session_id = "0123456789abcdef0123456789abcdef";
        *lock_surviving_poison(&MANAGED_CORE) = Some(managed(session_id, spawn_placeholder_core()));

        reap_exited_core("fedcba9876543210fedcba9876543210");
        assert!(lock_surviving_poison(&MANAGED_CORE).is_some());

        adopt_core(session_id);
        reap_exited_core(session_id);

        let mut managed = lock_surviving_poison(&MANAGED_CORE);
        assert!(managed
            .as_mut()
            .unwrap()
            .child
            .try_wait()
            .unwrap()
            .is_none());
        release_managed_core(&mut managed).unwrap();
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
            "0123456789abcdef0123456789abcdef",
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
            "0123456789abcdef0123456789abcdef",
            spawn_shell_core_once_ready("trap '' TERM; echo ready; exec sleep 30"),
        );

        core.terminate().unwrap();

        let status = core.child.try_wait().unwrap().expect("Core exited");
        assert_eq!(status.signal(), Some(libc::SIGKILL));
    }

    #[cfg(windows)]
    #[test]
    fn closing_the_job_takes_the_core_down_with_the_helper() {
        let core = managed("0123456789abcdef0123456789abcdef", spawn_running_core());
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

    #[test]
    fn terminate_confirms_the_exit_of_a_running_core() {
        let mut slot = Some(managed(
            "0123456789abcdef0123456789abcdef",
            spawn_running_core(),
        ));

        release_managed_core(&mut slot).unwrap();

        assert!(slot.is_none());
        assert!(release_managed_core(&mut slot).is_ok());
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
