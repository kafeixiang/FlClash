#[cfg(not(any(
    all(feature = "windows-service", target_os = "windows"),
    target_os = "linux"
)))]
use crate::service::core::{ensure_core_sha256_configured, release_managed_core_on_shutdown};
use crate::service::core::{
    probe_helper_path, reap_exited_core, release_managed_core, ManagedCore, VerifiedCore,
    EXPECTED_CORE_SHA256, MANAGED_CORE,
};
use crate::service::logs::{lock_surviving_poison, log_message, snapshot_logs};
use crate::service::protocol::{
    is_allowed_core_address, is_valid_session_id, stop_decision, ErrorDetails, ErrorResponse,
    PingParams, StartParams, StartResponse, StopDecision, StopParams, StopResponse,
    MAX_REQUEST_BODY_BYTES, PROTOCOL_VERSION, PROTOCOL_VERSION_HEADER,
};
use serde::Serialize;
use std::convert::Infallible;
#[cfg(all(
    not(all(feature = "windows-service", target_os = "windows")),
    not(target_os = "linux")
))]
use std::future::pending;
#[cfg(not(any(
    all(feature = "windows-service", target_os = "windows"),
    target_os = "linux"
)))]
use std::future::Future;
use std::io::{BufRead, Error};
use std::path::PathBuf;
use std::{io, thread};
use warp::http::StatusCode;
use warp::{Filter, Rejection, Reply};

#[cfg(not(any(
    all(feature = "windows-service", target_os = "windows"),
    target_os = "linux"
)))]
const LISTEN_PORT: u16 = 47890;

fn json_response<T: Serialize>(value: &T, status: StatusCode) -> warp::reply::Response {
    warp::reply::with_status(warp::reply::json(value), status).into_response()
}

fn error_response(
    code: &'static str,
    message: impl Into<String>,
    status: StatusCode,
) -> warp::reply::Response {
    json_response(
        &ErrorResponse {
            code,
            message: message.into(),
            details: None,
        },
        status,
    )
}

fn launch_failure_response(error: &Error) -> warp::reply::Response {
    json_response(
        &ErrorResponse {
            code: "processLaunchFailed",
            message: error.to_string(),
            details: error
                .raw_os_error()
                .map(|os_error| ErrorDetails { os_error }),
        },
        StatusCode::INTERNAL_SERVER_ERROR,
    )
}

fn start(start_params: StartParams) -> warp::reply::Response {
    if !is_allowed_core_address(&start_params.address) {
        return error_response(
            "invalidRequest",
            "invalid Core address",
            StatusCode::BAD_REQUEST,
        );
    }
    if !is_valid_session_id(&start_params.session_id) {
        return error_response(
            "invalidRequest",
            "invalid Core session ID",
            StatusCode::BAD_REQUEST,
        );
    }
    #[cfg(target_os = "linux")]
    if let Err(error) = super::linux::ensure_owner_socket(&start_params.address) {
        return error_response("invalidRequest", error.to_string(), StatusCode::BAD_REQUEST);
    }
    launch(start_params)
}

/// Releases the managed Core before anything else, so a request reaching this
/// point must already be accepted: a rejected one has to leave it running.
fn launch(start_params: StartParams) -> warp::reply::Response {
    let mut managed = lock_surviving_poison(&MANAGED_CORE);
    if let Err(error) = release_managed_core(&mut managed) {
        log_message(format!(
            "Helper could not release the managed Core: {error}"
        ));
        return error_response(
            "coreStopFailed",
            error.to_string(),
            StatusCode::INTERNAL_SERVER_ERROR,
        );
    }
    let core = match VerifiedCore::open() {
        Ok(core) => core,
        Err(error) => {
            return error_response(
                "coreVerificationFailed",
                error.to_string(),
                StatusCode::CONFLICT,
            )
        }
    };

    match core.spawn(&start_params.address, &start_params.session_id) {
        Ok(mut child) => {
            let process_id = child.id();
            if let Some(stderr) = child.stderr.take() {
                let reader = io::BufReader::new(stderr);
                let session_id = start_params.session_id.clone();
                thread::spawn(move || {
                    for line in reader.lines() {
                        match line {
                            Ok(output) => {
                                log_message(output);
                            }
                            Err(_) => {
                                break;
                            }
                        }
                    }
                    reap_exited_core(&session_id);
                });
            }
            *managed = match ManagedCore::adopt(start_params.session_id.clone(), child) {
                Ok(core) => Some(core),
                Err(error) => {
                    log_message(format!("Helper could not confine the Core: {error}"));
                    return error_response(
                        "internalError",
                        format!("Core confinement failed: {error}"),
                        StatusCode::INTERNAL_SERVER_ERROR,
                    );
                }
            };
            json_response(
                &StartResponse {
                    session_id: start_params.session_id,
                    pid: process_id,
                },
                StatusCode::OK,
            )
        }
        Err(e) => {
            log_message(e.to_string());
            launch_failure_response(&e)
        }
    }
}

