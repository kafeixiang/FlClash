//! While a `dart:io` process is alive, the Dart VM's exit code thread
//! (`runtime/bin/process_linux.cc`, `ExitCodeHandlerEntry`) loops on `wait()`
//! and reaps any child of the app, so a `std::process::Command` child fails its
//! own wait with `ECHILD`. A clone child, one with no exit signal, is hidden from
//! a plain `wait()` (waitpid(2)) until it execs, so it runs the program instead.

use std::ffi::{CString, OsStr, OsString};
use std::fs::{File, OpenOptions};
use std::io::{self, Read};
use std::os::fd::{AsRawFd, FromRawFd, OwnedFd, RawFd};
use std::os::raw::c_char;
use std::os::unix::ffi::{OsStrExt, OsStringExt};
use std::os::unix::process::ExitStatusExt;
use std::path::Path;
use std::process::ExitStatus;

const EXITED: i32 = 0;
const FAILED: i32 = 1;

pub struct Output {
    pub status: ExitStatus,
    pub stdout: Vec<u8>,
}

pub fn status<S: AsRef<OsStr>>(program: &str, args: &[S]) -> io::Result<ExitStatus> {
    let null = dev_null()?;
    spawn(program, args, &[], &null, search_path().as_deref())?.finish()
}

pub fn output<S: AsRef<OsStr>>(
    program: &str,
    args: &[S],
    env: &[(&str, &str)],
) -> io::Result<Output> {
    let (read, write) = pipe()?;
    let child = spawn(program, args, env, &write, search_path().as_deref())?;
    drop(write);
    let mut stdout = Vec::new();
    let read = File::from(read).read_to_end(&mut stdout);
    let status = child.finish()?;
    read?;
    Ok(Output { status, stdout })
}

struct Spawned {
    pid: libc::pid_t,
    report: File,
}

impl Spawned {
    fn finish(self) -> io::Result<ExitStatus> {
        let report = read_message::<8>(&self.report);
        let reaped = reap(self.pid);
        let report = report?.ok_or_else(|| {
            io::Error::new(
                io::ErrorKind::UnexpectedEof,
                "the process running the program ended without a result",
            )
        })?;
        reaped?;
        decode(report)
    }
}

fn spawn<S: AsRef<OsStr>>(
    program: &str,
    args: &[S],
    env: &[(&str, &str)],
    stdout: &OwnedFd,
    path: Option<&OsStr>,
) -> io::Result<Spawned> {
    let programs = candidates(program, path)?;
    let argv = std::iter::once(OsStr::new(program))
        .chain(args.iter().map(AsRef::as_ref))
        .map(c_string)
        .collect::<io::Result<Vec<_>>>()?;
    let envp = environment(env)?;
    let program_ptrs: Vec<_> = programs.iter().map(|program| program.as_ptr()).collect();
    let argv_ptrs = null_terminated(&argv);
    let envp_ptrs = null_terminated(&envp);

    let null = dev_null()?;
    let (exec_read, exec_write) = pipe()?;
    let (report_read, report_write) = pipe()?;
    let pid = unsafe {
        clone_exec(
            &program_ptrs,
            &argv_ptrs,
            &envp_ptrs,
            [null.as_raw_fd(), stdout.as_raw_fd(), null.as_raw_fd()],
            exec_write.as_raw_fd(),
            report_write.as_raw_fd(),
        )
    }?;
    drop(exec_write);
    drop(report_write);

    let child = Spawned {
        pid,
        report: File::from(report_read),
    };
    match read_message::<4>(&File::from(exec_read)) {
        Ok(None) => Ok(child),
        Ok(Some(errno)) => {
            let _ = reap(child.pid);
            Err(io::Error::from_raw_os_error(i32::from_ne_bytes(errno)))
        }
        Err(error) => {
            let _ = reap(child.pid);
            Err(error)
        }
    }
}

