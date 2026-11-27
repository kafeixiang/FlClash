use serde::{Deserialize, Serialize};

#[cfg(not(target_os = "linux"))]
const CORE_PIPE_PREFIX: &str = r"\\.\pipe\FlClashCore_";
#[cfg(target_os = "linux")]
const CORE_SOCKET_SUFFIX: &str = ".sock";

pub(super) const PROTOCOL_VERSION_HEADER: &str = "x-flclash-helper-protocol";
#[cfg(windows)]
pub(super) const PROTOCOL_VERSION: &str = "10";
#[cfg(not(windows))]
pub(super) const PROTOCOL_VERSION: &str = "7";
pub(super) const MAX_REQUEST_BODY_BYTES: u64 = 4096;

#[derive(Debug, Deserialize, Serialize, Clone)]
#[serde(deny_unknown_fields)]
pub struct StartParams {
    pub address: String,
    #[serde(rename = "sessionId")]
    pub session_id: String,
}

#[derive(Debug, Deserialize, Serialize, Clone)]
#[serde(deny_unknown_fields)]
pub struct StopParams {
    #[serde(rename = "sessionId")]
    pub session_id: String,
}

#[derive(Debug, Deserialize)]
#[serde(deny_unknown_fields)]
pub(super) struct PingParams {
    #[serde(rename = "coreSha256")]
    pub(super) core_sha256: String,
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
pub(super) struct StartResponse {
    pub(super) session_id: String,
    pub(super) pid: u32,
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
pub(super) struct StopResponse {
    pub(super) session_id: String,
    pub(super) stopped: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub(super) reason: Option<&'static str>,
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
pub(super) struct ErrorDetails {
    pub(super) os_error: i32,
}

#[derive(Serialize)]
pub(super) struct ErrorResponse {
    pub(super) code: &'static str,
    pub(super) message: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub(super) details: Option<ErrorDetails>,
}

#[derive(Debug, PartialEq, Eq)]
pub(super) enum StopDecision {
    NotRunning,
    Stop,
    SessionMismatch,
}

#[cfg(not(target_os = "linux"))]
pub(super) fn is_allowed_core_address(address: &str) -> bool {
    let Some(suffix) = address.strip_prefix(CORE_PIPE_PREFIX) else {
        return false;
    };
    is_valid_session_id(suffix)
}

#[cfg(target_os = "linux")]
pub(super) fn is_allowed_core_address(address: &str) -> bool {
    let Some(name) = address.strip_suffix(CORE_SOCKET_SUFFIX) else {
        return false;
    };
    let Some((directory, id)) = name.rsplit_once('/') else {
        return false;
    };
    is_valid_session_id(id) && is_core_socket_directory(directory)
}

#[cfg(target_os = "linux")]
fn is_core_socket_directory(directory: &str) -> bool {
    if directory == "/tmp/FlClash" {
        return true;
    }
    let Some(user) = directory
        .strip_prefix("/run/user/")
        .and_then(|rest| rest.strip_suffix("/FlClash"))
    else {
        return false;
    };
    !user.is_empty() && user.len() <= 10 && user.bytes().all(|byte| byte.is_ascii_digit())
}

pub(super) fn is_valid_session_id(value: &str) -> bool {
    value.len() == 32
        && value
            .bytes()
            .all(|byte| byte.is_ascii_digit() || (b'a'..=b'f').contains(&byte))
}

pub(super) fn stop_decision(current: Option<&str>, requested: &str) -> StopDecision {
    match current {
        None => StopDecision::NotRunning,
        Some(session_id) if session_id == requested => StopDecision::Stop,
        Some(_) => StopDecision::SessionMismatch,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn protocol_uses_lowercase_session_ownership() {
        assert_eq!(PROTOCOL_VERSION, if cfg!(windows) { "10" } else { "7" });
        assert!(is_valid_session_id("0123456789abcdef0123456789abcdef"));
        assert!(!is_valid_session_id("ABCDEF0123456789abcdef0123456789"));
        assert!(!is_valid_session_id("0123456789abcdef"));
    }

    #[test]
    fn stop_decision_never_touches_another_session() {
        let requested = "0123456789abcdef0123456789abcdef";
        let other = "fedcba9876543210fedcba9876543210";

        assert_eq!(stop_decision(None, requested), StopDecision::NotRunning);
        assert_eq!(
            stop_decision(Some(requested), requested),
            StopDecision::Stop
        );
        assert_eq!(
            stop_decision(Some(other), requested),
            StopDecision::SessionMismatch
        );
    }

    #[cfg(not(target_os = "linux"))]
    #[test]
    fn only_accepts_random_core_pipe_namespace() {
        assert!(is_allowed_core_address(
            r"\\.\pipe\FlClashCore_0123456789abcdef0123456789abcdef"
        ));
        assert!(!is_allowed_core_address(r"\\.\pipe\FlClashCore"));
        assert!(!is_allowed_core_address(
            r"\\.\pipe\Other_0123456789abcdef0123456789abcdef"
        ));
        assert!(!is_allowed_core_address(
            r"\\.\pipe\FlClashCore_0123456789abcdef"
        ));
        assert!(!is_allowed_core_address(
            r"\\.\pipe\FlClashCore_0123456789abcdef0123456789abcdeg"
        ));
        assert!(!is_allowed_core_address(
            r"\\.\pipe\FlClashCore_ABCDEF0123456789abcdef0123456789"
        ));
    }

    #[cfg(target_os = "linux")]
    #[test]
    fn only_accepts_random_core_socket_namespace() {
        let id = "0123456789abcdef0123456789abcdef";
        assert!(is_allowed_core_address(&format!(
            "/run/user/1000/FlClash/{id}.sock"
        )));
        assert!(is_allowed_core_address(&format!("/tmp/FlClash/{id}.sock")));
        assert!(!is_allowed_core_address("/tmp/FlClashSocket_4821.sock"));
        assert!(!is_allowed_core_address(&format!("/tmp/{id}.sock")));
        assert!(!is_allowed_core_address(&format!("/tmp/FlClash/{id}")));
        assert!(!is_allowed_core_address(&format!(
            "/run/user//FlClash/{id}.sock"
        )));
        assert!(!is_allowed_core_address(&format!(
            "/run/user/1000/../FlClash/{id}.sock"
        )));
        assert!(!is_allowed_core_address(&format!(
            "/run/user/1000/FlClash/x/{id}.sock"
        )));
        assert!(!is_allowed_core_address(&format!(
            "/run/user/1000/Other/{id}.sock"
        )));
        assert!(!is_allowed_core_address(
            "/run/user/1000/FlClash/0123456789abcdef.sock"
        ));
        assert!(!is_allowed_core_address(
            "/run/user/1000/FlClash/ABCDEF0123456789abcdef0123456789.sock"
        ));
    }
}