fn stop_core(stop_params: StopParams) -> warp::reply::Response {
    if !is_valid_session_id(&stop_params.session_id) {
        return error_response(
            "invalidRequest",
            "invalid Core session ID",
            StatusCode::BAD_REQUEST,
        );
    }
    let mut managed = lock_surviving_poison(&MANAGED_CORE);
    match stop_decision(
        managed.as_ref().map(|core| core.session_id.as_str()),
        &stop_params.session_id,
    ) {
        StopDecision::NotRunning => json_response(
            &StopResponse {
                session_id: stop_params.session_id,
                stopped: false,
                reason: Some("notRunning"),
            },
            StatusCode::OK,
        ),
        StopDecision::SessionMismatch => json_response(
            &StopResponse {
                session_id: stop_params.session_id,
                stopped: false,
                reason: Some("sessionMismatch"),
            },
            StatusCode::CONFLICT,
        ),
        StopDecision::Stop => match release_managed_core(&mut managed) {
            Ok(()) => json_response(
                &StopResponse {
                    session_id: stop_params.session_id,
                    stopped: true,
                    reason: None,
                },
                StatusCode::OK,
            ),
            Err(error) => {
                log_message(format!("Helper could not stop the managed Core: {error}"));
                error_response(
                    "coreStopFailed",
                    error.to_string(),
                    StatusCode::INTERNAL_SERVER_ERROR,
                )
            }
        },
    }
}

fn get_logs() -> impl Reply {
    warp::reply::with_header(
        warp::reply::with_header(snapshot_logs(), "Content-Type", "text/plain; charset=utf-8"),
        "Cache-Control",
        "no-store",
    )
}

fn ping_response(result: Result<PathBuf, Error>) -> warp::reply::Response {
    let (value, status) = match result {
        Ok(path) => (path.to_string_lossy().into_owned(), StatusCode::OK),
        Err(error) => (error.to_string(), StatusCode::CONFLICT),
    };
    warp::reply::with_header(
        warp::reply::with_status(value, status),
        PROTOCOL_VERSION_HEADER,
        PROTOCOL_VERSION,
    )
    .into_response()
}

fn ping_core_sha256_mismatch() -> warp::reply::Response {
    warp::reply::with_header(
        error_response(
            "coreSha256Mismatch",
            "Core SHA256 mismatch",
            StatusCode::CONFLICT,
        ),
        PROTOCOL_VERSION_HEADER,
        PROTOCOL_VERSION,
    )
    .into_response()
}

fn ping(ping_params: PingParams) -> warp::reply::Response {
    if ping_params.core_sha256 != EXPECTED_CORE_SHA256 {
        log_message("Helper ping rejected a Core SHA256 mismatch".to_string());
        return ping_core_sha256_mismatch();
    }

    let result = probe_helper_path();
    if let Err(error) = &result {
        log_message(format!("Helper ping failed: {error}"));
    }
    ping_response(result)
}

async fn start_request(start_params: StartParams) -> Result<warp::reply::Response, Infallible> {
    Ok(
        match tokio::task::spawn_blocking(move || start(start_params)).await {
            Ok(response) => response,
            Err(error) => error_response(
                "internalError",
                format!("Core start task failed: {error}"),
                StatusCode::INTERNAL_SERVER_ERROR,
            ),
        },
    )
}

async fn stop_request(stop_params: StopParams) -> Result<warp::reply::Response, Infallible> {
    Ok(
        match tokio::task::spawn_blocking(move || stop_core(stop_params)).await {
            Ok(response) => response,
            Err(error) => error_response(
                "internalError",
                format!("Core stop task failed: {error}"),
                StatusCode::INTERNAL_SERVER_ERROR,
            ),
        },
    )
}

async fn ping_request(ping_params: PingParams) -> Result<warp::reply::Response, Infallible> {
    Ok(tokio::task::spawn_blocking(move || ping(ping_params))
        .await
        .unwrap_or_else(|error| {
            ping_response(Err(Error::other(format!(
                "Helper ping task failed: {error}"
            ))))
        }))
}