/// Safety: `programs`, `argv` and `envp` point at valid C strings, `argv` and
/// `envp` end with null, and every descriptor is above 2. Both processes are
/// copies of a multithreaded process, so they make only async-signal-safe
/// calls; a failed exec sends its errno to `exec_error`, and the process that
/// runs the program sends `[EXITED, wait status]` or `[FAILED, errno]` to
/// `report`.
unsafe fn clone_exec(
    programs: &[*const c_char],
    argv: &[*const c_char],
    envp: &[*const c_char],
    stdio: [RawFd; 3],
    exec_error: RawFd,
    report: RawFd,
) -> io::Result<libc::pid_t> {
    let clone = |exit_signal: libc::c_int| {
        let none: libc::c_ulong = 0;
        libc::syscall(
            libc::SYS_clone,
            exit_signal as libc::c_ulong,
            none,
            none,
            none,
            none,
        )
    };
    let errno = || *libc::__errno_location();
    let send = |fd: RawFd, bytes: &[u8]| {
        let mut sent = 0;
        while sent < bytes.len() {
            let n = libc::write(fd, bytes[sent..].as_ptr().cast(), bytes.len() - sent);
            if n > 0 {
                sent += n as usize;
            } else if n == 0 || errno() != libc::EINTR {
                break;
            }
        }
    };
    let result = |tag: i32, value: i32| {
        let mut message = [0u8; 8];
        message[..4].copy_from_slice(&tag.to_ne_bytes());
        message[4..].copy_from_slice(&value.to_ne_bytes());
        send(report, &message);
    };

    let mut blocked: libc::sigset_t = std::mem::zeroed();
    let mut caller: libc::sigset_t = std::mem::zeroed();
    libc::sigfillset(&mut blocked);
    libc::pthread_sigmask(libc::SIG_SETMASK, &blocked, &mut caller);
    let parent = clone(0);
    if parent != 0 {
        let error = io::Error::last_os_error();
        libc::pthread_sigmask(libc::SIG_SETMASK, &caller, std::ptr::null_mut());
        return if parent < 0 {
            Err(error)
        } else {
            Ok(parent as libc::pid_t)
        };
    }

    let program = clone(libc::SIGCHLD);
    if program == 0 {
        let default = KernelSigaction {
            handler: libc::SIG_DFL,
            ..std::mem::zeroed()
        };
        for signal in 1..=64 {
            let mut action: KernelSigaction = std::mem::zeroed();
            if rt_sigaction(signal, std::ptr::null(), &mut action) == 0
                && (signal == libc::SIGPIPE
                    || ![libc::SIG_DFL, libc::SIG_IGN].contains(&action.handler))
            {
                rt_sigaction(signal, &default, std::ptr::null_mut());
            }
        }
        libc::pthread_sigmask(libc::SIG_SETMASK, &caller, std::ptr::null_mut());
        let mut failure = libc::ENOENT;
        if stdio
            .iter()
            .zip(0..)
            .all(|(&fd, target)| libc::dup2(fd, target) == target)
        {
            for &program in programs {
                libc::execve(program, argv.as_ptr(), envp.as_ptr());
                match errno() {
                    libc::EACCES => failure = libc::EACCES,
                    libc::ENOENT
                    | libc::ESTALE
                    | libc::ENOTDIR
                    | libc::ENODEV
                    | libc::ETIMEDOUT => {}
                    other => {
                        failure = other;
                        break;
                    }
                }
            }
        } else {
            failure = errno();
        }
        send(exec_error, &failure.to_ne_bytes());
        libc::_exit(127)
    }
    if program < 0 {
        result(FAILED, errno());
        libc::_exit(0);
    }

    // This process never execs, so close-on-exec never closes what it
    // inherited; a descriptor kept here would hold another call's pipe open.
    let close_range = |first: RawFd, last: libc::c_uint| {
        let (first, last, flags) = (
            first as libc::c_ulong,
            last as libc::c_ulong,
            0 as libc::c_ulong,
        );
        libc::syscall(libc::SYS_close_range, first, last, flags) == 0
    };
    let closed =
        close_range(0, report as libc::c_uint - 1) && close_range(report + 1, libc::c_uint::MAX);
    if !closed {
        let mut limit: libc::rlimit = std::mem::zeroed();
        libc::getrlimit(libc::RLIMIT_NOFILE, &mut limit);
        for fd in (0..limit.rlim_cur.min(1 << 20) as RawFd).filter(|&fd| fd != report) {
            libc::close(fd);
        }
    }

    let mut wait_status: libc::c_int = 0;
    loop {
        if libc::waitpid(program as libc::pid_t, &mut wait_status, 0) == program as libc::pid_t {
            result(EXITED, wait_status);
            libc::_exit(0);
        }
        if errno() != libc::EINTR {
            result(FAILED, errno());
            libc::_exit(0);
        }
    }
}

#[cfg(not(any(target_arch = "x86_64", target_arch = "aarch64")))]
compile_error!("KernelSigaction has the x86_64 and aarch64 layout");

