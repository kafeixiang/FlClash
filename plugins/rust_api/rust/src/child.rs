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
use std::os::unix::ffi::OsStrExt;
use std::os::unix::fs::PermissionsExt;
use std::os::unix::process::ExitStatusExt;
use std::path::PathBuf;
use std::process::{ExitStatus, Output};

pub fn status<S: AsRef<OsStr>>(program: &str, args: &[S]) -> io::Result<ExitStatus> {
    run(program, args, &[], false).map(|output| output.status)
}

pub fn output<S: AsRef<OsStr>>(
    program: &str,
    args: &[S],
    env: &[(&str, &str)],
) -> io::Result<Output> {
    run(program, args, env, true)
}

fn run<S: AsRef<OsStr>>(
    program: &str,
    args: &[S],
    env: &[(&str, &str)],
    capture: bool,
) -> io::Result<Output> {
    let child = spawn(program, args, env, capture)?;
    let read = child.read_output();
    let status = child.wait()?;
    Ok(Output {
        status,
        stdout: read?,
        stderr: Vec::new(),
    })
}

struct Spawned {
    pid: libc::pid_t,
    stdout: Option<File>,
    status: File,
}

impl Spawned {
    fn read_output(&self) -> io::Result<Vec<u8>> {
        let mut stdout = Vec::new();
        if let Some(mut pipe) = self.stdout.as_ref() {
            pipe.read_to_end(&mut stdout)?;
        }
        Ok(stdout)
    }

    fn wait(self) -> io::Result<ExitStatus> {
        let status = read_i32(&self.status);
        reap(self.pid)?;
        status
            .map(ExitStatus::from_raw)
            .ok_or_else(|| io::Error::other("the program's parent ended without its wait status"))
    }
}

fn spawn<S: AsRef<OsStr>>(
    program: &str,
    args: &[S],
    env: &[(&str, &str)],
    capture: bool,
) -> io::Result<Spawned> {
    let path = c_string(find_executable(program)?.as_os_str())?;
    let argv = std::iter::once(OsStr::new(program))
        .chain(args.iter().map(AsRef::as_ref))
        .map(c_string)
        .collect::<io::Result<Vec<_>>>()?;
    let envp = environment(env)?;
    let argv_ptrs = null_terminated(&argv);
    let envp_ptrs = null_terminated(&envp);

    let null = OpenOptions::new()
        .read(true)
        .write(true)
        .open("/dev/null")?;
    let (error_read, error_write) = pipe()?;
    let (status_read, status_write) = pipe()?;
    let (stdout_read, stdout_write) = if capture {
        let (read, write) = pipe()?;
        (Some(read), Some(write))
    } else {
        (None, None)
    };
    let stdout_fd = stdout_write
        .as_ref()
        .map_or(null.as_raw_fd(), AsRawFd::as_raw_fd);

    let pid = unsafe {
        clone_exec(
            &path,
            &argv_ptrs,
            &envp_ptrs,
            [null.as_raw_fd(), stdout_fd, null.as_raw_fd()],
            error_write.as_raw_fd(),
            status_write.as_raw_fd(),
        )
    }?;
    drop(error_write);
    drop(status_write);
    drop(stdout_write);

    let spawned = Spawned {
        pid,
        stdout: stdout_read.map(File::from),
        status: File::from(status_read),
    };
    match read_i32(&File::from(error_read)) {
        Some(errno) => {
            spawned.wait()?;
            Err(io::Error::from_raw_os_error(errno))
        }
        None => Ok(spawned),
    }
}