async fn handle_rejection(rejection: Rejection) -> Result<warp::reply::Response, Infallible> {
    if rejection.find::<ForbiddenClient>().is_some() {
        return Ok(warp::reply::with_header(
            error_response(
                "invalidRequest",
                "browser origins and non-local hosts are not allowed",
                StatusCode::FORBIDDEN,
            ),
            "connection",
            "close",
        )
        .into_response());
    }
    if rejection.find::<warp::reject::InvalidQuery>().is_some() {
        return Ok(warp::reply::with_header(
            error_response(
                "invalidRequest",
                "invalid ping query",
                StatusCode::BAD_REQUEST,
            ),
            PROTOCOL_VERSION_HEADER,
            PROTOCOL_VERSION,
        )
        .into_response());
    }
    if rejection
        .find::<warp::filters::body::BodyDeserializeError>()
        .is_some()
    {
        return Ok(error_response(
            "invalidRequest",
            "invalid JSON request body",
            StatusCode::BAD_REQUEST,
        ));
    }
    if rejection.find::<warp::reject::PayloadTooLarge>().is_some() {
        return Ok(warp::reply::with_header(
            error_response(
                "invalidRequest",
                "request body exceeds 4096 bytes",
                StatusCode::PAYLOAD_TOO_LARGE,
            ),
            "connection",
            "close",
        )
        .into_response());
    }
    if rejection.find::<warp::reject::LengthRequired>().is_some() {
        return Ok(error_response(
            "invalidRequest",
            "request body length is required",
            StatusCode::LENGTH_REQUIRED,
        ));
    }
    if rejection.is_not_found() {
        return Ok(error_response(
            "notFound",
            "Helper endpoint not found",
            StatusCode::NOT_FOUND,
        ));
    }
    if rejection.find::<warp::reject::InvalidHeader>().is_some() {
        return Ok(error_response(
            "invalidRequest",
            "invalid request header",
            StatusCode::BAD_REQUEST,
        ));
    }
    if rejection.find::<warp::reject::MethodNotAllowed>().is_some() {
        return Ok(error_response(
            "invalidRequest",
            "Helper endpoint does not accept this method",
            StatusCode::METHOD_NOT_ALLOWED,
        ));
    }
    Ok(error_response(
        "internalError",
        "unhandled Helper request rejection",
        StatusCode::INTERNAL_SERVER_ERROR,
    ))
}

#[derive(Debug)]
struct ForbiddenClient;

impl warp::reject::Reject for ForbiddenClient {}

pub(super) fn routes() -> impl Filter<Extract = (impl Reply,), Error = Infallible> + Clone {
    let native_client = warp::header::optional::<String>("origin")
        .and(warp::header::optional::<String>("host"))
        .and_then(|origin: Option<String>, host: Option<String>| async move {
            let local_host = host.is_none_or(|host| {
                host.parse::<warp::http::uri::Authority>()
                    .is_ok_and(|authority| {
                        ["127.0.0.1", "localhost", "FlClashHelperService"]
                            .iter()
                            .any(|host| authority.host().eq_ignore_ascii_case(host))
                    })
            });
            if origin.is_some() || !local_host {
                return Err(warp::reject::custom(ForbiddenClient));
            }
            Ok(())
        })
        .untuple_one();
    // Matching the path before the method keeps an unknown path rejecting as
    // "not found" instead of the method mismatch another endpoint reports.
    let api_ping = warp::path("ping")
        .and(warp::path::end())
        .and(warp::get())
        .and(warp::query::<PingParams>())
        .and_then(ping_request);

    let api_start = warp::path("start")
        .and(warp::path::end())
        .and(warp::post())
        .and(warp::body::content_length_limit(MAX_REQUEST_BODY_BYTES))
        .and(warp::body::json())
        .and_then(start_request);

    let api_stop = warp::path("stop")
        .and(warp::path::end())
        .and(warp::post())
        .and(warp::body::content_length_limit(MAX_REQUEST_BODY_BYTES))
        .and(warp::body::json())
        .and_then(stop_request);

    let api_logs = warp::path("logs")
        .and(warp::path::end())
        .and(warp::get())
        .map(get_logs);

    native_client
        .and(api_ping.or(api_start).or(api_stop).or(api_logs))
        .recover(handle_rejection)
}

#[cfg(all(
    not(all(feature = "windows-service", target_os = "windows")),
    not(target_os = "linux")
))]
pub async fn run_service() -> anyhow::Result<()> {
    run_service_until(pending(), || Ok(())).await
}

