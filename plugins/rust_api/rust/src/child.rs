//! While a `dart:io` process is alive, the Dart VM's exit code thread
//! (`runtime/bin/process_linux.cc`, `ExitCodeHandlerEntry`) loops on `wait()`
//! and reaps any child of the app, so a `std::process::Command` child fails its
//! own wait with `ECHILD`. A child with no exit signal is a clone child, which
//! `wait()` without `__WCLONE` or `__WALL` never reports (waitpid(2)).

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
    let status = wait(child.pid)?;
    Ok(Output {
        status,
        stdout: read?,
        stderr: Vec::new(),
    })
}

struct Spawned {
    pid: libc::pid_t,
    stdout: Option<File>,
}

impl Spawned {
    fn read_output(&self) -> io::Result<Vec<u8>> {
        let mut stdout = Vec::new();
        if let Some(mut pipe) = self.stdout.as_ref() {
            pipe.read_to_end(&mut stdout)?;
        }
        Ok(stdout)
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
    let (report_read, report_write) = pipe()?;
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
            report_write.as_raw_fd(),
        )
    }?;
    drop(report_write);
    drop(stdout_write);

    if let Some(errno) = exec_error(report_read) {
        wait(pid)?;
        return Err(io::Error::from_raw_os_error(errno));
    }
    Ok(Spawned {
        pid,
        stdout: stdout_read.map(File::from),
    })
}

/// Safety: `argv` and `envp` hold valid C strings and end with null. The child
/// is a copy of a multithreaded process, so it makes only async-signal-safe
/// calls; it sends a failed exec's errno to `report`.
unsafe fn clone_exec(
    path: &CString,
    argv: &[*const c_char],
    envp: &[*const c_char],
    stdio: [RawFd; 3],
    report: RawFd,
) -> io::Result<libc::pid_t> {
    let pid = libc::syscall(libc::SYS_clone, 0usize, 0usize, 0usize, 0usize, 0usize);
    if pid < 0 {
        return Err(io::Error::last_os_error());
    }
    if pid > 0 {
        return Ok(pid as libc::pid_t);
    }

    let mut unblocked: libc::sigset_t = std::mem::zeroed();
    libc::sigemptyset(&mut unblocked);
    libc::pthread_sigmask(libc::SIG_SETMASK, &unblocked, std::ptr::null_mut());
    libc::signal(libc::SIGPIPE, libc::SIG_DFL);
    if stdio
        .iter()
        .zip(0..)
        .all(|(&fd, target)| libc::dup2(fd, target) == target)
    {
        libc::execve(path.as_ptr(), argv.as_ptr(), envp.as_ptr());
    }
    let errno = (*libc::__errno_location()).to_ne_bytes();
    libc::write(report, errno.as_ptr().cast(), errno.len());
    libc::_exit(127)
}

fn exec_error(report: OwnedFd) -> Option<i32> {
    let mut errno = [0u8; 4];
    let mut report = File::from(report);
    loop {
        match report.read(&mut errno) {
            Ok(4) => return Some(i32::from_ne_bytes(errno)),
            Err(error) if error.kind() == io::ErrorKind::Interrupted => continue,
            _ => return None,
        }
    }
}

fn wait(pid: libc::pid_t) -> io::Result<ExitStatus> {
    let mut status = 0;
    loop {
        if unsafe { libc::waitpid(pid, &mut status, libc::__WALL) } == pid {
            return Ok(ExitStatus::from_raw(status));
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
        assert!(wait(child.pid).unwrap().success());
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