/// The kernel's `struct sigaction`. glibc's `sigaction()` takes a lock for
/// SIGABRT that a copy of a multithreaded process can inherit held.
#[repr(C)]
struct KernelSigaction {
    handler: libc::sighandler_t,
    flags: libc::c_ulong,
    restorer: usize,
    mask: u64,
}

unsafe fn rt_sigaction(
    signal: libc::c_int,
    action: *const KernelSigaction,
    old: *mut KernelSigaction,
) -> libc::c_long {
    let size = std::mem::size_of::<u64>() as libc::c_ulong;
    libc::syscall(
        libc::SYS_rt_sigaction,
        signal as libc::c_long,
        action,
        old,
        size,
    )
}

fn decode(report: [u8; 8]) -> io::Result<ExitStatus> {
    let field = |at: usize| i32::from_ne_bytes(report[at..at + 4].try_into().unwrap());
    match field(0) {
        EXITED => Ok(ExitStatus::from_raw(field(4))),
        FAILED => Err(io::Error::from_raw_os_error(field(4))),
        tag => Err(io::Error::new(
            io::ErrorKind::InvalidData,
            format!("unknown result {tag} from the process running the program"),
        )),
    }
}

/// `None` only for an end of file before any byte.
fn read_message<const N: usize>(mut file: &File) -> io::Result<Option<[u8; N]>> {
    let mut message = [0u8; N];
    let mut filled = 0;
    while filled < N {
        match file.read(&mut message[filled..]) {
            Ok(0) if filled == 0 => return Ok(None),
            Ok(0) => {
                return Err(io::Error::new(
                    io::ErrorKind::UnexpectedEof,
                    format!("a {N} byte message ended after {filled} bytes"),
                ))
            }
            Ok(read) => filled += read,
            Err(error) if error.kind() == io::ErrorKind::Interrupted => {}
            Err(error) => return Err(error),
        }
    }
    Ok(Some(message))
}

fn reap(pid: libc::pid_t) -> io::Result<()> {
    let mut status = 0;
    loop {
        if unsafe { libc::waitpid(pid, &mut status, libc::__WALL) } == pid {
            return Ok(());
        }
        let error = io::Error::last_os_error();
        if error.kind() != io::ErrorKind::Interrupted {
            return Err(error);
        }
    }
}

fn search_path() -> Option<OsString> {
    std::env::var_os("PATH")
}

/// The paths execvp tries, in order, with its default when PATH is unset.
fn candidates(program: &str, path: Option<&OsStr>) -> io::Result<Vec<CString>> {
    if program.contains('/') {
        return Ok(vec![c_string(OsStr::new(program))?]);
    }
    let default;
    let path = match path {
        Some(path) => path,
        None => {
            default = default_search_path();
            &default
        }
    };
    std::env::split_paths(path)
        .map(|dir| c_string(dir.join(program).as_os_str()))
        .collect()
}

fn default_search_path() -> OsString {
    let len = unsafe { libc::confstr(libc::_CS_PATH, std::ptr::null_mut(), 0) };
    let mut value = vec![0u8; len];
    if len == 0 || unsafe { libc::confstr(libc::_CS_PATH, value.as_mut_ptr().cast(), len) } != len {
        return OsString::new();
    }
    value.pop();
    OsString::from_vec(value)
}

fn environment(overrides: &[(&str, &str)]) -> io::Result<Vec<CString>> {
    let mut vars: Vec<(OsString, OsString)> = std::env::vars_os()
        .filter(|(name, _)| !overrides.iter().any(|(key, _)| name == key))
        .collect();
    vars.extend(
        overrides
            .iter()
            .map(|&(key, value)| (key.into(), value.into())),
    );
    vars.iter()
        .map(|(name, value)| {
            let mut entry = name.clone();
            entry.push("=");
            entry.push(value);
            c_string(&entry)
        })
        .collect()
}

fn c_string(value: &OsStr) -> io::Result<CString> {
    CString::new(value.as_bytes())
        .map_err(|error| io::Error::new(io::ErrorKind::InvalidInput, error))
}

fn null_terminated(values: &[CString]) -> Vec<*const c_char> {
    values
        .iter()
        .map(|value| value.as_ptr())
        .chain(std::iter::once(std::ptr::null()))
        .collect()
}

fn dev_null() -> io::Result<OwnedFd> {
    let null = OpenOptions::new()
        .read(true)
        .write(true)
        .open(Path::new("/dev/null"))?;
    above_stdio(null.into())
}