/// Safety: `argv` and `envp` hold valid C strings and end with null. Both
/// processes are copies of a multithreaded process, so they make only
/// async-signal-safe calls; a failed exec sends its errno to `error`.
unsafe fn clone_exec(
    path: &CString,
    argv: &[*const c_char],
    envp: &[*const c_char],
    stdio: [RawFd; 3],
    error: RawFd,
    status: RawFd,
) -> io::Result<libc::pid_t> {
    let clone = |exit_signal: libc::c_int| {
        libc::syscall(libc::SYS_clone, exit_signal as libc::c_ulong, 0, 0, 0, 0)
    };
    let parent = clone(0);
    if parent < 0 {
        return Err(io::Error::last_os_error());
    }
    if parent > 0 {
        return Ok(parent as libc::pid_t);
    }

    let mut signals: libc::sigset_t = std::mem::zeroed();
    libc::sigfillset(&mut signals);
    libc::pthread_sigmask(libc::SIG_SETMASK, &signals, std::ptr::null_mut());
    let program = clone(libc::SIGCHLD);
    if program == 0 {
        libc::sigemptyset(&mut signals);
        libc::pthread_sigmask(libc::SIG_SETMASK, &signals, std::ptr::null_mut());
        libc::signal(libc::SIGPIPE, libc::SIG_DFL);
        if stdio
            .iter()
            .zip(0..)
            .all(|(&fd, target)| libc::dup2(fd, target) == target)
        {
            libc::execve(path.as_ptr(), argv.as_ptr(), envp.as_ptr());
        }
    }
    if program <= 0 {
        let errno = (*libc::__errno_location()).to_ne_bytes();
        libc::write(error, errno.as_ptr().cast(), errno.len());
        libc::_exit(127);
    }
    libc::close(error);
    let mut wait_status: libc::c_int = 0;
    loop {
        if libc::waitpid(program as libc::pid_t, &mut wait_status, 0) == program as libc::pid_t {
            let bytes = wait_status.to_ne_bytes();
            libc::write(status, bytes.as_ptr().cast(), bytes.len());
            break;
        }
        if *libc::__errno_location() != libc::EINTR {
            break;
        }
    }
    libc::_exit(0)
}

fn read_i32(mut file: &File) -> Option<i32> {
    let mut bytes = [0u8; 4];
    loop {
        match file.read(&mut bytes) {
            Ok(4) => return Some(i32::from_ne_bytes(bytes)),
            Err(error) if error.kind() == io::ErrorKind::Interrupted => continue,
            _ => return None,
        }
    }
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

fn find_executable(program: &str) -> io::Result<PathBuf> {
    let executable = |path: &PathBuf| {
        std::fs::metadata(path)
            .is_ok_and(|meta| meta.is_file() && meta.permissions().mode() & 0o111 != 0)
    };
    if program.contains('/') {
        return Ok(PathBuf::from(program));
    }
    std::env::var_os("PATH")
        .iter()
        .flat_map(std::env::split_paths)
        .map(|dir| dir.join(program))
        .find(executable)
        .ok_or_else(|| io::Error::new(io::ErrorKind::NotFound, format!("{program} is not on PATH")))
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

fn pipe() -> io::Result<(OwnedFd, OwnedFd)> {
    let mut fds = [0; 2];
    if unsafe { libc::pipe2(fds.as_mut_ptr(), libc::O_CLOEXEC) } != 0 {
        return Err(io::Error::last_os_error());
    }
    Ok(unsafe { (OwnedFd::from_raw_fd(fds[0]), OwnedFd::from_raw_fd(fds[1])) })
}

#[cfg(test)]
mod tests {
    use super::*;

    fn waitid(pid: libc::pid_t, options: libc::c_int) -> io::Result<()> {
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
            Ok(())
        } else {
            Err(io::Error::last_os_error())
        }
    }

    #[test]
    fn a_plain_wait_cannot_see_or_reap_the_child() {
        let child = spawn("true", &[""; 0], &[], false).unwrap();
        waitid(child.pid, libc::__WALL).unwrap();
        let plain = waitid(child.pid, libc::WNOHANG).unwrap_err();
        assert_eq!(plain.raw_os_error(), Some(libc::ECHILD));
        assert!(child.wait().unwrap().success());
    }

    #[test]
    fn a_concurrent_wait_for_any_child_takes_none_of_ours() {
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