#[cfg(not(any(
    all(feature = "windows-service", target_os = "windows"),
    target_os = "linux"
)))]
async fn run_service_until<F, S>(shutdown: F, on_started: S) -> anyhow::Result<()>
where
    F: Future<Output = ()> + Send + 'static,
    S: FnOnce() -> anyhow::Result<()>,
{
    ensure_core_sha256_configured()?;

    let (_, server) = warp::serve(routes())
        .try_bind_with_graceful_shutdown(([127, 0, 0, 1], LISTEN_PORT), shutdown)
        .map_err(|error| anyhow::anyhow!("bind helper server: {error}"))?;
    on_started()?;
    server.await;
    release_managed_core_on_shutdown();

    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::service::core::test_support::{
        adopt_core, lock_process_state, spawn_placeholder_core,
    };

    #[cfg(not(target_os = "linux"))]
    const ALLOWED_CORE_ADDRESS: &str = r"\\.\pipe\FlClashCore_0123456789abcdef0123456789abcdef";
    #[cfg(target_os = "linux")]
    const ALLOWED_CORE_ADDRESS: &str =
        "/run/user/1000/FlClash/0123456789abcdef0123456789abcdef.sock";

    #[tokio::test]
    async fn ping_returns_running_helper_path_for_verified_core() {
        let response = ping_response(Ok(PathBuf::from("FlClashHelperService.exe")));

        assert_eq!(response.status(), StatusCode::OK);
        assert_eq!(
            response.headers().get(PROTOCOL_VERSION_HEADER).unwrap(),
            PROTOCOL_VERSION
        );
        assert_eq!(
            warp::hyper::body::to_bytes(response.into_body())
                .await
                .unwrap(),
            "FlClashHelperService.exe"
        );
    }

    #[tokio::test]
    async fn ping_response_renders_core_verification_error() {
        let response = ping_response(Err(Error::other("Core executable SHA256 mismatch")));

        assert_eq!(response.status(), StatusCode::CONFLICT);
        assert_eq!(
            response.headers().get(PROTOCOL_VERSION_HEADER).unwrap(),
            PROTOCOL_VERSION
        );
        assert_eq!(
            warp::hyper::body::to_bytes(response.into_body())
                .await
                .unwrap(),
            "Core executable SHA256 mismatch"
        );
    }

    #[tokio::test]
    async fn unknown_endpoints_are_not_found() {
        let response = warp::test::request()
            .method("GET")
            .path("/nope")
            .reply(&routes())
            .await;

        assert_eq!(response.status(), StatusCode::NOT_FOUND);
    }

    #[tokio::test]
    async fn known_endpoints_reject_the_wrong_method() {
        let response = warp::test::request()
            .method("POST")
            .path("/ping")
            .reply(&routes())
            .await;

        assert_eq!(response.status(), StatusCode::METHOD_NOT_ALLOWED);
    }

    #[tokio::test]
    async fn ping_is_available_without_authentication() {
        let response = warp::test::request()
            .method("GET")
            .path(&format!("/ping?coreSha256={EXPECTED_CORE_SHA256}"))
            .reply(&routes())
            .await;

        assert!(response.status() == StatusCode::OK || response.status() == StatusCode::CONFLICT);
        assert_eq!(
            response.headers().get(PROTOCOL_VERSION_HEADER).unwrap(),
            PROTOCOL_VERSION
        );
    }

    #[tokio::test]
    async fn ping_requires_the_core_sha256_query_parameter() {
        let response = warp::test::request()
            .method("GET")
            .path("/ping")
            .reply(&routes())
            .await;

        assert_eq!(response.status(), StatusCode::BAD_REQUEST);
        assert_eq!(
            response.headers().get(PROTOCOL_VERSION_HEADER).unwrap(),
            PROTOCOL_VERSION
        );
    }

    #[tokio::test]
    async fn ping_rejects_a_core_sha256_that_does_not_match() {
        let requested = if EXPECTED_CORE_SHA256.starts_with('0') {
            format!("1{}", EXPECTED_CORE_SHA256.get(1..).unwrap_or(""))
        } else {
            format!("0{}", EXPECTED_CORE_SHA256.get(1..).unwrap_or(""))
        };
        assert_ne!(requested, EXPECTED_CORE_SHA256);

        let response = warp::test::request()
            .method("GET")
            .path(&format!("/ping?coreSha256={requested}"))
            .reply(&routes())
            .await;

        assert_eq!(response.status(), StatusCode::CONFLICT);
        assert_eq!(
            response.headers().get(PROTOCOL_VERSION_HEADER).unwrap(),
            PROTOCOL_VERSION
        );
        let body: serde_json::Value = serde_json::from_slice(response.body()).unwrap();
        assert_eq!(body["code"], "coreSha256Mismatch");
    }

    #[tokio::test]
    async fn logs_are_available_without_authentication() {
        let response = warp::test::request()
            .method("GET")
            .path("/logs")
            .reply(&routes())
            .await;

        assert_eq!(response.status(), StatusCode::OK);
        assert_eq!(
            response.headers().get("content-type").unwrap(),
            "text/plain; charset=utf-8"
        );
        assert_eq!(response.headers().get("cache-control").unwrap(), "no-store");
    }

    #[tokio::test]
    async fn a_launch_failure_carries_the_os_error_code() {
        let response = launch_failure_response(&Error::from_raw_os_error(577));

        assert_eq!(response.status(), StatusCode::INTERNAL_SERVER_ERROR);
        let body: serde_json::Value = serde_json::from_slice(
            &warp::hyper::body::to_bytes(response.into_body())
                .await
                .unwrap(),
        )
        .unwrap();
        assert_eq!(body["code"], "processLaunchFailed");
        assert_eq!(body["details"]["osError"], 577);
    }

    #[tokio::test]
    async fn a_launch_failure_without_an_os_error_omits_the_details() {
        let response = launch_failure_response(&Error::other("spawn refused"));

        let body: serde_json::Value = serde_json::from_slice(
            &warp::hyper::body::to_bytes(response.into_body())
                .await
                .unwrap(),
        )
        .unwrap();
        assert_eq!(body["message"], "spawn refused");
        assert!(body.get("details").is_none());
    }

    #[tokio::test]
    async fn start_rejects_a_caller_supplied_core_argument() {
        let response = warp::test::request()
            .method("POST")
            .path("/start")
            .header("content-type", "application/json")
            .body(format!(
                r#"{{"address":{},"sessionId":"0123456789abcdef0123456789abcdef","path":"attacker.exe"}}"#,
                serde_json::to_string(ALLOWED_CORE_ADDRESS).unwrap()
            ))
            .reply(&routes())
            .await;

        assert_eq!(response.status(), StatusCode::BAD_REQUEST);
        let body: serde_json::Value = serde_json::from_slice(response.body()).unwrap();
        assert_eq!(body["code"], "invalidRequest");
    }

    #[tokio::test]
    #[allow(clippy::await_holding_lock)]
    async fn launch_releases_the_managed_core_before_rejecting_an_unverified_core() {
        let _state = lock_process_state();
        *lock_surviving_poison(&MANAGED_CORE) = Some(
            ManagedCore::adopt(
                "fedcba9876543210fedcba9876543210".to_string(),
                spawn_placeholder_core(),
            )
            .unwrap(),
        );

        let response = launch(StartParams {
            address: ALLOWED_CORE_ADDRESS.to_string(),
            session_id: "0123456789abcdef0123456789abcdef".to_string(),
        });

        assert_eq!(response.status(), StatusCode::CONFLICT);
        assert!(lock_surviving_poison(&MANAGED_CORE).is_none());
        let body: serde_json::Value = serde_json::from_slice(
            &warp::hyper::body::to_bytes(response.into_body())
                .await
                .unwrap(),
        )
        .unwrap();
        assert_eq!(body["code"], "coreVerificationFailed");
    }

    #[tokio::test]
    #[allow(clippy::await_holding_lock)]
    async fn stop_confirms_the_exit_before_reporting_success() {
        let _state = lock_process_state();
        let session_id = "0123456789abcdef0123456789abcdef";
        adopt_core(session_id);

        let response = warp::test::request()
            .method("POST")
            .path("/stop")
            .json(&StopParams {
                session_id: session_id.to_string(),
            })
            .reply(&routes())
            .await;

        assert_eq!(response.status(), StatusCode::OK);
        let body: serde_json::Value = serde_json::from_slice(response.body()).unwrap();
        assert_eq!(body["stopped"], true);
        assert!(body.get("reason").is_none());
        assert!(lock_surviving_poison(&MANAGED_CORE).is_none());
    }

    #[tokio::test]
    #[allow(clippy::await_holding_lock)]
    async fn stop_keeps_another_session_owned_and_running() {
        let _state = lock_process_state();
        adopt_core("fedcba9876543210fedcba9876543210");

        let response = warp::test::request()
            .method("POST")
            .path("/stop")
            .json(&StopParams {
                session_id: "0123456789abcdef0123456789abcdef".to_string(),
            })
            .reply(&routes())
            .await;

        assert_eq!(response.status(), StatusCode::CONFLICT);
        let body: serde_json::Value = serde_json::from_slice(response.body()).unwrap();
        assert_eq!(body["reason"], "sessionMismatch");

        let mut managed = lock_surviving_poison(&MANAGED_CORE);
        let core = managed.as_mut().expect("Core stays owned");
        assert_eq!(core.session_id, "fedcba9876543210fedcba9876543210");
        assert!(core.child.try_wait().unwrap().is_none());
        release_managed_core(&mut managed).unwrap();
    }

    #[tokio::test]
    async fn start_rejects_an_invalid_session_before_core_verification() {
        let response = warp::test::request()
            .method("POST")
            .path("/start")
            .json(&StartParams {
                address: ALLOWED_CORE_ADDRESS.to_string(),
                session_id: "ABCDEF0123456789abcdef0123456789".to_string(),
            })
            .reply(&routes())
            .await;

        assert_eq!(response.status(), StatusCode::BAD_REQUEST);
        let body: serde_json::Value = serde_json::from_slice(response.body()).unwrap();
        assert_eq!(body["code"], "invalidRequest");
    }

    #[tokio::test]
    #[allow(clippy::await_holding_lock)]
    async fn stop_is_available_without_authentication() {
        let _state = lock_process_state();
        let response = warp::test::request()
            .method("POST")
            .path("/stop")
            .json(&StopParams {
                session_id: "0123456789abcdef0123456789abcdef".to_string(),
            })
            .reply(&routes())
            .await;

        assert_eq!(response.status(), StatusCode::OK);
        let body: serde_json::Value = serde_json::from_slice(response.body()).unwrap();
        assert_eq!(body["sessionId"], "0123456789abcdef0123456789abcdef");
        assert_eq!(body["stopped"], false);
        assert_eq!(body["reason"], "notRunning");
    }

    #[tokio::test]
    async fn stop_requires_a_session_json_body() {
        let response = warp::test::request()
            .method("POST")
            .path("/stop")
            .body("")
            .reply(&routes())
            .await;

        assert_eq!(response.status(), StatusCode::BAD_REQUEST);
        let body: serde_json::Value = serde_json::from_slice(response.body()).unwrap();
        assert_eq!(body["code"], "invalidRequest");
    }

    #[tokio::test]
    async fn stop_rejects_unknown_fields() {
        let response = warp::test::request()
            .method("POST")
            .path("/stop")
            .header("content-type", "application/json")
            .body(r#"{"sessionId":"0123456789abcdef0123456789abcdef","force":true}"#)
            .reply(&routes())
            .await;

        assert_eq!(response.status(), StatusCode::BAD_REQUEST);
        let body: serde_json::Value = serde_json::from_slice(response.body()).unwrap();
        assert_eq!(body["code"], "invalidRequest");
    }

    #[tokio::test]
    async fn browser_origins_and_rebound_hosts_cannot_reach_any_endpoint() {
        for (method, path) in [
            ("GET", "/ping"),
            ("GET", "/logs"),
            ("POST", "/start"),
            ("POST", "/stop"),
        ] {
            for (header, value) in [
                ("origin", "https://attacker.test"),
                ("origin", "null"),
                ("host", "attacker.test:47890"),
            ] {
                let response = warp::test::request()
                    .method(method)
                    .path(path)
                    .header(header, value)
                    .reply(&routes())
                    .await;
                assert_eq!(response.status(), StatusCode::FORBIDDEN);
                assert!(response
                    .headers()
                    .get("access-control-allow-origin")
                    .is_none());
            }
        }
        for host in ["127.0.0.1:47890", "localhost:47890", "FlClashHelperService"] {
            let response = warp::test::request()
                .path("/logs")
                .header("host", host)
                .reply(&routes())
                .await;
            assert_eq!(response.status(), StatusCode::OK);
        }
    }

    #[tokio::test]
    async fn state_changes_are_size_limited() {
        let oversized = " ".repeat(MAX_REQUEST_BODY_BYTES as usize + 1);
        for path in ["/start", "/stop"] {
            let response = warp::test::request()
                .method("POST")
                .path(path)
                .body(&oversized)
                .reply(&routes())
                .await;
            assert_eq!(response.status(), StatusCode::PAYLOAD_TOO_LARGE);
            assert_eq!(response.headers()["connection"], "close");

            let response = warp::test::request()
                .method("POST")
                .path(path)
                .reply(&routes())
                .await;
            assert_eq!(response.status(), StatusCode::LENGTH_REQUIRED);
        }
    }

    mod wire_contract {
        use super::*;
        use std::collections::HashMap;
        use std::net::{Ipv4Addr, SocketAddr};
        use tokio::io::{AsyncReadExt, AsyncWriteExt};
        use tokio::net::TcpStream;
        use tokio::sync::oneshot;

        struct RawResponse {
            status: u16,
            headers: HashMap<String, String>,
            body: Vec<u8>,
        }

        async fn spawn_server() -> (SocketAddr, oneshot::Sender<()>) {
            let (shutdown_tx, shutdown_rx) = oneshot::channel::<()>();
            let (addr, server) = warp::serve(routes()).bind_with_graceful_shutdown(
                (Ipv4Addr::LOCALHOST, 0),
                async move {
                    let _ = shutdown_rx.await;
                },
            );
            tokio::spawn(server);
            (addr, shutdown_tx)
        }

        async fn send_raw(addr: SocketAddr, request: &[u8]) -> RawResponse {
            let mut stream = TcpStream::connect(addr).await.unwrap();
            stream.write_all(request).await.unwrap();
            let mut raw = Vec::new();
            stream.read_to_end(&mut raw).await.unwrap();
            let split = raw
                .windows(4)
                .position(|w| w == b"\r\n\r\n")
                .expect("HTTP response header terminator");
            let head = std::str::from_utf8(&raw[..split]).unwrap();
            let mut lines = head.split("\r\n");
            let status_line = lines.next().unwrap();
            let status = status_line
                .split_whitespace()
                .nth(1)
                .unwrap()
                .parse::<u16>()
                .unwrap();
            let mut headers = HashMap::new();
            for line in lines {
                if let Some((name, value)) = line.split_once(':') {
                    headers.insert(name.trim().to_ascii_lowercase(), value.trim().to_string());
                }
            }
            RawResponse {
                status,
                headers,
                body: raw[split + 4..].to_vec(),
            }
        }

        #[tokio::test]
        async fn wire_ping_valid_missing_extra_and_mismatch() {
            let (addr, shutdown) = spawn_server().await;

            let ok_or_conflict = send_raw(
                addr,
                format!(
                    "GET /ping?coreSha256={EXPECTED_CORE_SHA256} HTTP/1.1\r\n\
                     Host: 127.0.0.1:{}\r\n\
                     Connection: close\r\n\r\n",
                    addr.port()
                )
                .as_bytes(),
            )
            .await;
            assert!(ok_or_conflict.status == 200 || ok_or_conflict.status == 409);
            assert_eq!(
                ok_or_conflict
                    .headers
                    .get(PROTOCOL_VERSION_HEADER)
                    .map(String::as_str),
                Some(PROTOCOL_VERSION)
            );

            for path in ["/ping", "/ping?coreSha256=abc&extra=1"] {
                let bad = send_raw(
                    addr,
                    format!(
                        "GET {path} HTTP/1.1\r\n\
                         Host: localhost:{}\r\n\
                         Connection: close\r\n\r\n",
                        addr.port()
                    )
                    .as_bytes(),
                )
                .await;
                assert_eq!(bad.status, 400, "{path}");
                assert_eq!(
                    bad.headers.get(PROTOCOL_VERSION_HEADER).map(String::as_str),
                    Some(PROTOCOL_VERSION)
                );
                let body: serde_json::Value = serde_json::from_slice(&bad.body).unwrap();
                assert_eq!(body["code"], "invalidRequest");
            }

            let wrong = if EXPECTED_CORE_SHA256.starts_with('0') {
                format!("1{}", EXPECTED_CORE_SHA256.get(1..).unwrap_or(""))
            } else {
                format!("0{}", EXPECTED_CORE_SHA256.get(1..).unwrap_or(""))
            };
            let mismatch = send_raw(
                addr,
                format!(
                    "GET /ping?coreSha256={wrong} HTTP/1.1\r\n\
                     Host: FlClashHelperService\r\n\
                     Connection: close\r\n\r\n"
                )
                .as_bytes(),
            )
            .await;
            assert_eq!(mismatch.status, 409);
            assert_eq!(
                mismatch
                    .headers
                    .get(PROTOCOL_VERSION_HEADER)
                    .map(String::as_str),
                Some(PROTOCOL_VERSION)
            );
            let body: serde_json::Value = serde_json::from_slice(&mismatch.body).unwrap();
            assert_eq!(body["code"], "coreSha256Mismatch");

            let _ = shutdown.send(());
        }

        #[tokio::test]
        async fn wire_logs_and_not_found_and_method_not_allowed() {
            let (addr, shutdown) = spawn_server().await;

            let logs = send_raw(
                addr,
                b"GET /logs HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\n\r\n",
            )
            .await;
            assert_eq!(logs.status, 200);
            assert_eq!(
                logs.headers.get("content-type").map(String::as_str),
                Some("text/plain; charset=utf-8")
            );
            assert_eq!(
                logs.headers.get("cache-control").map(String::as_str),
                Some("no-store")
            );

            for (method, path) in [("GET", "/nope"), ("POST", "/nope"), ("GET", "/ping/extra")] {
                let resp = send_raw(
                    addr,
                    format!(
                        "{method} {path} HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n"
                    )
                    .as_bytes(),
                )
                .await;
                assert_eq!(resp.status, 404, "{method} {path}");
                let body: serde_json::Value = serde_json::from_slice(&resp.body).unwrap();
                assert_eq!(body["code"], "notFound");
            }

            for (method, path) in [
                ("POST", "/ping"),
                ("GET", "/start"),
                ("GET", "/stop"),
                ("POST", "/logs"),
            ] {
                let resp = send_raw(
                    addr,
                    format!(
                        "{method} {path} HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n"
                    )
                    .as_bytes(),
                )
                .await;
                assert_eq!(resp.status, 405, "{method} {path}");
                let body: serde_json::Value = serde_json::from_slice(&resp.body).unwrap();
                assert_eq!(body["code"], "invalidRequest");
            }

            let _ = shutdown.send(());
        }

        #[tokio::test]
        #[allow(clippy::await_holding_lock)]
        async fn wire_start_and_stop_body_limits_and_json_validation() {
            let _state = lock_process_state();
            let (addr, shutdown) = spawn_server().await;

            for path in ["/start", "/stop"] {
                let missing_len = send_raw(
                    addr,
                    format!(
                        "POST {path} HTTP/1.1\r\n\
                         Host: 127.0.0.1\r\n\
                         Content-Type: application/json\r\n\
                         Transfer-Encoding: chunked\r\n\
                         Connection: close\r\n\r\n\
                         2\r\n{{}}\r\n0\r\n\r\n"
                    )
                    .as_bytes(),
                )
                .await;
                assert_eq!(missing_len.status, 411, "{path}");
                let body: serde_json::Value = serde_json::from_slice(&missing_len.body).unwrap();
                assert_eq!(body["code"], "invalidRequest");

                let oversized = " ".repeat(MAX_REQUEST_BODY_BYTES as usize + 1);
                let too_large = send_raw(
                    addr,
                    format!(
                        "POST {path} HTTP/1.1\r\n\
                         Host: 127.0.0.1\r\n\
                         Content-Type: application/json\r\n\
                         Content-Length: {}\r\n\r\n{}",
                        oversized.len(),
                        oversized
                    )
                    .as_bytes(),
                )
                .await;
                assert_eq!(too_large.status, 413, "{path}");
                assert_eq!(
                    too_large
                        .headers
                        .get("connection")
                        .map(|v| v.to_ascii_lowercase())
                        .as_deref(),
                    Some("close")
                );
                let body: serde_json::Value = serde_json::from_slice(&too_large.body).unwrap();
                assert_eq!(body["code"], "invalidRequest");

                let malformed_json = send_raw(
                    addr,
                    format!(
                        "POST {path} HTTP/1.1\r\n\
                         Host: 127.0.0.1\r\n\
                         Content-Type: application/json\r\n\
                         Content-Length: 4\r\n\
                         Connection: close\r\n\r\n{{bad"
                    )
                    .as_bytes(),
                )
                .await;
                assert_eq!(malformed_json.status, 400, "{path}");
                let body: serde_json::Value = serde_json::from_slice(&malformed_json.body).unwrap();
                assert_eq!(body["code"], "invalidRequest");
            }

            let stop_payload = r#"{"sessionId":"0123456789abcdef0123456789abcdef"}"#;
            let stop_ok = send_raw(
                addr,
                format!(
                    "POST /stop HTTP/1.1\r\n\
                     Host: 127.0.0.1\r\n\
                     Content-Type: application/json\r\n\
                     Content-Length: {}\r\n\
                     Connection: close\r\n\r\n{stop_payload}",
                    stop_payload.len()
                )
                .as_bytes(),
            )
            .await;
            assert_eq!(stop_ok.status, 200);
            let body: serde_json::Value = serde_json::from_slice(&stop_ok.body).unwrap();
            assert_eq!(body["stopped"], false);
            assert_eq!(body["reason"], "notRunning");

            let _ = shutdown.send(());
        }

        #[tokio::test]
        async fn wire_origin_host_malformed_and_oversized_headers() {
            let (addr, shutdown) = spawn_server().await;

            for (header, value) in [
                ("Origin", "https://attacker.test"),
                ("Origin", "null"),
                ("Host", "attacker.test:47890"),
                ("Host", "127.0.0.1.evil.test"),
            ] {
                let host_line = if header == "Host" {
                    format!("Host: {value}\r\n")
                } else {
                    format!("Host: 127.0.0.1\r\n{header}: {value}\r\n")
                };
                let resp = send_raw(
                    addr,
                    format!("GET /logs HTTP/1.1\r\n{host_line}\r\n").as_bytes(),
                )
                .await;
                assert_eq!(resp.status, 403, "{header}: {value}");
                assert_eq!(
                    resp.headers
                        .get("connection")
                        .map(|v| v.to_ascii_lowercase())
                        .as_deref(),
                    Some("close")
                );
                assert!(!resp.headers.contains_key("access-control-allow-origin"));
                let body: serde_json::Value = serde_json::from_slice(&resp.body).unwrap();
                assert_eq!(body["code"], "invalidRequest");
            }

            let malformed = send_raw(addr, b"NOT_HTTP\r\n\r\n").await;
            assert_eq!(malformed.status, 400);

            let mut many_headers = String::from("GET /logs HTTP/1.1\r\nHost: 127.0.0.1\r\n");
            for i in 0..120 {
                many_headers.push_str(&format!("X-H-{i}: v\r\n"));
            }
            many_headers.push_str("\r\n");
            let too_many = send_raw(addr, many_headers.as_bytes()).await;
            assert_eq!(too_many.status, 431);

            let _ = shutdown.send(());
        }
    }
}