fn pipe() -> io::Result<(OwnedFd, OwnedFd)> {
    let mut fds = [0; 2];
    if unsafe { libc::pipe2(fds.as_mut_ptr(), libc::O_CLOEXEC) } != 0 {
        return Err(io::Error::last_os_error());
    }
    let (read, write) = unsafe { (OwnedFd::from_raw_fd(fds[0]), OwnedFd::from_raw_fd(fds[1])) };
    Ok((above_stdio(read)?, above_stdio(write)?))
}

/// With a standard descriptor closed, a new one can take its number and be
/// overwritten by an earlier redirection in the child.
fn above_stdio(fd: OwnedFd) -> io::Result<OwnedFd> {
    if fd.as_raw_fd() > 2 {
        return Ok(fd);
    }
    let moved = unsafe { libc::fcntl(fd.as_raw_fd(), libc::F_DUPFD_CLOEXEC, 3) };
    if moved < 0 {
        return Err(io::Error::last_os_error());
    }
    Ok(unsafe { OwnedFd::from_raw_fd(moved) })
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::os::unix::fs::PermissionsExt;
    use std::path::PathBuf;
    use std::sync::Mutex;

    /// Held by tests whose thread waits for any child, and by tests whose
    /// plain children such a wait would take.
    static PLAIN_CHILDREN: Mutex<()> = Mutex::new(());

    fn plain_children() -> std::sync::MutexGuard<'static, ()> {
        PLAIN_CHILDREN
            .lock()
            .unwrap_or_else(|poison| poison.into_inner())
    }

    fn start(program: &str, args: &[&str], path: Option<&OsStr>) -> io::Result<Spawned> {
        spawn(program, args, &[], &dev_null()?, path)
    }

    fn run_in(program: &str, path: &Path) -> io::Result<ExitStatus> {
        start(program, &[], Some(path.as_os_str()))?.finish()
    }

    fn scratch(name: &str) -> PathBuf {
        let dir = std::env::temp_dir().join(format!("child_{name}_{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        dir
    }

    fn script(path: &Path, body: &str, mode: u32) {
        std::fs::write(path, format!("#!/bin/sh\n{body}\n")).unwrap();
        std::fs::set_permissions(path, std::fs::Permissions::from_mode(mode)).unwrap();
    }

    /// The pid of the exited child, or 0 under `WNOHANG` while it runs.
    fn waitid(pid: libc::pid_t, options: libc::c_int) -> io::Result<libc::pid_t> {
        let mut info: libc::siginfo_t = unsafe { std::mem::zeroed() };
        let result = unsafe {
            libc::waitid(
                libc::P_PID,
                pid as libc::id_t,
                &mut info,
                libc::WEXITED | libc::WNOWAIT | options,
            )
        };
        if result == 0 {
            Ok(unsafe { info.si_pid() })
        } else {
            Err(io::Error::last_os_error())
        }
    }

    fn signal_set(status: &str, field: &str) -> u64 {
        let line = status.lines().find(|line| line.starts_with(field)).unwrap();
        u64::from_str_radix(line[field.len()..].trim(), 16).unwrap()
    }

    fn bit(signal: libc::c_int) -> u64 {
        1 << (signal - 1)
    }

    #[test]
    fn a_plain_wait_cannot_see_or_reap_the_child() {
        let child = start("true", &[], search_path().as_deref()).unwrap();
        waitid(child.pid, libc::__WALL).unwrap();
        let plain = waitid(child.pid, libc::WNOHANG).unwrap_err();
        assert_eq!(plain.raw_os_error(), Some(libc::ECHILD));
        assert!(child.finish().unwrap().success());
    }

    #[test]
    fn a_concurrent_wait_for_any_child_takes_none_of_ours() {
        let _plain = plain_children();
        let mut other = std::process::Command::new("sleep")
            .arg("30")
            .spawn()
            .unwrap();
        let other_pid = other.id() as libc::pid_t;
        let reaper = std::thread::spawn(move || {
            let mut taken = Vec::new();
            loop {
                match unsafe { libc::wait(std::ptr::null_mut()) } {
                    pid if pid == other_pid => return taken,
                    pid if pid > 0 => taken.push(pid),
                    _ if io::Error::last_os_error().kind() == io::ErrorKind::Interrupted => {}
                    _ => return taken,
                }
            }
        });
        let results: Vec<_> = (0..50).map(|_| status("true", &[""; 0])).collect();
        other.kill().unwrap();
        assert_eq!(reaper.join().unwrap(), Vec::<libc::pid_t>::new());
        let taken_by_reaper = other.wait().unwrap_err();
        assert_eq!(taken_by_reaper.raw_os_error(), Some(libc::ECHILD));
        assert!(results
            .iter()
            .all(|result| result.as_ref().is_ok_and(ExitStatus::success)));
    }

    #[test]
    fn a_concurrent_posix_spawn_cannot_stall_the_program() {
        let _plain = plain_children();
        let stop = std::sync::Arc::new(std::sync::atomic::AtomicBool::new(false));
        let spawning = stop.clone();
        let spawner = std::thread::spawn(move || {
            while !spawning.load(std::sync::atomic::Ordering::Relaxed) {
                let _ = std::process::Command::new("true").status();
            }
        });
        let (done, finished) = std::sync::mpsc::channel();
        std::thread::spawn(move || {
            let results: Vec<_> = (0..200).map(|_| status("true", &[""; 0])).collect();
            let _ = done.send(results);
        });
        let results = finished.recv_timeout(std::time::Duration::from_secs(20));
        stop.store(true, std::sync::atomic::Ordering::Relaxed);
        spawner.join().unwrap();
        let results = results.expect("a command stalled before it could exec");
        assert!(results
            .iter()
            .all(|result| result.as_ref().is_ok_and(ExitStatus::success)));
    }

    #[test]
    fn a_hung_command_holds_no_other_calls_pipe() {
        let (read, write) = pipe().unwrap();
        let hung = start("sleep", &["2"], search_path().as_deref()).unwrap();
        drop(write);
        let mut poll = libc::pollfd {
            fd: read.as_raw_fd(),
            events: libc::POLLIN,
            revents: 0,
        };
        let ready = unsafe { libc::poll(&mut poll, 1, 1000) };
        let running = waitid(hung.pid, libc::__WALL | libc::WNOHANG).unwrap() == 0;
        let mut rest = Vec::new();
        let ended = ready == 1
            && File::from(read)
                .read_to_end(&mut rest)
                .is_ok_and(|n| n == 0);
        assert!(hung.finish().unwrap().success());
        assert!(running, "the call returned only after the command ended");
        assert!(ended, "another call's pipe stayed open while a command ran");
    }

    #[test]
    fn the_program_keeps_the_callers_mask_and_ignored_signals() {
        std::thread::spawn(|| {
            let mut usr1: libc::sigset_t = unsafe { std::mem::zeroed() };
            unsafe {
                libc::sigemptyset(&mut usr1);
                libc::sigaddset(&mut usr1, libc::SIGUSR1);
                libc::pthread_sigmask(libc::SIG_BLOCK, &usr1, std::ptr::null_mut());
                libc::signal(libc::SIGUSR2, libc::SIG_IGN);
            }
            let thread = || std::fs::read_to_string("/proc/thread-self/status").unwrap();
            let before = signal_set(&thread(), "SigBlk:");
            let ours = signal_set(
                &std::fs::read_to_string("/proc/self/status").unwrap(),
                "SigIgn:",
            );
            let output = output("cat", &["/proc/self/status"], &[]);
            let after = signal_set(&thread(), "SigBlk:");
            unsafe { libc::signal(libc::SIGUSR2, libc::SIG_DFL) };
            let program = String::from_utf8(output.unwrap().stdout).unwrap();
            assert_ne!(
                ours & bit(libc::SIGPIPE),
                0,
                "the test runs with SIGPIPE ignored"
            );
            assert_ne!(before & bit(libc::SIGUSR1), 0);
            assert_eq!(signal_set(&program, "SigBlk:"), before);
            assert_eq!(after, before);
            let ignored = signal_set(&program, "SigIgn:");
            assert_ne!(ignored & bit(libc::SIGUSR2), 0);
            assert_eq!(ignored & bit(libc::SIGPIPE), 0);
        })
        .join()
        .unwrap();
    }

    #[test]
    fn a_report_tells_a_clean_end_from_a_short_or_failed_read() {
        let (read, write) = pipe().unwrap();
        drop(write);
        assert!(read_message::<8>(&File::from(read)).unwrap().is_none());

        let (read, write) = pipe().unwrap();
        io::Write::write_all(&mut File::from(write), &[1, 2]).unwrap();
        let short = read_message::<8>(&File::from(read)).unwrap_err();
        assert_eq!(short.kind(), io::ErrorKind::UnexpectedEof);

        let write_only = OpenOptions::new().write(true).open("/dev/null").unwrap();
        let failed = read_message::<8>(&write_only).unwrap_err();
        assert_eq!(failed.raw_os_error(), Some(libc::EBADF));
    }

    #[test]
    fn a_failure_report_carries_its_errno() {
        let message = |tag: i32, value: i32| {
            let mut message = [0u8; 8];
            message[..4].copy_from_slice(&tag.to_ne_bytes());
            message[4..].copy_from_slice(&value.to_ne_bytes());
            message
        };
        let failed = decode(message(FAILED, libc::EAGAIN)).unwrap_err();
        assert_eq!(failed.raw_os_error(), Some(libc::EAGAIN));
        assert_eq!(decode(message(EXITED, 3 << 8)).unwrap().code(), Some(3));
    }

    #[test]
    fn the_search_path_follows_execvp() {
        let names = |path: Option<&str>| -> Vec<String> {
            candidates("probe", path.map(OsStr::new))
                .unwrap()
                .into_iter()
                .map(|name| name.into_string().unwrap())
                .collect()
        };
        assert!(names(None).contains(&"/usr/bin/probe".to_owned()));
        assert_eq!(names(Some("/a::/b")), ["/a/probe", "probe", "/b/probe"]);
        assert_eq!(
            candidates("./probe", None).unwrap(),
            [CString::new("./probe").unwrap()]
        );
    }

    #[test]
    fn a_match_that_cannot_run_is_skipped_and_reported_like_execvp() {
        let denied = scratch("denied");
        let usable = scratch("usable");
        script(&denied.join("flclash-probe"), "exit 0", 0o644);
        script(&usable.join("flclash-probe"), "exit 7", 0o755);
        let both = std::env::join_paths([&denied, &usable]).unwrap();
        assert_eq!(
            run_in("flclash-probe", Path::new(&both)).unwrap().code(),
            Some(7)
        );
        let only_denied = run_in("flclash-probe", &denied).unwrap_err();
        assert_eq!(only_denied.raw_os_error(), Some(libc::EACCES));
        let _ = std::fs::remove_dir_all(denied);
        let _ = std::fs::remove_dir_all(usable);
    }

    #[test]
    fn a_closed_standard_descriptor_keeps_the_redirections_apart() {
        let _plain = plain_children();
        let result = scratch("closed_stdio").join("stdout");
        let ran = std::process::Command::new(std::env::current_exe().unwrap())
            .args([
                "--exact",
                "child::tests::closed_stdio_probe",
                "--include-ignored",
            ])
            .env("FLCLASH_CHILD_PROBE", &result)
            .stdout(std::process::Stdio::null())
            .status()
            .unwrap();
        assert!(ran.success());
        assert_eq!(std::fs::read(&result).unwrap(), b"out\n");
        let _ = std::fs::remove_dir_all(result.parent().unwrap());
    }

    #[test]
    #[ignore = "run by a_closed_standard_descriptor_keeps_the_redirections_apart"]
    fn closed_stdio_probe() {
        let Some(result) = std::env::var_os("FLCLASH_CHILD_PROBE") else {
            return;
        };
        unsafe {
            libc::close(0);
            libc::close(1);
        }
        let output = output("sh", &["-c", "echo out; echo err >&2"], &[]).unwrap();
        std::fs::write(result, output.stdout).unwrap();
        std::process::exit(0);
    }

    #[test]
    fn reports_the_exit_code() {
        assert_eq!(status("sh", &["-c", "exit 3"]).unwrap().code(), Some(3));
    }

    #[test]
    fn captures_standard_output_with_the_given_environment() {
        let output = output("sh", &["-c", "printf %s \"$LC_ALL\""], &[("LC_ALL", "C")]).unwrap();
        assert!(output.status.success());
        assert_eq!(output.stdout, b"C");
    }

    #[test]
    fn standard_input_is_empty() {
        let output = output("sh", &["-c", "wc -c"], &[]).unwrap();
        assert_eq!(String::from_utf8_lossy(&output.stdout).trim(), "0");
    }

    #[test]
    fn a_program_missing_from_path_is_not_found() {
        let error = status("flclash-no-such-program", &[""; 0]).unwrap_err();
        assert_eq!(error.kind(), io::ErrorKind::NotFound);
    }

    #[test]
    fn a_failed_exec_returns_its_errno() {
        let error = status("/dev/null", &[""; 0]).unwrap_err();
        assert_eq!(error.raw_os_error(), Some(libc::EACCES));
    }
}
