#[cfg(target_os = "windows")]
use std::sync::atomic::{AtomicBool, AtomicI32, AtomicU32, AtomicU64, Ordering};
#[cfg(target_os = "windows")]
use std::sync::Mutex;
#[cfg(target_os = "windows")]
use std::time::Duration;

use serde::{Deserialize, Serialize};
use tauri::{AppHandle, Emitter, Manager};
use tracing::{debug, info, warn};

/// Get the pipe name used for MPV IPC (used by lib.rs when launching MPV).
/// This intentionally stays stable so external tools like SVP can discover MPV.
pub fn get_mpv_pipe_name() -> &'static str {
    &MPV_PIPE_NAME
}

#[allow(unused_imports)]
#[cfg(target_os = "windows")]
use windows::core::PCWSTR;
#[cfg(target_os = "windows")]
use windows::Win32::Foundation::{CloseHandle, HANDLE, WAIT_TIMEOUT};
#[cfg(target_os = "windows")]
use windows::Win32::Storage::FileSystem::{
    CreateFileW, ReadFile, WriteFile, FILE_FLAGS_AND_ATTRIBUTES, FILE_SHARE_MODE, OPEN_EXISTING,
};
#[cfg(target_os = "windows")]
use windows::Win32::System::Threading::{OpenProcess, WaitForSingleObject, PROCESS_SYNCHRONIZE};

static MPV_IPC_RUNNING: AtomicBool = AtomicBool::new(false);
static WATCHER_RUNNING: AtomicBool = AtomicBool::new(false);
#[cfg(target_os = "windows")]
static WATCHED_MPV_PID: AtomicU32 = AtomicU32::new(0);
#[cfg(target_os = "windows")]
static SPAWNED_MPV_PID: AtomicU32 = AtomicU32::new(0);
/// A player that announced shutdown. MPV keeps accepting IPC connections while
/// it closes, so the watcher must not attach to it again as if it were new.
#[cfg(target_os = "windows")]
static ENDED_MPV_PID: AtomicU32 = AtomicU32::new(0);
#[cfg(target_os = "windows")]
static EXPECTED_RIFE_PID: AtomicU32 = AtomicU32::new(0);
#[cfg(target_os = "windows")]
static EXPECTED_OPTIFLOW_PID: AtomicU32 = AtomicU32::new(0);
#[cfg(target_os = "windows")]
static EXPECTED_RIFE_MULTIPLIER: AtomicU32 = AtomicU32::new(0);
#[cfg(target_os = "windows")]
static SMART_NEXT_PENDING_REQUEST: once_cell::sync::Lazy<Mutex<Option<SmartNextPendingRequest>>> =
    once_cell::sync::Lazy::new(|| Mutex::new(None));
#[cfg(target_os = "windows")]
static RIFE_PLAYBACK_STATUS: once_cell::sync::Lazy<Mutex<Option<serde_json::Value>>> =
    once_cell::sync::Lazy::new(|| Mutex::new(None));
#[cfg(target_os = "windows")]
const RIFE_HEALTH_WARMUP: Duration = Duration::from_secs(5);
#[cfg(target_os = "windows")]
const RIFE_HEALTH_FAILURE_DEADLINE: Duration = Duration::from_secs(15);
#[cfg(target_os = "windows")]
const RIFE_HEALTH_REPORT_INTERVAL: Duration = Duration::from_secs(30);

#[cfg(any(target_os = "windows", test))]
#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
struct RifeTelemetry {
    pid: u32,
    updated_at: f64,
    mode: String,
    speed: f64,
    source_fps: f64,
    generated_fps: f64,
    generated_frames: u64,
    fallback_frames: u64,
    #[serde(default)]
    fallback_reason: Option<String>,
}

#[cfg(any(target_os = "windows", test))]
fn rife_state_path(pid: u32, kind: &str) -> std::path::PathBuf {
    std::env::temp_dir().join(format!("streamee-rife-{pid}-{kind}.json"))
}

/// Written by streamee_rife.py when the RIFE model does not start. MPV then
/// keeps the filter as a pass-through and does not load it again by itself.
#[cfg(any(target_os = "windows", test))]
#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
struct RifeStartupFailure {
    pid: u32,
    /// Time of the failure; identifies the report.
    #[serde(default)]
    failed_at: f64,
    #[serde(default)]
    error: String,
}

/// A report stays on disk when MPV moves to the next file, but the filter then
/// starts again. Ignore the old report until that start had time to finish.
#[cfg(any(target_os = "windows", test))]
fn rife_failure_is_current(
    failed_at: f64,
    previous_file_failure: Option<f64>,
    elapsed: Duration,
) -> bool {
    previous_file_failure != Some(failed_at) || elapsed >= RIFE_HEALTH_FAILURE_DEADLINE
}

/// How long to wait before each new start of a RIFE filter that failed to
/// start. A temporary TensorRT error (such as "enqueue error" while the GPU
/// is busy) usually clears in seconds. After the last delay the failure is
/// final for this file.
#[cfg(any(target_os = "windows", test))]
const RIFE_RESTART_DELAYS: [Duration; 3] = [
    Duration::from_secs(3),
    Duration::from_secs(15),
    Duration::from_secs(45),
];

#[cfg(any(target_os = "windows", test))]
fn rife_restart_delay(attempts: usize) -> Option<Duration> {
    RIFE_RESTART_DELAYS.get(attempts).copied()
}

#[cfg(any(target_os = "windows", test))]
fn parse_rife_startup_failure(bytes: &[u8], pid: u32) -> Option<RifeStartupFailure> {
    serde_json::from_slice::<RifeStartupFailure>(bytes)
        .ok()
        .filter(|failure| failure.pid == pid)
}

#[cfg(target_os = "windows")]
fn read_rife_startup_failure(pid: u32) -> Option<RifeStartupFailure> {
    let bytes = std::fs::read(rife_state_path(pid, "failed")).ok()?;
    parse_rife_startup_failure(&bytes, pid)
}

/// Load the RIFE filter again. MPV keeps a filter that failed as a permanent
/// pass-through, and reuses that object when the list does not change. A
/// toggle of the label disables the entry (MPV destroys the filter), and the
/// second toggle enables it again (MPV creates a new filter at the same place
/// in the list).
#[cfg(target_os = "windows")]
fn restart_rife_filter(pipe: HANDLE) -> bool {
    let toggle = || MpvCommand {
        command: vec![
            serde_json::json!("vf"),
            serde_json::json!("toggle"),
            serde_json::json!("@streamee-rife"),
        ],
        request_id: None,
    };
    // Read the state after each toggle and do not trust the replies: a toggle
    // that got no reply in time still runs, and MPV answers in order.
    match inspect_rife_filter(pipe) {
        Some(true) => {
            let _ = send_command(pipe, &toggle());
            if inspect_rife_filter(pipe) != Some(false) {
                return false;
            }
        }
        // An earlier attempt disabled the filter but could not enable it.
        Some(false) => {}
        None => return false,
    }
    let _ = send_command(pipe, &toggle());
    inspect_rife_filter(pipe) == Some(true)
}

#[cfg(any(target_os = "windows", test))]
fn valid_rife_telemetry(telemetry: &RifeTelemetry, pid: u32, now: f64) -> bool {
    let age = now - telemetry.updated_at;
    telemetry.pid == pid
        && (0.0..=3.0).contains(&age)
        && matches!(
            telemetry.mode.as_str(),
            "interpolating" | "trial" | "fallback"
        )
        && (0.01..=100.0).contains(&telemetry.speed)
        && telemetry.source_fps.is_finite()
        && telemetry.source_fps >= 0.0
        && telemetry.generated_fps.is_finite()
        && telemetry.generated_fps >= 0.0
}

#[cfg(target_os = "windows")]
fn read_rife_telemetry(pid: u32) -> Option<RifeTelemetry> {
    let bytes = std::fs::read(rife_state_path(pid, "status")).ok()?;
    let telemetry = serde_json::from_slice(&bytes).ok()?;
    let now = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .ok()?
        .as_secs_f64();
    valid_rife_telemetry(&telemetry, pid, now).then_some(telemetry)
}

#[cfg(any(target_os = "windows", test))]
fn rife_health_details(
    telemetry: Option<&RifeTelemetry>,
    paused: bool,
) -> (&'static str, &'static str, String) {
    if paused {
        return ("pending", "paused", "RIFE playback is paused".to_string());
    }
    match telemetry {
        Some(value) if value.mode == "fallback" && value.fallback_reason.as_deref() == Some("color-metadata") => (
            "fallback", "color-metadata",
            "RIFE is using source frames because this source lacks the color metadata needed for safe interpolation".to_string(),
        ),
        Some(value) if value.mode == "fallback" => (
            "fallback",
            "fallback",
            "RIFE is temporarily using source frames while processing capacity is limited"
                .to_string(),
        ),
        Some(value) if value.mode == "interpolating" => (
            "active",
            "interpolating",
            format!(
                "RIFE interpolation is active at {:.1} fps ({:.1} generated frames/s)",
                value.source_fps + value.generated_fps,
                value.generated_fps
            ),
        ),
        Some(_) => (
            "pending",
            "trial",
            "RIFE is checking available processing capacity".to_string(),
        ),
        None => (
            "pending",
            "unknown",
            "RIFE filter is loaded; waiting for interpolation telemetry".to_string(),
        ),
    }
}

#[derive(Debug, Clone, Copy, Serialize)]
#[serde(rename_all = "lowercase")]
pub enum SmartEpisodeDirection {
    Next,
    Previous,
}

#[derive(Debug, Clone, Copy, Deserialize, Serialize, PartialEq, Eq)]
#[serde(rename_all = "lowercase")]
pub enum PlayerDetectedSegmentKind {
    Intro,
    Recap,
    Outro,
}

#[derive(Debug, Clone, Deserialize, Serialize)]
pub struct PlayerDetectedSegment {
    pub kind: PlayerDetectedSegmentKind,
    pub start_sec: f64,
    pub end_sec: f64,
    pub source: Option<String>,
}

/// A specific episode that the user selected in the MPV episode menu.
#[derive(Debug, Clone, Copy, Serialize, PartialEq, Eq)]
pub struct SmartEpisodeTarget {
    pub season: u32,
    pub episode: u32,
}

/// Parses the "season:episode" value that the MPV episode menu writes.
#[cfg_attr(not(target_os = "windows"), allow(dead_code))]
fn parse_smart_episode_target(value: &str) -> Option<SmartEpisodeTarget> {
    let (season, episode) = value.trim().split_once(':')?;
    Some(SmartEpisodeTarget {
        season: season.trim().parse().ok()?,
        episode: episode.trim().parse().ok()?,
    })
}

#[derive(Debug, Clone, Copy, Serialize)]
pub struct SmartNextPendingRequest {
    pub request_id: i64,
    pub mpv_pid: u32,
    pub direction: SmartEpisodeDirection,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub target: Option<SmartEpisodeTarget>,
}

impl SmartNextPendingRequest {
    fn belongs_to(self, mpv_pid: u32) -> bool {
        self.mpv_pid != 0 && self.mpv_pid == mpv_pid
    }
}

#[cfg(target_os = "windows")]
fn clear_pending_smart_next_request_for_pid(mpv_pid: u32, reason: &str) {
    let Ok(mut pending) = SMART_NEXT_PENDING_REQUEST.lock() else {
        return;
    };
    if pending.is_some_and(|request| request.belongs_to(mpv_pid)) {
        info!("[MPV IPC] Clearing Smart Next request for MPV {mpv_pid}: {reason}");
        *pending = None;
    }
}

// Keep the pipe name stable to match bundled mpv.conf and preserve SVP hooking.
static MPV_PIPE_NAME: once_cell::sync::Lazy<String> =
    once_cell::sync::Lazy::new(|| "\\\\.\\pipe\\mpvpipe".to_string());

#[cfg(target_os = "windows")]
pub fn active_player_pid() -> u32 {
    for slot in [&SPAWNED_MPV_PID, &WATCHED_MPV_PID] {
        let pid = slot.load(Ordering::SeqCst);
        if pid != 0 && process_is_running(pid) {
            return pid;
        }
        if pid != 0 {
            let _ = slot.compare_exchange(pid, 0, Ordering::SeqCst, Ordering::SeqCst);
        }
    }
    0
}

#[cfg(not(target_os = "windows"))]
pub fn active_player_pid() -> u32 {
    0
}

#[cfg(target_os = "windows")]
fn process_is_running(pid: u32) -> bool {
    let Ok(handle) = (unsafe { OpenProcess(PROCESS_SYNCHRONIZE, false, pid) }) else {
        return false;
    };
    let running = unsafe { WaitForSingleObject(handle, 0) } == WAIT_TIMEOUT;
    let _ = unsafe { CloseHandle(handle) };
    running
}

#[cfg(target_os = "windows")]
pub fn register_spawned_player(pid: u32) {
    SPAWNED_MPV_PID.store(pid, Ordering::SeqCst);
}

#[cfg(not(target_os = "windows"))]
pub fn register_spawned_player(_pid: u32) {}

#[cfg(target_os = "windows")]
pub fn rife_session_active_or_expected() -> bool {
    let pid = EXPECTED_RIFE_PID.load(Ordering::SeqCst);
    pid != 0 && process_is_running(pid)
}

#[cfg(not(target_os = "windows"))]
pub fn rife_session_active_or_expected() -> bool {
    false
}

#[cfg(target_os = "windows")]
pub fn register_optiflow_expectation(pid: u32, enabled: bool) {
    EXPECTED_OPTIFLOW_PID.store(if enabled { pid } else { 0 }, Ordering::SeqCst);
}

#[cfg(not(target_os = "windows"))]
pub fn register_optiflow_expectation(_pid: u32, _enabled: bool) {}

#[cfg(target_os = "windows")]
pub fn optiflow_session_active_or_expected() -> bool {
    let pid = EXPECTED_OPTIFLOW_PID.load(Ordering::SeqCst);
    pid != 0 && process_is_running(pid)
}

#[cfg(not(target_os = "windows"))]
pub fn optiflow_session_active_or_expected() -> bool {
    false
}

#[cfg(target_os = "windows")]
fn clear_optiflow_expectation(pid: u32) {
    let _ = EXPECTED_OPTIFLOW_PID.compare_exchange(pid, 0, Ordering::SeqCst, Ordering::SeqCst);
}

#[cfg(all(test, target_os = "windows"))]
#[test]
fn optiflow_session_guard_lasts_until_matching_player_teardown() {
    let pid = std::process::id();
    register_optiflow_expectation(pid, true);
    assert!(optiflow_session_active_or_expected());
    clear_optiflow_expectation(pid.wrapping_add(1));
    assert!(optiflow_session_active_or_expected());
    clear_optiflow_expectation(pid);
    assert!(!optiflow_session_active_or_expected());
    register_optiflow_expectation(pid, false);
    assert!(!optiflow_session_active_or_expected());
}

#[cfg(target_os = "windows")]
pub fn register_rife_expectation(app_handle: &AppHandle, pid: u32, multiplier: Option<u32>) {
    let expected_multiplier = multiplier
        .filter(|value| matches!(value, 2 | 3))
        .unwrap_or(0);
    EXPECTED_RIFE_MULTIPLIER.store(expected_multiplier, Ordering::SeqCst);
    EXPECTED_RIFE_PID.store(
        if expected_multiplier == 0 { 0 } else { pid },
        Ordering::SeqCst,
    );
    if expected_multiplier != 0 {
        publish_rife_playback_status(
            app_handle,
            serde_json::json!({
                "status": "pending",
                "pid": pid,
                "multiplier": expected_multiplier,
                "message": "RIFE is initializing"
            }),
        );
        info!(
            event = "rife.session_pending",
            source = "backend",
            subsystem = "rife.playback",
            status = "Pending",
            playback_session_id = pid,
            multiplier = expected_multiplier,
            "[RIFE] Session verification pending"
        );
    } else if let Ok(mut current) = RIFE_PLAYBACK_STATUS.lock() {
        *current = None;
    }
}

#[cfg(not(target_os = "windows"))]
pub fn register_rife_expectation(_app_handle: &AppHandle, _pid: u32, _multiplier: Option<u32>) {}

#[cfg(target_os = "windows")]
fn publish_rife_playback_status(app_handle: &AppHandle, status: serde_json::Value) {
    if let Ok(mut current) = RIFE_PLAYBACK_STATUS.lock() {
        *current = Some(status.clone());
    }
    let _ = app_handle.emit("rife://playback-status", status);
}

#[cfg(target_os = "windows")]
pub fn current_rife_playback_status() -> Option<serde_json::Value> {
    let mut current = RIFE_PLAYBACK_STATUS.lock().ok()?;
    let pid = current
        .as_ref()
        .and_then(|status| status.get("pid"))
        .and_then(serde_json::Value::as_u64)
        .and_then(|value| u32::try_from(value).ok());
    if pid.is_some_and(|value| !process_is_running(value)) {
        *current = None;
        return None;
    }
    current.clone()
}

#[cfg(not(target_os = "windows"))]
pub fn current_rife_playback_status() -> Option<serde_json::Value> {
    None
}

#[cfg(target_os = "windows")]
fn clear_rife_playback_status(pid: u32) {
    if let Ok(mut current) = RIFE_PLAYBACK_STATUS.lock() {
        let belongs_to_session = current
            .as_ref()
            .and_then(|status| status.get("pid"))
            .and_then(serde_json::Value::as_u64)
            == Some(u64::from(pid));
        if belongs_to_session {
            *current = None;
        }
    }
}

#[cfg(target_os = "windows")]
fn inspect_rife_filter(pipe: HANDLE) -> Option<bool> {
    get_property_value(pipe, "vf")?
        .as_array()
        .and_then(|filters| {
            filters.iter().find_map(|filter| {
                if filter.get("label").and_then(serde_json::Value::as_str) != Some("streamee-rife")
                {
                    return None;
                }
                Some(
                    filter
                        .get("enabled")
                        .and_then(serde_json::Value::as_bool)
                        .unwrap_or(true),
                )
            })
        })
}

#[cfg(any(target_os = "windows", test))]
fn rife_sustaining(
    container_fps: Option<f64>,
    output_fps: Option<f64>,
    multiplier: u32,
) -> Option<bool> {
    match (container_fps, output_fps) {
        (Some(source), Some(output)) if source > 0.0 => {
            Some(output >= source * multiplier as f64 * 0.95)
        }
        _ => None,
    }
}

#[cfg(target_os = "windows")]
fn emit_rife_playback_status(
    app_handle: &AppHandle,
    pipe: HANDLE,
    status: &str,
    pid: u32,
    multiplier: u32,
    filename: &str,
    container_fps: Option<f64>,
    output_fps: Option<f64>,
    input_video: Option<serde_json::Value>,
    output_video: Option<serde_json::Value>,
    message: &str,
    show_osd: bool,
    telemetry: Option<&RifeTelemetry>,
) {
    if show_osd {
        show_hdr_message(pipe, message);
    }
    let effective_fps = telemetry
        .as_ref()
        .map(|value| value.source_fps + value.generated_fps);
    let sustaining = telemetry.as_ref().and_then(|value| {
        if value.mode == "fallback" {
            Some(false)
        } else if value.mode == "interpolating" {
            rife_sustaining(
                container_fps.map(|fps| fps * value.speed),
                effective_fps,
                multiplier,
            )
        } else {
            None
        }
    });
    publish_rife_playback_status(
        app_handle,
        serde_json::json!({
            "status": status,
            "pid": pid,
            "multiplier": multiplier,
            "filename": filename,
            "containerFps": container_fps,
            "outputFps": effective_fps.or(output_fps),
            "sustaining": sustaining,
            "mode": telemetry.as_ref().map(|value| &value.mode),
            "generatedFps": telemetry.as_ref().map(|value| value.generated_fps),
            "sourceFps": telemetry.as_ref().map(|value| value.source_fps),
            "generatedFrames": telemetry.as_ref().map(|value| value.generated_frames),
            "fallbackFrames": telemetry.as_ref().map(|value| value.fallback_frames),
            "fallbackReason": telemetry.as_ref().and_then(|value| value.fallback_reason.as_deref()),
            "playbackSpeed": telemetry.as_ref().map(|value| value.speed),
            "inputVideo": &input_video,
            "outputVideo": &output_video,
            "message": message,
        }),
    );
    if status == "failed" {
        warn!(
            event = "rife.session_failed",
            source = "backend",
            subsystem = "rife.playback",
            status = "Failed",
            error_kind = "filter_initialization",
            playback_session_id = pid,
            multiplier,
            filename,
            message,
            "[RIFE] Session verification failed"
        );
    } else {
        let readiness_status = if sustaining == Some(true) {
            "Ready"
        } else {
            "Degraded"
        };
        info!(
            event = "rife.session_ready",
            source = "backend",
            subsystem = "rife.playback",
            status = readiness_status,
            playback_session_id = pid,
            multiplier,
            container_fps,
            output_fps,
            sustaining,
            input_video = ?input_video,
            output_video = ?output_video,
            filename,
            "[RIFE] Session verified"
        );
    }
}

#[cfg(target_os = "windows")]
fn set_main_window_always_on_top(app_handle: &AppHandle, always_on_top: bool) {
    let Some(window) = app_handle.get_webview_window("main") else {
        warn!("[MPV IPC] Main window not found while syncing always-on-top state");
        return;
    };

    if let Err(err) = window.set_always_on_top(always_on_top) {
        warn!("[MPV IPC] Could not sync main window always-on-top state: {err}");
    } else {
        info!("[MPV IPC] Main window always-on-top: {always_on_top}");
    }
}

#[derive(Debug, Serialize, Deserialize)]
pub(crate) struct MpvCommand {
    pub(crate) command: Vec<serde_json::Value>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub(crate) request_id: Option<i32>,
}

#[derive(Debug, Serialize, Deserialize)]
pub(crate) struct MpvResponse {
    #[serde(rename = "error")]
    pub(crate) error: Option<String>,
    #[serde(rename = "data")]
    pub(crate) data: Option<serde_json::Value>,
    #[serde(rename = "event")]
    pub(crate) event: Option<String>,
    #[serde(rename = "id")]
    pub(crate) id: Option<i32>,
    #[serde(rename = "name")]
    pub(crate) name: Option<String>,
    #[serde(rename = "request_id")]
    pub(crate) request_id: Option<i64>,
    /// Why a file ended, on `end-file` events (eof, stop, quit, error, redirect).
    #[serde(rename = "reason")]
    pub(crate) reason: Option<String>,
}

#[cfg(any(target_os = "windows", test))]
fn hdr_state_value(state: crate::windows_hdr::HdrState) -> &'static str {
    if !state.supported {
        "unsupported"
    } else if state.enabled {
        "on"
    } else {
        "off"
    }
}

#[cfg(any(target_os = "windows", test))]
fn sync_hdr_state(
    last_published: &mut Option<&'static str>,
    current: Result<crate::windows_hdr::HdrState, String>,
    publish: impl FnOnce(crate::windows_hdr::HdrState) -> bool,
) {
    if let Ok(state) = current {
        let value = hdr_state_value(state);
        if *last_published != Some(value) {
            *last_published = publish(state).then_some(value);
        }
    }
}

#[cfg(test)]
#[test]
fn hdr_sync_retries_startup_and_publish_failures_and_tracks_display_changes() {
    use crate::windows_hdr::HdrState;
    let mut last = None;
    sync_hdr_state(&mut last, Err("window not ready".to_string()), |_| {
        panic!("failed reads must not be published")
    });
    assert_eq!(last, None);
    for (supported, enabled, succeeds, expected) in [
        (true, false, false, None),
        (true, false, true, Some("off")),
        (true, true, false, None),
        (true, false, true, Some("off")),
        (true, true, true, Some("on")),
        (false, false, true, Some("unsupported")),
        (true, false, true, Some("off")),
    ] {
        sync_hdr_state(&mut last, Ok(HdrState { supported, enabled }), |_| succeeds);
        assert_eq!(last, expected);
    }
    sync_hdr_state(&mut last, Err("display changing".to_string()), |_| {
        panic!("transient reads must not clear the last known state")
    });
    sync_hdr_state(
        &mut last,
        Ok(HdrState {
            supported: true,
            enabled: false,
        }),
        |_| panic!("unchanged state must not be republished"),
    );
    assert_eq!(last, Some("off"));
}

#[cfg(target_os = "windows")]
fn set_hdr_state_property(pipe: HANDLE, state: crate::windows_hdr::HdrState) -> bool {
    let value = hdr_state_value(state);
    let command = MpvCommand {
        command: vec![
            serde_json::json!("set_property"),
            serde_json::json!("user-data/streamee-hdr-state"),
            serde_json::json!(value),
        ],
        request_id: None,
    };
    if !send_command(pipe, &command)
        .is_some_and(|response| response.error.as_deref() == Some("success"))
    {
        return false;
    }

    let notify_osc = MpvCommand {
        command: vec![
            serde_json::json!("script-message-to"),
            serde_json::json!("PlexOSC"),
            serde_json::json!("streamee-hdr-state"),
            serde_json::json!(value),
        ],
        request_id: None,
    };
    send_command(pipe, &notify_osc)
        .is_some_and(|response| response.error.as_deref() == Some("success"))
}

#[cfg(target_os = "windows")]
fn set_svp_enabled_property(pipe: HANDLE, enabled: bool) {
    let value = if enabled { "true" } else { "false" };
    let command = MpvCommand {
        command: vec![
            serde_json::json!("set_property"),
            serde_json::json!("user-data/streamee-svp-enabled"),
            serde_json::json!(enabled),
        ],
        request_id: None,
    };
    let _ = send_command(pipe, &command);

    let notify_osc = MpvCommand {
        command: vec![
            serde_json::json!("script-message-to"),
            serde_json::json!("PlexOSC"),
            serde_json::json!("streamee-svp-enabled"),
            serde_json::json!(value),
        ],
        request_id: None,
    };
    let _ = send_command(pipe, &notify_osc);
}

#[cfg(target_os = "windows")]
fn show_hdr_message(pipe: HANDLE, message: &str) {
    let command = osc_message_command(message, 2500);
    let _ = send_command(pipe, &command);
}

/// Shows a message in the OSC message panel (PlexOSC draws it above the
/// controls), not with MPV's own OSD text at the top-left corner.
#[cfg(target_os = "windows")]
fn osc_message_command(message: &str, duration_ms: u64) -> MpvCommand {
    MpvCommand {
        command: vec![
            serde_json::json!("script-message-to"),
            serde_json::json!("PlexOSC"),
            serde_json::json!("osc-message"),
            serde_json::json!(message),
            serde_json::json!(format!("{:.2}", duration_ms as f64 / 1000.0)),
        ],
        request_id: None,
    }
}

#[tauri::command]
pub async fn set_smart_next_available(available: bool) -> Result<(), String> {
    #[cfg(target_os = "windows")]
    {
        let pipe = connect_to_mpv_pipe().ok_or_else(|| "MPV not connected".to_string())?;
        let command = MpvCommand {
            command: vec![
                serde_json::json!("set_property"),
                serde_json::json!("user-data/streamee-smart-next-available"),
                serde_json::json!(available),
            ],
            request_id: None,
        };
        let result = send_command(pipe, &command);
        unsafe {
            let _ = CloseHandle(pipe);
        }
        confirmed_unit_command(result, "set Smart Next availability")
    }
    #[cfg(not(target_os = "windows"))]
    {
        let _ = available;
        Err("Not implemented for this platform".to_string())
    }
}

/// Publishes the episode list (JSON) that the MPV episode menu shows. An empty
/// string removes the list.
#[tauri::command]
pub async fn set_player_episode_list(episode_list: String) -> Result<(), String> {
    #[cfg(target_os = "windows")]
    {
        let pipe = connect_to_mpv_pipe().ok_or_else(|| "MPV not connected".to_string())?;
        let command = MpvCommand {
            command: vec![
                serde_json::json!("set_property"),
                serde_json::json!("user-data/streamee-episode-list"),
                serde_json::json!(episode_list),
            ],
            request_id: None,
        };
        let result = send_command(pipe, &command);
        unsafe {
            let _ = CloseHandle(pipe);
        }
        confirmed_unit_command(result, "set episode list")
    }
    #[cfg(not(target_os = "windows"))]
    {
        let _ = episode_list;
        Err("Not implemented for this platform".to_string())
    }
}

#[tauri::command]
pub async fn get_pending_smart_next_request() -> Option<SmartNextPendingRequest> {
    #[cfg(target_os = "windows")]
    {
        let watched_pid = WATCHED_MPV_PID.load(Ordering::SeqCst);
        let Ok(mut pending) = SMART_NEXT_PENDING_REQUEST.lock() else {
            return None;
        };
        match *pending {
            Some(request) if request.belongs_to(watched_pid) => Some(request),
            Some(request) => {
                info!(
                    "[MPV IPC] Dropping stale Smart Next request {} for MPV {}; active MPV is {}",
                    request.request_id, request.mpv_pid, watched_pid
                );
                *pending = None;
                None
            }
            None => None,
        }
    }
    #[cfg(not(target_os = "windows"))]
    {
        None
    }
}

#[tauri::command]
pub async fn ack_smart_next_request(request_id: i64, mpv_pid: u32) -> bool {
    #[cfg(target_os = "windows")]
    {
        let Ok(mut pending) = SMART_NEXT_PENDING_REQUEST.lock() else {
            return false;
        };
        let acknowledged = pending
            .is_some_and(|request| request.request_id == request_id && request.mpv_pid == mpv_pid);
        if acknowledged {
            *pending = None;
            info!("[MPV IPC] Smart Next request {request_id} acknowledged");
        }
        acknowledged
    }
    #[cfg(not(target_os = "windows"))]
    {
        let _ = (request_id, mpv_pid);
        false
    }
}

#[tauri::command]
pub async fn show_player_message(message: String, duration_ms: Option<u64>) -> Result<(), String> {
    #[cfg(target_os = "windows")]
    {
        let pipe = connect_to_mpv_pipe_with_retry()
            .ok_or_else(|| "MPV not connected after retry".to_string())?;
        let command = osc_message_command(&message, duration_ms.unwrap_or(2500).clamp(500, 10_000));
        let result = send_command(pipe, &command);
        unsafe {
            let _ = CloseHandle(pipe);
        }
        confirmed_unit_command(result, "show player message")
    }
    #[cfg(not(target_os = "windows"))]
    {
        let _ = (message, duration_ms);
        Err("Not implemented for this platform".to_string())
    }
}

#[tauri::command]
pub async fn show_segment_feedback_prompt(
    request_id: i64,
    kind: String,
    source: String,
    automatic: bool,
    countdown_seconds: u64,
) -> Result<(), String> {
    if request_id <= 0 {
        return Err("Segment feedback request ID must be positive".to_string());
    }
    if !matches!(kind.as_str(), "intro" | "outro") {
        return Err("Segment feedback kind must be intro or outro".to_string());
    }
    let source = source.trim();
    if source.is_empty() || source.len() > 80 {
        return Err("Segment feedback source is invalid".to_string());
    }
    if !(2..=10).contains(&countdown_seconds) {
        return Err("Segment feedback countdown must be between 2 and 10 seconds".to_string());
    }

    #[cfg(target_os = "windows")]
    {
        let pipe = connect_to_mpv_pipe_with_retry()
            .ok_or_else(|| "MPV not connected after retry".to_string())?;
        let command = MpvCommand {
            command: vec![
                serde_json::json!("script-message-to"),
                serde_json::json!("PlexOSC"),
                serde_json::json!("streamee-segment-feedback-prompt"),
                serde_json::json!(request_id.to_string()),
                serde_json::json!(kind),
                serde_json::json!(source),
                serde_json::json!(if automatic { "automatic" } else { "manual" }),
                serde_json::json!(countdown_seconds.to_string()),
            ],
            request_id: None,
        };
        let result = send_command(pipe, &command);
        unsafe {
            let _ = CloseHandle(pipe);
        }
        confirmed_unit_command(result, "show segment feedback prompt")
    }
    #[cfg(not(target_os = "windows"))]
    {
        let _ = (request_id, kind, source, automatic, countdown_seconds);
        Err("Not implemented for this platform".to_string())
    }
}

fn parse_track_list(data: serde_json::Value) -> Vec<crate::Track> {
    let Some(items) = data.as_array() else {
        return Vec::new();
    };

    items
        .iter()
        .filter_map(|item| {
            let track_type = item.get("type").and_then(|v| v.as_str()).unwrap_or("");
            if track_type != "audio" && track_type != "sub" {
                return None;
            }

            let id = item.get("id").and_then(|v| v.as_i64()).unwrap_or(-1) as i32;
            if id < 0 {
                return None;
            }

            Some(crate::Track {
                id,
                type_: track_type.to_string(),
                title: item
                    .get("title")
                    .and_then(|v| v.as_str())
                    .unwrap_or("")
                    .to_string(),
                lang: item
                    .get("lang")
                    .and_then(|v| v.as_str())
                    .unwrap_or("")
                    .to_string(),
                codec: item
                    .get("codec")
                    .and_then(|v| v.as_str())
                    .unwrap_or("")
                    .to_string(),
                selected: item
                    .get("selected")
                    .and_then(|v| v.as_bool())
                    .unwrap_or(false),
                hearing_impaired: item
                    .get("hearing-impaired")
                    .and_then(|v| v.as_bool())
                    .unwrap_or(false),
            })
        })
        .collect()
}

#[cfg(target_os = "windows")]
#[derive(Debug)]
struct PlaybackSessionState {
    paused: bool,
    percent_pos: f64,
    playback_time: f64,
    duration: f64,
    filename: String,
    playlist_pos: i64,
    saw_eof_reached: bool,
    saw_end_file: bool,
    eof_emitted: bool,
    closed_emitted: bool,
    seek_guard_until: Option<std::time::Instant>,
    last_progress_at: std::time::Instant,
    /// The player this session watches; sent with close and EOF events.
    mpv_pid: u32,
}

#[cfg(target_os = "windows")]
impl PlaybackSessionState {
    fn new() -> Self {
        Self {
            mpv_pid: 0,
            paused: true,
            percent_pos: 0.0,
            playback_time: 0.0,
            duration: 0.0,
            filename: String::new(),
            playlist_pos: 0,
            saw_eof_reached: false,
            saw_end_file: false,
            eof_emitted: false,
            closed_emitted: false,
            seek_guard_until: None,
            last_progress_at: std::time::Instant::now(),
        }
    }

    fn reset_for_reconnect(&mut self) {
        *self = Self::new();
    }

    fn update_progress(&mut self, percent_pos: f64) {
        self.percent_pos = percent_pos;
        self.last_progress_at = std::time::Instant::now();
    }

    fn update_playback_time(&mut self, playback_time: f64) {
        self.playback_time = playback_time;
        self.last_progress_at = std::time::Instant::now();
    }

    fn update_duration(&mut self, duration: f64) {
        self.duration = duration;
    }

    fn update_filename(&mut self, filename: String) {
        self.filename = filename;
    }

    fn update_playlist_pos(&mut self, playlist_pos: i64) {
        self.playlist_pos = playlist_pos;
    }

    fn reset_for_playlist_item(&mut self, playlist_pos: i64) {
        self.percent_pos = 0.0;
        self.playback_time = 0.0;
        self.duration = 0.0;
        self.filename.clear();
        self.playlist_pos = playlist_pos;
        self.saw_eof_reached = false;
        self.saw_end_file = false;
        self.eof_emitted = false;
        self.closed_emitted = false;
        self.seek_guard_until = None;
        self.last_progress_at = std::time::Instant::now();
    }

    fn mark_end_observed(&mut self) {
        self.saw_eof_reached = true;
        self.saw_end_file = true;
    }

    fn mark_seek_started(&mut self) {
        self.seek_guard_until = Some(std::time::Instant::now() + std::time::Duration::from_secs(6));
    }

    fn mark_playback_restart(&mut self) {
        self.seek_guard_until = Some(std::time::Instant::now() + std::time::Duration::from_secs(2));
    }

    fn seek_guard_active(&self) -> bool {
        self.seek_guard_until
            .map(|until| std::time::Instant::now() < until)
            .unwrap_or(false)
    }

    fn natural_end_confirmed(&self) -> bool {
        self.saw_eof_reached
            || self.saw_end_file
            || (self.duration > 0.0
                && self.playback_time > 0.0
                && self.playback_time >= self.duration - 1.0
                && self.percent_pos >= 99.0)
    }

    fn recent_progress(&self) -> bool {
        self.last_progress_at.elapsed() <= std::time::Duration::from_secs(2)
    }
}

#[cfg(target_os = "windows")]
fn emit_eof_once(app_handle: &AppHandle, state: &mut PlaybackSessionState, reason: &str) -> bool {
    if state.eof_emitted || state.closed_emitted {
        return false;
    }

    state.eof_emitted = true;
    info!("[MPV IPC] EOF confirmed via {}", reason);
    // Emit final progress so position is persisted before EOF
    let _ = app_handle.emit(
        "player://progress",
        serde_json::json!({
            "percent_pos": state.percent_pos,
            "playback_time": state.playback_time,
            "duration": state.duration,
            "filename": state.filename,
            "playlist_pos": state.playlist_pos,
            "mpv_pid": state.mpv_pid,
        }),
    );
    let _ = app_handle.emit(
        "player://eof",
        serde_json::json!({
            "percent_pos": state.percent_pos,
            "playback_time": state.playback_time,
            "duration": state.duration,
            "filename": state.filename,
            "playlist_pos": state.playlist_pos,
            "mpv_pid": state.mpv_pid,
            "reason": reason,
        }),
    );
    true
}

#[cfg(target_os = "windows")]
fn emit_closed_once(
    app_handle: &AppHandle,
    state: &mut PlaybackSessionState,
    reason: &str,
) -> bool {
    if state.eof_emitted || state.closed_emitted {
        return false;
    }

    state.closed_emitted = true;
    info!("[MPV IPC] Player closed via {}", reason);
    // Emit final progress so position is persisted before close
    let _ = app_handle.emit(
        "player://progress",
        serde_json::json!({
            "percent_pos": state.percent_pos,
            "playback_time": state.playback_time,
            "duration": state.duration,
            "filename": state.filename,
            "playlist_pos": state.playlist_pos,
            "mpv_pid": state.mpv_pid,
        }),
    );
    let _ = app_handle.emit(
        "player://closed",
        serde_json::json!({
            "percent_pos": state.percent_pos,
            "playback_time": state.playback_time,
            "duration": state.duration,
            "filename": state.filename,
            "playlist_pos": state.playlist_pos,
            "mpv_pid": state.mpv_pid,
            "reason": reason,
        }),
    );
    true
}

/// How a session that ended (player exited or announced shutdown) is reported.
#[cfg(target_os = "windows")]
fn classify_disconnect(state: &PlaybackSessionState) -> &'static str {
    if state.natural_end_confirmed() {
        "eof"
    } else if state.seek_guard_active() {
        // Right after a seek the last known position is not evidence of the end.
        "closed"
    } else if state.recent_progress()
        && ((state.duration > 0.0
            && (state.percent_pos >= 99.0 || state.playback_time >= state.duration - 1.0))
            || state.percent_pos >= 99.5)
    {
        "likely-eof"
    } else {
        "closed"
    }
}

/// Emits the end of a session once: EOF when playback reached the end, else closed.
#[cfg(target_os = "windows")]
fn emit_session_end(app_handle: &AppHandle, state: &mut PlaybackSessionState, via: &str) {
    match classify_disconnect(state) {
        "closed" => {
            let _ = emit_closed_once(app_handle, state, via);
        }
        classification => {
            let _ = emit_eof_once(app_handle, state, classification);
        }
    }
}

/// An `end-file` with reason "eof" also follows a stream that ended early, so it
/// only counts as the natural end when playback was close to the end.
#[cfg(target_os = "windows")]
fn ended_near_end(state: &PlaybackSessionState) -> bool {
    let tail_seconds = (state.duration * 0.05).min(60.0);
    state.percent_pos >= 95.0
        || (state.duration > 0.0 && state.playback_time >= state.duration - tail_seconds)
}

#[cfg(target_os = "windows")]
pub(crate) fn connect_to_mpv_pipe() -> Option<HANDLE> {
    connect_to_mpv_pipe_with_logging(true)
}

#[cfg(target_os = "windows")]
fn connect_to_mpv_pipe_with_retry() -> Option<HANDLE> {
    const ATTEMPTS: usize = 5;
    const RETRY_DELAY: Duration = Duration::from_millis(50);

    for attempt in 0..ATTEMPTS {
        if let Some(pipe) = connect_to_mpv_pipe() {
            return Some(pipe);
        }
        if attempt + 1 < ATTEMPTS {
            std::thread::sleep(RETRY_DELAY);
        }
    }
    None
}

#[cfg(target_os = "windows")]
pub(crate) fn connect_to_mpv_pipe_with_logging(log_success: bool) -> Option<HANDLE> {
    use windows::core::PCWSTR;
    use windows::Win32::System::Pipes::WaitNamedPipeW;

    let pipe_name_str = format!("{}\0", &*MPV_PIPE_NAME);
    let pipe_name: Vec<u16> = pipe_name_str.encode_utf16().collect();

    unsafe {
        let result = WaitNamedPipeW(PCWSTR(pipe_name.as_ptr()), 100);
        if !result.as_bool() {
            return None;
        }

        // GENERIC_READ (0x80000000) | GENERIC_WRITE (0x40000000) = 0xC0000000
        let handle = CreateFileW(
            PCWSTR(pipe_name.as_ptr()),
            0xC0000000u32, // GENERIC_READ | GENERIC_WRITE
            FILE_SHARE_MODE(0),
            None,
            OPEN_EXISTING,
            FILE_FLAGS_AND_ATTRIBUTES(0),
            None,
        );

        if let Ok(handle) = handle {
            if log_success {
                info!("[MPV IPC] Connected to pipe successfully");
            }
            return Some(handle);
        }
        None
    }
}

/// How long a command waits for MPV's reply. MPV answers from its core thread,
/// so a busy or hung player must not block the caller indefinitely.
#[cfg(target_os = "windows")]
const COMMAND_REPLY_TIMEOUT: Duration = Duration::from_secs(2);

/// Request ids for commands sent without one; kept clear of the observer ids.
#[cfg(target_os = "windows")]
static NEXT_COMMAND_REQUEST_ID: AtomicI32 = AtomicI32::new(1_000_000);

#[cfg(target_os = "windows")]
fn next_command_request_id() -> i32 {
    let id = NEXT_COMMAND_REQUEST_ID.fetch_add(1, Ordering::Relaxed);
    if id >= i32::MAX - 1 {
        NEXT_COMMAND_REQUEST_ID.store(1_000_000, Ordering::Relaxed);
    }
    id
}

/// Waits until the pipe has data to read. False on timeout or a broken pipe.
#[cfg(target_os = "windows")]
fn wait_for_pipe_data(pipe: HANDLE, deadline: std::time::Instant) -> bool {
    use windows::Win32::System::Pipes::PeekNamedPipe;
    loop {
        let mut available = 0u32;
        if unsafe { PeekNamedPipe(pipe, None, 0, None, Some(&mut available), None) }.is_err() {
            return false;
        }
        if available > 0 {
            return true;
        }
        if std::time::Instant::now() >= deadline {
            return false;
        }
        std::thread::sleep(Duration::from_millis(5));
    }
}

/// True once MPV has closed the pipe or its process has exited.
#[cfg(target_os = "windows")]
fn pipe_connection_lost(pipe: HANDLE, mpv_pid: u32) -> bool {
    use windows::Win32::System::Pipes::PeekNamedPipe;
    let mut available = 0u32;
    let broken = unsafe { PeekNamedPipe(pipe, None, 0, None, Some(&mut available), None) }.is_err();
    broken || (mpv_pid != 0 && !process_is_running(mpv_pid))
}

#[cfg(target_os = "windows")]
pub(crate) fn send_command(pipe: HANDLE, command: &MpvCommand) -> Option<MpvResponse> {
    // Tag every command so a late reply to an earlier command is never taken
    // for this one's.
    let request_id = command.request_id.unwrap_or_else(next_command_request_id);
    let tagged = MpvCommand {
        command: command.command.clone(),
        request_id: Some(request_id),
    };
    let mut message = serde_json::to_vec(&tagged).ok()?;
    message.push(b'\n');

    unsafe {
        let mut written = 0u32;
        if WriteFile(pipe, Some(&message), Some(&mut written), None).is_err() {
            return None;
        }
    }

    // MPV sends newline-delimited JSON: replies to commands interleaved with
    // event notifications. Read until this command's reply or the deadline.
    let deadline = std::time::Instant::now() + COMMAND_REPLY_TIMEOUT;
    let mut pending = Vec::new();
    while wait_for_pipe_data(pipe, deadline) {
        let mut buffer = vec![0u8; 8192];
        let mut read = 0u32;
        let result =
            unsafe { ReadFile(pipe, Some(&mut buffer), Some(&mut read as *mut u32), None) };
        if result.is_err() || read == 0 {
            return None;
        }
        pending.extend_from_slice(&buffer[..read as usize]);
        while let Some(newline) = pending.iter().position(|byte| *byte == b'\n') {
            let line: Vec<u8> = pending.drain(..=newline).collect();
            let Ok(resp) = serde_json::from_slice::<MpvResponse>(&line) else {
                continue;
            };
            if resp.error.is_some() && resp.request_id == Some(i64::from(request_id)) {
                return Some(resp);
            }
        }
    }
    None
}

/// Attempts for a property that Streamee sets while MPV may still open a file.
/// MPV then answers later than COMMAND_REPLY_TIMEOUT, or has no free pipe yet.
#[cfg(target_os = "windows")]
const STARTUP_PROPERTY_ATTEMPTS: usize = 3;

#[cfg(target_os = "windows")]
static MEDIA_TITLE_REQUEST: AtomicU64 = AtomicU64::new(0);
#[cfg(target_os = "windows")]
static AUDIO_TRACK_REQUEST: AtomicU64 = AtomicU64::new(0);
#[cfg(target_os = "windows")]
static SUBTITLE_TRACK_REQUEST: AtomicU64 = AtomicU64::new(0);

/// Sets a property and tries again only when MPV does not answer. A refusal
/// from MPV is final. `latest` numbers the requests for this property: an older
/// request stops when a newer one starts, so it cannot replace the newer value.
#[cfg(target_os = "windows")]
fn set_property_until_answered(
    latest: &AtomicU64,
    property: &str,
    value: serde_json::Value,
    connect: impl Fn() -> Option<HANDLE>,
) -> Result<(), String> {
    let request = latest.fetch_add(1, Ordering::SeqCst) + 1;
    let command = MpvCommand {
        command: vec![
            serde_json::json!("set_property"),
            serde_json::json!(property),
            value,
        ],
        request_id: None,
    };
    let mut failure = "MPV not connected";
    for attempt in 1..=STARTUP_PROPERTY_ATTEMPTS {
        if attempt > 1 && latest.load(Ordering::SeqCst) != request {
            debug!("[MPV IPC] A newer {property} request replaced this one");
            return Ok(());
        }
        // `connect` already waits for a pipe; without one the player is closed.
        let Some(pipe) = connect() else {
            break;
        };
        let response = send_command(pipe, &command);
        unsafe {
            let _ = CloseHandle(pipe);
        }
        match response.and_then(|response| response.error) {
            Some(error) if error == "success" => return Ok(()),
            Some(error) => return Err(error),
            None => failure = "No response from MPV",
        }
        debug!("[MPV IPC] MPV did not answer {property}, attempt {attempt}");
    }
    Err(failure.to_string())
}

#[cfg(target_os = "windows")]
#[derive(Debug)]
struct MpvPlaylistIdentity {
    playlist_pos: i64,
    filename: String,
    path: String,
    media_title: String,
}

#[cfg(target_os = "windows")]
fn get_property_value(pipe: HANDLE, property: &str) -> Option<serde_json::Value> {
    let command = MpvCommand {
        command: vec![
            serde_json::json!("get_property"),
            serde_json::json!(property),
        ],
        request_id: None,
    };

    send_command(pipe, &command).and_then(|response| {
        if response.error.as_deref() == Some("success") {
            response.data
        } else {
            None
        }
    })
}

#[cfg(target_os = "windows")]
fn get_string_property(pipe: HANDLE, property: &str) -> Option<String> {
    get_property_value(pipe, property).and_then(|value| {
        value
            .as_str()
            .map(ToOwned::to_owned)
            .or_else(|| value.as_i64().map(|number| number.to_string()))
    })
}

#[cfg(target_os = "windows")]
fn read_current_playlist_identity() -> Option<MpvPlaylistIdentity> {
    // Use a short-lived IPC client that has no observed properties. Querying on
    // the watcher pipe can consume and discard unsolicited property events.
    let pipe = connect_to_mpv_pipe_with_logging(false)?;
    let identity = (|| {
        let playlist_pos = get_property_value(pipe, "playlist-pos")?.as_i64()?;
        let filename = get_string_property(pipe, "filename")?;
        let path = get_string_property(pipe, "path").unwrap_or_default();
        let media_title = get_string_property(pipe, "media-title").unwrap_or_default();
        Some(MpvPlaylistIdentity {
            playlist_pos,
            filename,
            path,
            media_title,
        })
    })();

    unsafe {
        let _ = CloseHandle(pipe);
    }
    identity
}

#[cfg(target_os = "windows")]
fn confirmed_unit_command(result: Option<MpvResponse>, action: &str) -> Result<(), String> {
    match result.and_then(|response| response.error) {
        Some(error) if error == "success" => Ok(()),
        Some(error) => Err(format!("MPV {action} failed: {error}")),
        None => Err(format!("MPV did not confirm {action}")),
    }
}

pub(crate) fn set_player_fullscreen(fullscreen: bool) -> Result<(), String> {
    #[cfg(target_os = "windows")]
    {
        let pipe = connect_to_mpv_pipe_with_logging(false)
            .ok_or_else(|| "MPV not connected".to_string())?;
        let result = confirmed_unit_command(
            send_command(
                pipe,
                &MpvCommand {
                    command: vec![
                        serde_json::json!("set_property"),
                        serde_json::json!("fullscreen"),
                        serde_json::json!(fullscreen),
                    ],
                    request_id: None,
                },
            ),
            "fullscreen restore",
        );
        unsafe {
            let _ = CloseHandle(pipe);
        }
        result
    }

    #[cfg(not(target_os = "windows"))]
    {
        let _ = fullscreen;
        Err("Not implemented for this platform".to_string())
    }
}

#[derive(Debug, Clone, Serialize)]
pub(crate) struct RemotePlaylistItem {
    pub(crate) index: i64,
    pub(crate) title: String,
    pub(crate) current: bool,
}

#[derive(Debug, Clone, Serialize)]
pub(crate) struct RemotePlayerState {
    pub(crate) connected: bool,
    pub(crate) paused: bool,
    pub(crate) position: f64,
    pub(crate) duration: f64,
    pub(crate) percent: f64,
    pub(crate) title: String,
    pub(crate) filename: String,
    pub(crate) playlist_pos: i64,
    pub(crate) playlist_count: i64,
    pub(crate) mpv_volume: f64,
    pub(crate) fullscreen: bool,
    pub(crate) speed: f64,
    pub(crate) subtitle: String,
    pub(crate) audio: String,
    pub(crate) tracks: Vec<crate::Track>,
    pub(crate) hdr_supported: bool,
    pub(crate) hdr_enabled: bool,
    pub(crate) playlist: Vec<RemotePlaylistItem>,
}

impl Default for RemotePlayerState {
    fn default() -> Self {
        Self {
            connected: false,
            paused: false,
            position: 0.0,
            duration: 0.0,
            percent: 0.0,
            title: "Nothing playing".to_string(),
            filename: String::new(),
            playlist_pos: 0,
            playlist_count: 0,
            mpv_volume: 100.0,
            fullscreen: false,
            speed: 1.0,
            subtitle: "OFF".to_string(),
            audio: "DEFAULT".to_string(),
            tracks: Vec::new(),
            hdr_supported: false,
            hdr_enabled: false,
            playlist: Vec::new(),
        }
    }
}

#[cfg(target_os = "windows")]
fn selected_track_label(track_list: Option<&serde_json::Value>, track_type: &str) -> String {
    let Some(tracks) = track_list.and_then(serde_json::Value::as_array) else {
        return if track_type == "sub" {
            "OFF"
        } else {
            "DEFAULT"
        }
        .to_string();
    };

    let Some(track) = tracks.iter().find(|track| {
        track.get("type").and_then(serde_json::Value::as_str) == Some(track_type)
            && track
                .get("selected")
                .and_then(serde_json::Value::as_bool)
                .unwrap_or(false)
    }) else {
        return if track_type == "sub" {
            "OFF"
        } else {
            "DEFAULT"
        }
        .to_string();
    };

    let language = track
        .get("lang")
        .and_then(serde_json::Value::as_str)
        .filter(|value| !value.trim().is_empty())
        .unwrap_or("UND")
        .to_uppercase();
    let title = track
        .get("title")
        .and_then(serde_json::Value::as_str)
        .filter(|value| !value.trim().is_empty());

    if track_type == "audio" {
        let channels = track
            .get("demux-channel-count")
            .and_then(serde_json::Value::as_i64)
            .map(|count| match count {
                1 => "1.0".to_string(),
                2 => "2.0".to_string(),
                6 => "5.1".to_string(),
                8 => "7.1".to_string(),
                other => other.to_string(),
            });
        return channels
            .map(|channels| format!("{language} {channels}"))
            .unwrap_or(language);
    }

    title
        .map(|title| format!("{language} · {title}"))
        .unwrap_or(language)
}

pub(crate) fn remote_player_state() -> Result<RemotePlayerState, String> {
    #[cfg(target_os = "windows")]
    {
        let Some(pipe) = connect_to_mpv_pipe_with_logging(false) else {
            return Ok(RemotePlayerState::default());
        };

        let result = (|| {
            let paused = get_property_value(pipe, "pause")
                .and_then(|value| value.as_bool())
                .unwrap_or(false);
            let position = get_property_value(pipe, "playback-time")
                .and_then(|value| value.as_f64())
                .unwrap_or(0.0);
            let duration = get_property_value(pipe, "duration")
                .and_then(|value| value.as_f64())
                .unwrap_or(0.0);
            let percent = get_property_value(pipe, "percent-pos")
                .and_then(|value| value.as_f64())
                .unwrap_or_else(|| {
                    if duration > 0.0 {
                        position / duration * 100.0
                    } else {
                        0.0
                    }
                });
            let filename = get_string_property(pipe, "filename").unwrap_or_default();
            let title = get_string_property(pipe, "media-title")
                .filter(|value| !value.trim().is_empty())
                .unwrap_or_else(|| filename.clone());
            let playlist_pos = get_property_value(pipe, "playlist-pos")
                .and_then(|value| value.as_i64())
                .unwrap_or(0);
            let playlist_count = get_property_value(pipe, "playlist-count")
                .and_then(|value| value.as_i64())
                .unwrap_or(0);
            let mpv_volume = get_property_value(pipe, "volume")
                .and_then(|value| value.as_f64())
                .unwrap_or(100.0);
            let fullscreen = get_property_value(pipe, "fullscreen")
                .and_then(|value| value.as_bool())
                .unwrap_or(false);
            let speed = get_property_value(pipe, "speed")
                .and_then(|value| value.as_f64())
                .unwrap_or(1.0);
            let track_list = get_property_value(pipe, "track-list");
            let subtitle = selected_track_label(track_list.as_ref(), "sub");
            let audio = selected_track_label(track_list.as_ref(), "audio");
            let tracks = track_list.clone().map(parse_track_list).unwrap_or_default();
            let hdr_state = get_string_property(pipe, "user-data/streamee-hdr-state")
                .unwrap_or_else(|| "unsupported".to_string());

            let playlist = get_property_value(pipe, "playlist")
                .and_then(|value| value.as_array().cloned())
                .unwrap_or_default()
                .into_iter()
                .enumerate()
                .map(|(index, item)| RemotePlaylistItem {
                    index: index as i64,
                    title: item
                        .get("title")
                        .or_else(|| item.get("filename"))
                        .and_then(serde_json::Value::as_str)
                        .unwrap_or("Untitled")
                        .to_string(),
                    current: item
                        .get("current")
                        .and_then(serde_json::Value::as_bool)
                        .unwrap_or(index as i64 == playlist_pos),
                })
                .collect();

            Ok(RemotePlayerState {
                connected: true,
                paused,
                position,
                duration,
                percent: percent.clamp(0.0, 100.0),
                title,
                filename,
                playlist_pos,
                playlist_count,
                mpv_volume,
                fullscreen,
                speed,
                subtitle,
                audio,
                tracks,
                hdr_supported: hdr_state != "unsupported",
                hdr_enabled: hdr_state == "on",
                playlist,
            })
        })();

        unsafe {
            let _ = CloseHandle(pipe);
        }
        result
    }

    #[cfg(not(target_os = "windows"))]
    {
        Ok(RemotePlayerState::default())
    }
}

pub(crate) fn current_player_pid() -> Result<u32, String> {
    #[cfg(target_os = "windows")]
    {
        let watched_pid = WATCHED_MPV_PID.load(Ordering::SeqCst);
        if watched_pid != 0 {
            return Ok(watched_pid);
        }

        let pipe = connect_to_mpv_pipe_with_logging(false)
            .ok_or_else(|| "MPV not connected".to_string())?;
        let pid = get_property_value(pipe, "pid")
            .and_then(|value| value.as_u64())
            .map(|value| value as u32)
            .ok_or_else(|| "Could not read MPV process id".to_string());
        unsafe {
            let _ = CloseHandle(pipe);
        }
        pid
    }

    #[cfg(not(target_os = "windows"))]
    {
        Err("Not implemented for this platform".to_string())
    }
}

pub(crate) fn remote_player_command(command: &str, value: Option<f64>) -> Result<(), String> {
    #[cfg(target_os = "windows")]
    {
        let pipe = connect_to_mpv_pipe_with_logging(false)
            .ok_or_else(|| "MPV not connected".to_string())?;

        let mpv_command = match command {
            "play_pause" => vec![serde_json::json!("cycle"), serde_json::json!("pause")],
            "play" => vec![
                serde_json::json!("set_property"),
                serde_json::json!("pause"),
                serde_json::json!(false),
            ],
            "pause" => vec![
                serde_json::json!("set_property"),
                serde_json::json!("pause"),
                serde_json::json!(true),
            ],
            "stop" => vec![serde_json::json!("quit")],
            "seek_relative" => vec![
                serde_json::json!("seek"),
                serde_json::json!(value.unwrap_or(0.0).clamp(-600.0, 600.0)),
                serde_json::json!("relative+exact"),
            ],
            "seek_percent" => vec![
                serde_json::json!("seek"),
                serde_json::json!(value.unwrap_or(0.0).clamp(0.0, 100.0)),
                serde_json::json!("absolute-percent+exact"),
            ],
            "next" => {
                let playlist_count = get_property_value(pipe, "playlist-count")
                    .and_then(|value| value.as_i64())
                    .unwrap_or(0);
                let playlist_pos = get_property_value(pipe, "playlist-pos")
                    .and_then(|value| value.as_i64())
                    .unwrap_or(0);
                let loop_playlist = get_property_value(pipe, "loop-playlist")
                    .and_then(|value| value.as_str().map(str::to_owned))
                    .unwrap_or_else(|| "no".to_string());
                let smart_next_available =
                    get_property_value(pipe, "user-data/streamee-smart-next-available")
                        .and_then(|value| value.as_bool())
                        .unwrap_or(false);

                if should_request_smart_next(
                    playlist_count,
                    playlist_pos,
                    &loop_playlist,
                    smart_next_available,
                ) {
                    let direction_command = MpvCommand {
                        command: vec![
                            serde_json::json!("set_property"),
                            serde_json::json!("user-data/streamee-smart-episode-direction"),
                            serde_json::json!("next"),
                        ],
                        request_id: None,
                    };
                    let _ = send_command(pipe, &direction_command);
                    let previous_request =
                        get_property_value(pipe, "user-data/streamee-smart-next-request")
                            .and_then(|value| value.as_i64())
                            .unwrap_or(0);
                    let unix_millis = std::time::SystemTime::now()
                        .duration_since(std::time::UNIX_EPOCH)
                        .unwrap_or_default()
                        .as_millis()
                        .min(i64::MAX as u128) as i64;
                    let request_id = next_smart_next_request_id(previous_request, unix_millis);
                    info!("[MPV IPC] Remote Next requested Smart Next {request_id}");
                    vec![
                        serde_json::json!("set_property"),
                        serde_json::json!("user-data/streamee-smart-next-request"),
                        serde_json::json!(request_id),
                    ]
                } else {
                    vec![
                        serde_json::json!("playlist-next"),
                        serde_json::json!("force"),
                    ]
                }
            }
            "previous" => vec![
                serde_json::json!("playlist-prev"),
                serde_json::json!("force"),
            ],
            "volume_set" => vec![
                serde_json::json!("set_property"),
                serde_json::json!("volume"),
                serde_json::json!(value.unwrap_or(100.0).clamp(0.0, 130.0)),
            ],
            "volume_step" => vec![
                serde_json::json!("add"),
                serde_json::json!("volume"),
                serde_json::json!(value.unwrap_or(0.0).signum()),
            ],
            "fullscreen_toggle" => {
                vec![serde_json::json!("cycle"), serde_json::json!("fullscreen")]
            }
            "subtitle_cycle" => vec![serde_json::json!("cycle"), serde_json::json!("sub")],
            "audio_cycle" => vec![serde_json::json!("cycle"), serde_json::json!("audio")],
            "speed_cycle" => {
                let current = get_property_value(pipe, "speed")
                    .and_then(|value| value.as_f64())
                    .unwrap_or(1.0);
                let next = if current < 1.24 {
                    1.25
                } else if current < 1.49 {
                    1.5
                } else if current < 1.99 {
                    2.0
                } else {
                    1.0
                };
                vec![
                    serde_json::json!("set_property"),
                    serde_json::json!("speed"),
                    serde_json::json!(next),
                ]
            }
            _ => {
                unsafe {
                    let _ = CloseHandle(pipe);
                }
                return Err(format!("Unknown remote player command: {command}"));
            }
        };

        let result = confirmed_unit_command(
            send_command(
                pipe,
                &MpvCommand {
                    command: mpv_command,
                    request_id: None,
                },
            ),
            command,
        );
        unsafe {
            let _ = CloseHandle(pipe);
        }
        result
    }

    #[cfg(not(target_os = "windows"))]
    {
        let _ = (command, value);
        Err("Not implemented for this platform".to_string())
    }
}

fn should_request_smart_next(
    playlist_count: i64,
    playlist_pos: i64,
    loop_playlist: &str,
    smart_next_available: bool,
) -> bool {
    let has_queued_next = playlist_count > 1 && playlist_pos.saturating_add(1) < playlist_count;
    smart_next_available && !has_queued_next && loop_playlist == "no"
}

fn next_smart_next_request_id(previous_request: i64, unix_millis: i64) -> i64 {
    previous_request.saturating_add(1).max(unix_millis)
}

pub fn fetch_player_tracks() -> Result<Vec<crate::Track>, String> {
    #[cfg(target_os = "windows")]
    {
        let pipe = match connect_to_mpv_pipe() {
            Some(p) => p,
            None => return Err("MPV not connected".to_string()),
        };

        let cmd = MpvCommand {
            command: vec![
                serde_json::json!("get_property"),
                serde_json::json!("track-list"),
            ],
            request_id: None,
        };

        let tracks = match send_command(pipe, &cmd) {
            Some(resp) => {
                let tracks = resp.data.map(parse_track_list).unwrap_or_default();
                unsafe {
                    let _ = CloseHandle(pipe);
                }
                tracks
            }
            None => {
                unsafe {
                    let _ = CloseHandle(pipe);
                }
                Vec::new()
            }
        };

        Ok(tracks)
    }

    #[cfg(not(target_os = "windows"))]
    {
        Err("Not implemented for this platform".to_string())
    }
}

pub fn get_selected_audio_ff_index() -> Result<Option<i32>, String> {
    #[cfg(target_os = "windows")]
    {
        let pipe = connect_to_mpv_pipe().ok_or_else(|| "MPV not connected".to_string())?;
        let cmd = MpvCommand {
            command: vec![
                serde_json::json!("get_property"),
                serde_json::json!("current-tracks/audio/ff-index"),
            ],
            request_id: None,
        };
        let response = send_command(pipe, &cmd);
        unsafe {
            let _ = CloseHandle(pipe);
        }

        Ok(response
            .and_then(|value| value.data)
            .and_then(|value| value.as_i64())
            .and_then(|value| i32::try_from(value).ok()))
    }

    #[cfg(not(target_os = "windows"))]
    {
        Err("Not implemented for this platform".to_string())
    }
}

fn cached_window_end_seconds(cache_state: &serde_json::Value, window_start_seconds: f64) -> f64 {
    const OPENING_START_TOLERANCE_SECONDS: f64 = 5.0;
    const RANGE_GAP_TOLERANCE_SECONDS: f64 = 0.5;

    if !window_start_seconds.is_finite() || window_start_seconds < 0.0 {
        return 0.0;
    }

    let bof_cached = cache_state
        .get("bof-cached")
        .and_then(serde_json::Value::as_bool)
        .unwrap_or(false);

    let mut ranges = cache_state
        .get("seekable-ranges")
        .and_then(serde_json::Value::as_array)
        .into_iter()
        .flatten()
        .filter_map(|range| {
            let start = range.get("start")?.as_f64()?;
            let end = range.get("end")?.as_f64()?;
            (start.is_finite() && end.is_finite() && end > start).then_some((start, end))
        })
        .collect::<Vec<_>>();
    ranges.sort_by(|left, right| {
        left.0
            .partial_cmp(&right.0)
            .unwrap_or(std::cmp::Ordering::Equal)
    });
    let mut merged_ranges: Vec<(f64, f64)> = Vec::new();
    for (start, end) in ranges {
        if let Some((_, merged_end)) = merged_ranges.last_mut() {
            if start <= *merged_end + RANGE_GAP_TOLERANCE_SECONDS {
                *merged_end = merged_end.max(end);
                continue;
            }
        }
        merged_ranges.push((start, end));
    }

    if window_start_seconds <= f64::EPSILON {
        let Some((opening_start, opening_end)) = merged_ranges.first().copied() else {
            return 0.0;
        };
        if !bof_cached && opening_start > OPENING_START_TOLERANCE_SECONDS {
            return 0.0;
        }
        return (opening_end - opening_start).max(0.0);
    }

    merged_ranges
        .into_iter()
        .find(|(start, end)| *start <= window_start_seconds && *end >= window_start_seconds)
        .map(|(_, end)| end)
        .unwrap_or(0.0)
}

pub fn get_player_cached_window_end_seconds(window_start_seconds: f64) -> Result<f64, String> {
    #[cfg(target_os = "windows")]
    {
        let pipe = connect_to_mpv_pipe_with_logging(false)
            .ok_or_else(|| "MPV is not available yet".to_string())?;
        let cache_state =
            get_property_value(pipe, "demuxer-cache-state").unwrap_or(serde_json::Value::Null);
        let buffered_through_seconds =
            cached_window_end_seconds(&cache_state, window_start_seconds);

        unsafe {
            let _ = CloseHandle(pipe);
        }
        Ok(buffered_through_seconds)
    }

    #[cfg(not(target_os = "windows"))]
    {
        let _ = window_start_seconds;
        Err("MPV buffer inspection is only supported on Windows".to_string())
    }
}

fn cached_tail_seconds(cache_state: &serde_json::Value, duration_seconds: f64) -> f64 {
    const EOF_TOLERANCE_SECONDS: f64 = 1.0;
    if !duration_seconds.is_finite() || duration_seconds <= 0.0 {
        return 0.0;
    }

    let eof_cached = cache_state
        .get("eof-cached")
        .and_then(serde_json::Value::as_bool)
        .unwrap_or(false);
    let mut ranges = cache_state
        .get("seekable-ranges")
        .and_then(serde_json::Value::as_array)
        .into_iter()
        .flatten()
        .filter_map(|range| {
            let start = range.get("start")?.as_f64()?;
            let end = range.get("end")?.as_f64()?;
            (start.is_finite() && end.is_finite() && end > start).then_some((start, end))
        })
        .collect::<Vec<_>>();
    ranges.sort_by(|left, right| {
        left.0
            .partial_cmp(&right.0)
            .unwrap_or(std::cmp::Ordering::Equal)
    });
    let Some((mut tail_start, tail_end)) = ranges.pop() else {
        return 0.0;
    };
    if !eof_cached && tail_end + EOF_TOLERANCE_SECONDS < duration_seconds {
        return 0.0;
    }
    while let Some((start, end)) = ranges.pop() {
        if end + 0.5 < tail_start {
            break;
        }
        tail_start = tail_start.min(start);
    }
    (duration_seconds.min(tail_end) - tail_start.max(0.0)).max(0.0)
}

pub fn get_player_cached_tail_seconds(duration_seconds: f64) -> Result<f64, String> {
    #[cfg(target_os = "windows")]
    {
        let pipe = connect_to_mpv_pipe_with_logging(false)
            .ok_or_else(|| "MPV is not available yet".to_string())?;
        let cache_state =
            get_property_value(pipe, "demuxer-cache-state").unwrap_or(serde_json::Value::Null);
        let buffered_seconds = cached_tail_seconds(&cache_state, duration_seconds);

        unsafe {
            let _ = CloseHandle(pipe);
        }
        Ok(buffered_seconds)
    }

    #[cfg(not(target_os = "windows"))]
    {
        let _ = duration_seconds;
        Err("MPV buffer inspection is only supported on Windows".to_string())
    }
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct SelectedAudioTrack {
    pub id: i64,
    pub identity: String,
}

fn normalized_audio_identity_component(value: Option<&str>) -> String {
    value
        .unwrap_or_default()
        .split_whitespace()
        .collect::<Vec<_>>()
        .join(" ")
        .to_ascii_lowercase()
}

pub fn get_selected_audio_track() -> Result<SelectedAudioTrack, String> {
    #[cfg(target_os = "windows")]
    {
        let pipe = connect_to_mpv_pipe_with_logging(false)
            .ok_or_else(|| "MPV is not available yet".to_string())?;
        let track_id = get_property_value(pipe, "aid").and_then(|value| {
            value
                .as_i64()
                .or_else(|| value.as_str().and_then(|text| text.parse::<i64>().ok()))
        });
        let track_list = get_property_value(pipe, "track-list");
        unsafe {
            let _ = CloseHandle(pipe);
        }
        let track_id = track_id.ok_or_else(|| "MPV has no selected audio track".to_string())?;
        let selected_track = track_list
            .as_ref()
            .and_then(serde_json::Value::as_array)
            .and_then(|tracks| {
                tracks.iter().find(|track| {
                    track.get("type").and_then(serde_json::Value::as_str) == Some("audio")
                        && track.get("id").and_then(serde_json::Value::as_i64) == Some(track_id)
                })
            });
        let identity = selected_track
            .map(|track| {
                let language = normalized_audio_identity_component(
                    track.get("lang").and_then(serde_json::Value::as_str),
                );
                let title = normalized_audio_identity_component(
                    track.get("title").and_then(serde_json::Value::as_str),
                );
                let codec = normalized_audio_identity_component(
                    track.get("codec").and_then(serde_json::Value::as_str),
                );
                let channels = track
                    .get("demux-channel-count")
                    .and_then(serde_json::Value::as_i64)
                    .map(|value| value.to_string())
                    .unwrap_or_default();
                let external = track
                    .get("external")
                    .and_then(serde_json::Value::as_bool)
                    .unwrap_or(false);
                format!(
                    "lang={language}|title={title}|codec={codec}|channels={channels}|external={external}"
                )
            })
            .unwrap_or_else(|| format!("aid={track_id}"));
        Ok(SelectedAudioTrack {
            id: track_id,
            identity,
        })
    }

    #[cfg(not(target_os = "windows"))]
    {
        Err("MPV audio track inspection is only supported on Windows".to_string())
    }
}

#[derive(Clone, Debug, Serialize)]
pub struct MpvChapter {
    pub title: String,
    pub time: f64,
}

pub fn get_player_chapters() -> Result<Vec<MpvChapter>, String> {
    #[cfg(target_os = "windows")]
    {
        let pipe = connect_to_mpv_pipe().ok_or_else(|| "MPV not connected".to_string())?;
        let chapter_list = get_property_value(pipe, "chapter-list");
        unsafe {
            let _ = CloseHandle(pipe);
        }

        let chapters = chapter_list
            .and_then(|value| value.as_array().cloned())
            .unwrap_or_default()
            .into_iter()
            .filter_map(|chapter| {
                let time = chapter.get("time")?.as_f64()?;
                let title = chapter
                    .get("title")
                    .and_then(|value| value.as_str())
                    .unwrap_or_default()
                    .trim()
                    .to_string();
                (time.is_finite() && time >= 0.0 && !title.is_empty())
                    .then_some(MpvChapter { title, time })
            })
            .collect();
        Ok(chapters)
    }

    #[cfg(not(target_os = "windows"))]
    {
        Err("Not implemented for this platform".to_string())
    }
}

pub fn set_player_track(track_type: &str, track_id: i32) -> Result<(), String> {
    #[cfg(target_os = "windows")]
    {
        let (property, latest) = match track_type {
            "audio" => ("aid", &AUDIO_TRACK_REQUEST),
            "sub" => ("sid", &SUBTITLE_TRACK_REQUEST),
            other => return Err(format!("Unsupported track type: {}", other)),
        };
        let value = if track_id < 0 {
            serde_json::json!("no")
        } else {
            serde_json::json!(track_id)
        };
        set_property_until_answered(latest, property, value, connect_to_mpv_pipe_with_retry)
    }

    #[cfg(not(target_os = "windows"))]
    {
        let _ = (track_type, track_id);
        Err("Not implemented for this platform".to_string())
    }
}

pub fn load_subtitle_file(path: &str) -> Result<(), String> {
    #[cfg(target_os = "windows")]
    {
        let pipe = match connect_to_mpv_pipe() {
            Some(p) => p,
            None => return Err("MPV not connected".to_string()),
        };

        let before_tracks = {
            let cmd = MpvCommand {
                command: vec![
                    serde_json::json!("get_property"),
                    serde_json::json!("track-list"),
                ],
                request_id: None,
            };
            send_command(pipe, &cmd)
                .and_then(|resp| resp.data)
                .map(parse_track_list)
                .unwrap_or_default()
        };

        let cmd = MpvCommand {
            command: vec![
                serde_json::json!("sub-add"),
                serde_json::json!(path),
                serde_json::json!("select"),
            ],
            request_id: None,
        };

        let result = send_command(pipe, &cmd);

        match result {
            Some(resp) if resp.error.as_deref().unwrap_or("success") == "success" => {
                let after_tracks = {
                    let track_cmd = MpvCommand {
                        command: vec![
                            serde_json::json!("get_property"),
                            serde_json::json!("track-list"),
                        ],
                        request_id: None,
                    };
                    send_command(pipe, &track_cmd)
                        .and_then(|track_resp| track_resp.data)
                        .map(parse_track_list)
                        .unwrap_or_default()
                };

                let next_subtitle = after_tracks
                    .iter()
                    .filter(|track| track.type_ == "sub")
                    .find(|track| !before_tracks.iter().any(|before| before.id == track.id))
                    .cloned()
                    .or_else(|| {
                        after_tracks
                            .iter()
                            .filter(|track| track.type_ == "sub" && track.selected)
                            .cloned()
                            .next()
                    })
                    .or_else(|| {
                        after_tracks
                            .iter()
                            .filter(|track| track.type_ == "sub")
                            .cloned()
                            .max_by_key(|track| track.id)
                    });

                if let Some(track) = next_subtitle {
                    // A track request that still waits must not replace this one.
                    SUBTITLE_TRACK_REQUEST.fetch_add(1, Ordering::SeqCst);
                    let select_cmd = MpvCommand {
                        command: vec![
                            serde_json::json!("set_property"),
                            serde_json::json!("sid"),
                            serde_json::json!(track.id),
                        ],
                        request_id: None,
                    };
                    let _ = send_command(pipe, &select_cmd);
                    info!(
                        "[MPV IPC] Loaded generated subtitle track {} for {}",
                        track.id, path
                    );
                }

                unsafe {
                    let _ = CloseHandle(pipe);
                }
                Ok(())
            }
            Some(resp) => {
                unsafe {
                    let _ = CloseHandle(pipe);
                }
                Err(resp
                    .error
                    .unwrap_or_else(|| "Failed to load subtitle".to_string()))
            }
            None => {
                unsafe {
                    let _ = CloseHandle(pipe);
                }
                Err("No response from MPV".to_string())
            }
        }
    }

    #[cfg(not(target_os = "windows"))]
    {
        let _ = path;
        Err("Not implemented for this platform".to_string())
    }
}

pub fn upsert_live_subtitle_file(path: &str) -> Result<(), String> {
    #[cfg(target_os = "windows")]
    {
        let pipe = connect_to_mpv_pipe().ok_or_else(|| "MPV not connected".to_string())?;
        let track_list = send_command(
            pipe,
            &MpvCommand {
                command: vec![
                    serde_json::json!("get_property"),
                    serde_json::json!("track-list"),
                ],
                request_id: None,
            },
        )
        .and_then(|response| response.data)
        .and_then(|value| value.as_array().cloned())
        .unwrap_or_default();
        let normalized_path = path.replace('/', "\\").to_ascii_lowercase();
        let mut matching_tracks: Vec<(i64, bool)> = track_list
            .iter()
            .filter(|track| track.get("type").and_then(|value| value.as_str()) == Some("sub"))
            .filter_map(|track| {
                let external_filename = track
                    .get("external-filename")
                    .and_then(|value| value.as_str())?;
                if external_filename.replace('/', "\\").to_ascii_lowercase() != normalized_path {
                    return None;
                }
                Some((
                    track.get("id").and_then(|value| value.as_i64())?,
                    track
                        .get("selected")
                        .and_then(|value| value.as_bool())
                        .unwrap_or(false),
                ))
            })
            .collect();

        if !matching_tracks.is_empty() {
            matching_tracks.sort_by_key(|(_, selected)| !*selected);
            let keep_id = matching_tracks[0].0;
            for (track_id, _) in matching_tracks.iter().skip(1) {
                let _ = send_command(
                    pipe,
                    &MpvCommand {
                        command: vec![serde_json::json!("sub-remove"), serde_json::json!(track_id)],
                        request_id: None,
                    },
                );
            }
            // A track request that still waits must not replace this one.
            SUBTITLE_TRACK_REQUEST.fetch_add(1, Ordering::SeqCst);
            let _ = send_command(
                pipe,
                &MpvCommand {
                    command: vec![
                        serde_json::json!("set_property"),
                        serde_json::json!("sid"),
                        serde_json::json!(keep_id),
                    ],
                    request_id: None,
                },
            );
            let result = send_command(
                pipe,
                &MpvCommand {
                    command: vec![serde_json::json!("sub-reload"), serde_json::json!(keep_id)],
                    request_id: None,
                },
            );
            unsafe {
                let _ = CloseHandle(pipe);
            }
            return match result {
                Some(response) if response.error.as_deref().unwrap_or("success") == "success" => {
                    Ok(())
                }
                Some(response) => Err(response
                    .error
                    .unwrap_or_else(|| "Failed to reload live subtitle".to_string())),
                None => Err("No response from MPV".to_string()),
            };
        }

        unsafe {
            let _ = CloseHandle(pipe);
        }
        load_subtitle_file(path)
    }

    #[cfg(not(target_os = "windows"))]
    {
        let _ = path;
        Err("Not implemented for this platform".to_string())
    }
}

pub fn set_media_title(title: &str) -> Result<(), String> {
    #[cfg(target_os = "windows")]
    {
        set_property_until_answered(
            &MEDIA_TITLE_REQUEST,
            "force-media-title",
            serde_json::json!(title),
            connect_to_mpv_pipe_with_retry,
        )
    }

    #[cfg(not(target_os = "windows"))]
    {
        let _ = title;
        Err("Not implemented for this platform".to_string())
    }
}

pub fn seek_absolute_time(seconds: f64, expected_filename: &str) -> Result<(), String> {
    if !seconds.is_finite() || seconds < 0.0 {
        return Err("Invalid absolute seek time".to_string());
    }
    if expected_filename.trim().is_empty() {
        return Err("Expected MPV filename is required for an absolute seek".to_string());
    }

    #[cfg(target_os = "windows")]
    {
        let pipe = connect_to_mpv_pipe_with_retry()
            .ok_or_else(|| "MPV not connected after retry".to_string())?;
        let current_filename = get_property_value(pipe, "filename")
            .and_then(|value| value.as_str().map(str::to_owned));
        if current_filename.as_deref() != Some(expected_filename) {
            unsafe {
                let _ = CloseHandle(pipe);
            }
            return Err(format!(
                "MPV item changed before segment seek (expected {expected_filename:?}, current {current_filename:?})"
            ));
        }
        let cmd = MpvCommand {
            command: vec![
                serde_json::json!("seek"),
                serde_json::json!(seconds),
                serde_json::json!("absolute+exact"),
            ],
            request_id: None,
        };

        let result = send_command(pipe, &cmd);
        unsafe {
            let _ = CloseHandle(pipe);
        }

        match result {
            Some(resp) if resp.error.as_deref().unwrap_or("success") == "success" => Ok(()),
            Some(resp) => Err(resp
                .error
                .unwrap_or_else(|| "Failed to seek player".to_string())),
            None => Err("No response from MPV".to_string()),
        }
    }

    #[cfg(not(target_os = "windows"))]
    {
        let _ = (seconds, expected_filename);
        Err("Not implemented for this platform".to_string())
    }
}

pub fn set_detected_segments(
    segments: Vec<PlayerDetectedSegment>,
    expected_filename: &str,
) -> Result<(), String> {
    if expected_filename.trim().is_empty() {
        return Err("Expected MPV filename is required for detected segments".to_string());
    }
    if segments.len() > 3 {
        return Err("At most one Intro, Recap, and Outro segment may be published".to_string());
    }
    for (index, segment) in segments.iter().enumerate() {
        if !segment.start_sec.is_finite()
            || !segment.end_sec.is_finite()
            || segment.start_sec < 0.0
            || segment.end_sec <= segment.start_sec
        {
            return Err(format!("Invalid detected segment at index {index}"));
        }
        if segments[..index]
            .iter()
            .any(|existing| existing.kind == segment.kind)
        {
            return Err(format!(
                "Duplicate detected segment kind: {:?}",
                segment.kind
            ));
        }
    }

    #[cfg(target_os = "windows")]
    {
        let pipe = connect_to_mpv_pipe_with_retry()
            .ok_or_else(|| "MPV not connected after retry".to_string())?;
        let current_filename = get_property_value(pipe, "filename")
            .and_then(|value| value.as_str().map(str::to_owned));
        if current_filename.as_deref() != Some(expected_filename) {
            unsafe {
                let _ = CloseHandle(pipe);
            }
            return Err(format!(
                "MPV item changed before detected segments were published (expected {expected_filename:?}, current {current_filename:?})"
            ));
        }

        let command = MpvCommand {
            command: vec![
                serde_json::json!("set_property"),
                serde_json::json!("user-data/streamee-detected-segments"),
                serde_json::json!(segments),
            ],
            request_id: None,
        };
        let result = send_command(pipe, &command);
        unsafe {
            let _ = CloseHandle(pipe);
        }
        confirmed_unit_command(result, "publish detected segments")
    }

    #[cfg(not(target_os = "windows"))]
    {
        let _ = (segments, expected_filename);
        Err("Not implemented for this platform".to_string())
    }
}

#[cfg(target_os = "windows")]
fn refresh_playback_position(pipe: HANDLE, state: &mut PlaybackSessionState) -> bool {
    let mut updated = false;

    if let Some(position) = get_property_value(pipe, "percent-pos").and_then(|value| value.as_f64())
    {
        state.update_progress(position);
        updated = true;
    }

    if let Some(playback_time) =
        get_property_value(pipe, "playback-time").and_then(|value| value.as_f64())
    {
        state.update_playback_time(playback_time);
        updated = true;
    }

    // Duration is initially unavailable while MPV is idle/loading. Its one
    // observed property-change can be consumed by one of the commands sharing
    // this IPC pipe, leaving every later progress event at duration=0. Refresh
    // it with position so resumed playback and segment detection cannot remain
    // permanently gated after the file becomes ready.
    if let Some(duration) = get_property_value(pipe, "duration").and_then(|value| value.as_f64()) {
        if duration.is_finite() && duration > 0.0 {
            state.update_duration(duration);
        }
    }

    updated
}

#[cfg(target_os = "windows")]
fn read_events(pipe: HANDLE) -> Vec<MpvResponse> {
    use std::time::{Duration, Instant};
    use windows::Win32::System::Pipes::PeekNamedPipe;

    let start = Instant::now();

    let mut bytes_available = 0u32;
    unsafe {
        let _ = PeekNamedPipe(pipe, None, 0, None, Some(&mut bytes_available), None);
    }

    if start.elapsed() > Duration::from_millis(50) || bytes_available == 0 {
        return Vec::new();
    }

    std::thread::sleep(Duration::from_millis(10));

    unsafe {
        let mut buffer = vec![0u8; 8192];
        let mut read = 0u32;

        let result = ReadFile(pipe, Some(&mut buffer), Some(&mut read as *mut u32), None);

        if result.is_ok() && read > 0 {
            let data = &buffer[..read as usize];
            let text = String::from_utf8_lossy(data);
            // Parse ALL lines, not just the first — avoids dropping buffered events
            return text
                .lines()
                .filter_map(|line| serde_json::from_str::<MpvResponse>(line).ok())
                .collect();
        }
        Vec::new()
    }
}

#[cfg(target_os = "windows")]
pub fn start_player_watcher(app_handle: AppHandle) {
    if WATCHER_RUNNING.swap(true, Ordering::SeqCst) {
        info!("Player watcher already running");
        return;
    }

    std::thread::spawn(move || {
        info!("Starting MPV IPC watcher (will connect when MPV starts)");

        loop {
            if !WATCHER_RUNNING.load(Ordering::SeqCst) {
                break;
            }

            let pipe = match connect_to_mpv_pipe() {
                Some(p) => p,
                None => {
                    std::thread::sleep(Duration::from_millis(2000));
                    continue;
                }
            };

            let mut mpv_pid = 0u32;
            unsafe {
                use windows::Win32::System::Pipes::GetNamedPipeServerProcessId;
                let _ = GetNamedPipeServerProcessId(pipe, &mut mpv_pid);
            }
            let ended_pid = ENDED_MPV_PID.load(Ordering::SeqCst);
            if ended_pid != 0 {
                if ended_pid == mpv_pid && process_is_running(mpv_pid) {
                    // Still closing after its shutdown was reported; not a new player.
                    unsafe {
                        let _ = CloseHandle(pipe);
                    }
                    std::thread::sleep(Duration::from_millis(250));
                    continue;
                }
                if !process_is_running(ended_pid) {
                    let _ = ENDED_MPV_PID.compare_exchange(
                        ended_pid,
                        0,
                        Ordering::SeqCst,
                        Ordering::SeqCst,
                    );
                }
            }

            info!("Connected to MPV IPC pipe");
            let _ = app_handle.emit("player://reconnected", serde_json::json!({}));
            WATCHED_MPV_PID.store(mpv_pid, Ordering::SeqCst);

            for (id, property) in [
                (1, "pause"),
                (4, "duration"),
                (5, "filename"),
                (6, "playlist-pos"),
                (7, "aid"),
            ] {
                let cmd = MpvCommand {
                    command: vec![
                        serde_json::json!("observe_property"),
                        serde_json::json!(id),
                        serde_json::json!(property),
                    ],
                    request_id: Some(id),
                };
                let _ = send_command(pipe, &cmd);
            }

            let mut last_hdr_state = None;
            if mpv_pid != 0 {
                sync_hdr_state(
                    &mut last_hdr_state,
                    crate::get_mpv_monitor_hdr_state(mpv_pid),
                    |state| set_hdr_state_property(pipe, state),
                );
            }
            set_svp_enabled_property(
                pipe,
                crate::get_bool_setting(&app_handle, "svpAutoStartEnabled")
                    && !crate::get_bool_setting(&app_handle, "mpvRifeEnabled")
                    && !crate::get_bool_setting(&app_handle, "mpvOptiflowEnabled")
                    && !optiflow_session_active_or_expected(),
            );

            let mut current_state = PlaybackSessionState::new();
            current_state.reset_for_reconnect();
            current_state.mpv_pid = mpv_pid;
            let mut shutdown_announced = false;
            let mut was_paused = true;
            let mut last_playlist_pos: i64 = -1;
            let mut last_playlist_filename = String::new();
            let mut last_playlist_path = String::new();
            let mut playlist_identity_dirty = false;
            let mut last_progress_emit = std::time::Instant::now();
            let progress_interval = std::time::Duration::from_secs(2);
            let mut last_progress_poll = std::time::Instant::now();
            let mut last_pause_poll = std::time::Instant::now();
            let pause_poll_interval = std::time::Duration::from_millis(500);
            let mut last_hdr_poll = std::time::Instant::now();
            let hdr_poll_interval = std::time::Duration::from_secs(1);
            let mut last_pipe_health_check = std::time::Instant::now();
            let pipe_health_check_interval = std::time::Duration::from_secs(2);
            let mut last_audio_track_id: Option<i64> = None;
            let mut audio_track_initialized = false;
            let mut main_window_always_on_top: Option<bool> = None;
            let mut fullscreen_guard = crate::fullscreen_guard::FullscreenGuard::new();
            let main_hwnd = crate::get_main_window_hwnd(&app_handle).ok();
            let mut mpv_fullscreen = false;
            let mut mpv_ontop = false;
            let mut last_hdr_toggle_request = 0i64;
            let mut last_svp_restart_request = 0i64;
            let mut last_smart_next_request = 0i64;
            let mut last_segment_feedback_rendered_request = 0i64;
            let mut last_segment_feedback_response_request = 0i64;
            let mut pipe_disconnected = false;
            let mut rife_health_filename = String::new();
            let mut rife_health_started: Option<std::time::Instant> = None;
            let mut rife_health_last_report: Option<std::time::Instant> = None;
            let mut rife_health_last_state: Option<&'static str> = None;
            let mut rife_restart_attempts = 0usize;
            let mut rife_failure_seen_at: Option<std::time::Instant> = None;
            let mut rife_last_failure: Option<f64> = None;
            let mut rife_previous_file_failure: Option<f64> = None;

            // Get initial state before entering loop
            {
                let pause_cmd = MpvCommand {
                    command: vec![
                        serde_json::json!("get_property"),
                        serde_json::json!("pause"),
                    ],
                    request_id: None,
                };
                if let Some(resp) = send_command(pipe, &pause_cmd) {
                    if let Some(data) = resp.data {
                        if let Some(is_paused) = data.as_bool() {
                            was_paused = is_paused;
                            current_state.paused = is_paused;
                        }
                    }
                }

                refresh_playback_position(pipe, &mut current_state);
            }

            loop {
                if !WATCHER_RUNNING.load(Ordering::SeqCst) {
                    unsafe {
                        let _ = CloseHandle(pipe);
                    }
                    break;
                }

                // Re-read the current monitor after Windows HDR changes or window moves.
                if mpv_pid != 0 && last_hdr_poll.elapsed() >= hdr_poll_interval {
                    last_hdr_poll = std::time::Instant::now();
                    sync_hdr_state(
                        &mut last_hdr_state,
                        crate::get_mpv_monitor_hdr_state(mpv_pid),
                        |state| set_hdr_state_property(pipe, state),
                    );
                }

                // Keep the taskbar below fullscreen MPV. Runs every pass so a
                // switch to another app drops MPV's topmost state quickly.
                if mpv_pid != 0 {
                    fullscreen_guard.sync(mpv_pid, main_hwnd, mpv_fullscreen, mpv_ontop);
                }

                // Poll pause state every 500ms
                if last_pause_poll.elapsed() >= pause_poll_interval {
                    last_pause_poll = std::time::Instant::now();
                    if EXPECTED_RIFE_PID.load(Ordering::SeqCst) == mpv_pid {
                        if let Some(speed) =
                            get_property_value(pipe, "speed").and_then(|value| value.as_f64())
                        {
                            let now = std::time::SystemTime::now()
                                .duration_since(std::time::UNIX_EPOCH)
                                .unwrap_or_default()
                                .as_secs_f64();
                            let control = serde_json::json!({"pid": mpv_pid, "speed": speed, "updatedAt": now});
                            let _ = std::fs::write(
                                rife_state_path(mpv_pid, "control"),
                                control.to_string(),
                            );
                        }
                    }
                    let _ = send_command(
                        pipe,
                        &MpvCommand {
                            command: vec![
                                serde_json::json!("set_property"),
                                serde_json::json!("user-data/streamee-optiflow-clock-allowed"),
                                serde_json::json!({
                                    "allowed": crate::optiflow_clocks::allowed(&app_handle, mpv_pid),
                                    "heartbeat": std::time::SystemTime::now()
                                        .duration_since(std::time::UNIX_EPOCH).unwrap_or_default().as_secs(),
                                }),
                            ],
                            request_id: None,
                        },
                    );
                    // Command polling on the observed pipe can consume MPV
                    // property notifications. Reconcile playlist identity on
                    // the same cadence through a separate IPC client.
                    playlist_identity_dirty = true;

                    // Get current pause state
                    let pause_cmd = MpvCommand {
                        command: vec![
                            serde_json::json!("get_property"),
                            serde_json::json!("pause"),
                        ],
                        request_id: None,
                    };
                    if let Some(resp) = send_command(pipe, &pause_cmd) {
                        if let Some(data) = resp.data {
                            if let Some(is_paused) = data.as_bool() {
                                // Emit immediately on state change
                                if is_paused && !was_paused {
                                    debug!(
                                        "[MPV IPC] Pause detected at {}%",
                                        current_state.percent_pos
                                    );
                                    let _ = app_handle.emit(
                                        "player://pause",
                                        serde_json::json!({
                                            "percent_pos": current_state.percent_pos,
                                            "playback_time": current_state.playback_time,
                                            "duration": current_state.duration,
                                            "filename": current_state.filename,
                                            "playlist_pos": current_state.playlist_pos,
                                        }),
                                    );
                                } else if !is_paused && was_paused {
                                    debug!("[MPV IPC] Play detected");
                                    let _ = app_handle.emit(
                                        "player://play",
                                        serde_json::json!({
                                            "percent_pos": current_state.percent_pos,
                                            "playback_time": current_state.playback_time,
                                            "duration": current_state.duration,
                                            "filename": current_state.filename,
                                            "playlist_pos": current_state.playlist_pos,
                                        }),
                                    );
                                }
                                current_state.paused = is_paused;
                                was_paused = is_paused;
                            }
                        }
                    }

                    if let Some(fullscreen) =
                        get_property_value(pipe, "fullscreen").and_then(|value| value.as_bool())
                    {
                        mpv_fullscreen = fullscreen;
                    }

                    if let Some(always_on_top) =
                        get_property_value(pipe, "ontop").and_then(|value| value.as_bool())
                    {
                        mpv_ontop = always_on_top;
                        if main_window_always_on_top != Some(always_on_top) {
                            set_main_window_always_on_top(&app_handle, always_on_top);
                            main_window_always_on_top = Some(always_on_top);
                        }
                    }

                    if last_progress_poll.elapsed() >= progress_interval {
                        last_progress_poll = std::time::Instant::now();
                        if refresh_playback_position(pipe, &mut current_state) {
                            let _ = app_handle.emit(
                                "player://progress",
                                serde_json::json!({
                                    "percent_pos": current_state.percent_pos,
                                    "playback_time": current_state.playback_time,
                                    "duration": current_state.duration,
                                    "filename": current_state.filename,
                                    "playlist_pos": current_state.playlist_pos,
                                }),
                            );
                            last_progress_emit = std::time::Instant::now();
                        }

                        let expected_rife_pid = EXPECTED_RIFE_PID.load(Ordering::SeqCst);
                        let expected_multiplier = EXPECTED_RIFE_MULTIPLIER.load(Ordering::SeqCst);
                        if expected_rife_pid == mpv_pid
                            && expected_multiplier != 0
                            && !current_state.filename.is_empty()
                        {
                            if rife_health_filename != current_state.filename {
                                rife_health_filename = current_state.filename.clone();
                                rife_health_started = Some(std::time::Instant::now());
                                rife_health_last_report = None;
                                rife_health_last_state = None;
                                rife_restart_attempts = 0;
                                rife_failure_seen_at = None;
                                rife_previous_file_failure = rife_last_failure;
                            }
                            let now = std::time::Instant::now();
                            let elapsed = rife_health_started
                                .map(|started| started.elapsed())
                                .unwrap_or_default();
                            let report_due = rife_health_last_report
                                .map(|reported| reported.elapsed() >= RIFE_HEALTH_REPORT_INTERVAL)
                                .unwrap_or(true);
                            let startup_failure =
                                read_rife_startup_failure(mpv_pid).filter(|failure| {
                                    rife_failure_is_current(
                                        failure.failed_at,
                                        rife_previous_file_failure,
                                        elapsed,
                                    )
                                });
                            if let Some(failure) = startup_failure {
                                rife_last_failure = Some(failure.failed_at);
                                let reason: String = failure.error.chars().take(160).collect();
                                let seen_at = *rife_failure_seen_at.get_or_insert(now);
                                match rife_restart_delay(rife_restart_attempts) {
                                    Some(delay) => {
                                        let state = "startup_failed";
                                        if rife_health_last_state != Some(state) {
                                            emit_rife_playback_status(
                                                &app_handle,
                                                pipe,
                                                "failed",
                                                mpv_pid,
                                                expected_multiplier,
                                                &current_state.filename,
                                                None,
                                                None,
                                                None,
                                                None,
                                                &format!(
                                                    "RIFE did not start ({reason}); trying again in {} s",
                                                    delay.as_secs()
                                                ),
                                                true,
                                                None,
                                            );
                                            rife_health_last_state = Some(state);
                                            rife_health_last_report = Some(now);
                                        }
                                        if seen_at.elapsed() >= delay {
                                            rife_restart_attempts += 1;
                                            rife_failure_seen_at = None;
                                            // Remove the report first: the new filter can fail
                                            // and write a new one before the toggle returns.
                                            let report_path = rife_state_path(mpv_pid, "failed");
                                            let report = std::fs::read(&report_path);
                                            let _ = std::fs::remove_file(&report_path);
                                            let restarted = restart_rife_filter(pipe);
                                            if let (false, false, Ok(report)) =
                                                (restarted, report_path.exists(), report)
                                            {
                                                // Keep the failure for the next attempt.
                                                let _ = std::fs::write(&report_path, report);
                                            }
                                            let message = format!(
                                                "RIFE is starting again (attempt {} of {})",
                                                rife_restart_attempts,
                                                RIFE_RESTART_DELAYS.len()
                                            );
                                            warn!(
                                                event = "rife.session_restart",
                                                source = "backend",
                                                subsystem = "rife.playback",
                                                status = if restarted { "Restarted" } else { "Failed" },
                                                playback_session_id = mpv_pid,
                                                multiplier = expected_multiplier,
                                                attempt = rife_restart_attempts,
                                                restarted,
                                                error = %reason,
                                                filename = %current_state.filename,
                                                "[RIFE] Restarting the filter after a startup failure"
                                            );
                                            if restarted {
                                                show_hdr_message(pipe, &message);
                                                publish_rife_playback_status(
                                                    &app_handle,
                                                    serde_json::json!({
                                                        "status": "pending",
                                                        "pid": mpv_pid,
                                                        "multiplier": expected_multiplier,
                                                        "filename": &current_state.filename,
                                                        "message": message,
                                                    }),
                                                );
                                                rife_health_started = Some(now);
                                                rife_health_last_state = None;
                                                rife_health_last_report = None;
                                            }
                                        }
                                    }
                                    None => {
                                        let state = "startup_exhausted";
                                        if rife_health_last_state != Some(state) || report_due {
                                            emit_rife_playback_status(
                                                &app_handle,
                                                pipe,
                                                "failed",
                                                mpv_pid,
                                                expected_multiplier,
                                                &current_state.filename,
                                                None,
                                                None,
                                                None,
                                                None,
                                                &format!(
                                                    "RIFE did not start after {} attempts ({reason})",
                                                    RIFE_RESTART_DELAYS.len() + 1
                                                ),
                                                rife_health_last_state != Some(state),
                                                None,
                                            );
                                            rife_health_last_state = Some(state);
                                            rife_health_last_report = Some(now);
                                        }
                                    }
                                }
                            } else {
                                match inspect_rife_filter(pipe) {
                                    Some(true) if elapsed >= RIFE_HEALTH_WARMUP => {
                                        let container_fps =
                                            get_property_value(pipe, "container-fps")
                                                .and_then(|value| value.as_f64());
                                        let telemetry = read_rife_telemetry(mpv_pid);
                                        let output_fps = telemetry
                                            .as_ref()
                                            .map(|value| value.source_fps + value.generated_fps);
                                        let (status, state, message) = rife_health_details(
                                            telemetry.as_ref(),
                                            current_state.paused,
                                        );
                                        {
                                            if rife_health_last_state != Some(state) || report_due {
                                                let input_video =
                                                    get_property_value(pipe, "video-params");
                                                let output_video =
                                                    get_property_value(pipe, "video-out-params");
                                                emit_rife_playback_status(
                                                    &app_handle,
                                                    pipe,
                                                    status,
                                                    mpv_pid,
                                                    expected_multiplier,
                                                    &current_state.filename,
                                                    container_fps,
                                                    output_fps,
                                                    input_video,
                                                    output_video,
                                                    &message,
                                                    !current_state.paused
                                                        && rife_health_last_state != Some(state),
                                                    telemetry.as_ref(),
                                                );
                                                rife_health_last_state = Some(state);
                                                rife_health_last_report = Some(now);
                                            }
                                        }
                                    }
                                    Some(false) if elapsed >= RIFE_HEALTH_WARMUP => {
                                        let state = "disabled";
                                        if rife_health_last_state != Some(state) || report_due {
                                            emit_rife_playback_status(
                                                &app_handle,
                                                pipe,
                                                "failed",
                                                mpv_pid,
                                                expected_multiplier,
                                                &current_state.filename,
                                                None,
                                                None,
                                                None,
                                                None,
                                                "The RIFE filter is present but disabled",
                                                rife_health_last_state != Some(state),
                                                None,
                                            );
                                            rife_health_last_state = Some(state);
                                            rife_health_last_report = Some(now);
                                        }
                                    }
                                    None if elapsed >= RIFE_HEALTH_FAILURE_DEADLINE => {
                                        let state = "missing";
                                        if rife_health_last_state != Some(state) || report_due {
                                            emit_rife_playback_status(
                                                &app_handle,
                                                pipe,
                                                "failed",
                                                mpv_pid,
                                                expected_multiplier,
                                                &current_state.filename,
                                                None,
                                                None,
                                                None,
                                                None,
                                                "The RIFE filter did not initialize",
                                                rife_health_last_state != Some(state),
                                                None,
                                            );
                                            rife_health_last_state = Some(state);
                                            rife_health_last_report = Some(now);
                                        }
                                    }
                                    _ => {}
                                }
                            }
                        }
                    }

                    let current_audio_track_id =
                        get_property_value(pipe, "aid").and_then(|value| {
                            value.as_i64().or_else(|| {
                                value.as_str().and_then(|text| text.parse::<i64>().ok())
                            })
                        });
                    if !audio_track_initialized || current_audio_track_id != last_audio_track_id {
                        audio_track_initialized = true;
                        last_audio_track_id = current_audio_track_id;
                        let _ = app_handle.emit(
                            "player://audio-track-changed",
                            serde_json::json!({ "track_id": current_audio_track_id }),
                        );
                    }

                    // Poll a durable user-data request rather than relying on a
                    // transient client-message event, which another IPC read
                    // could consume before this watcher sees it.
                    let hdr_request_cmd = MpvCommand {
                        command: vec![
                            serde_json::json!("get_property"),
                            serde_json::json!("user-data/streamee-hdr-toggle-request"),
                        ],
                        request_id: None,
                    };
                    if let Some(request) = send_command(pipe, &hdr_request_cmd)
                        .and_then(|response| response.data)
                        .and_then(|value| value.as_i64())
                    {
                        if request > last_hdr_toggle_request && mpv_pid != 0 {
                            last_hdr_toggle_request = request;
                            match crate::toggle_mpv_monitor_hdr(mpv_pid) {
                                Ok(state) => {
                                    sync_hdr_state(&mut last_hdr_state, Ok(state), |state| {
                                        set_hdr_state_property(pipe, state)
                                    });
                                    if state.supported {
                                        crate::suppress_auto_hdr_for_manual_restart();
                                        show_hdr_message(
                                            pipe,
                                            if state.enabled {
                                                "Windows HDR enabled on playback monitor"
                                            } else {
                                                "Windows HDR disabled on playback monitor"
                                            },
                                        );
                                        let _ = app_handle.emit(
                                            "player://hdr-restart-required",
                                            serde_json::json!({
                                                "pid": mpv_pid,
                                                "enabled": state.enabled,
                                                "percent_pos": current_state.percent_pos,
                                                "playback_time": current_state.playback_time,
                                                "duration": current_state.duration,
                                                "filename": current_state.filename,
                                                "playlist_pos": current_state.playlist_pos,
                                            }),
                                        );
                                    } else {
                                        show_hdr_message(
                                            pipe,
                                            "HDR is not supported on the playback monitor",
                                        );
                                    }
                                }
                                Err(err) => show_hdr_message(
                                    pipe,
                                    &format!("Could not toggle Windows HDR: {err}"),
                                ),
                            }
                        }
                    }

                    let svp_request_cmd = MpvCommand {
                        command: vec![
                            serde_json::json!("get_property"),
                            serde_json::json!("user-data/streamee-svp-restart-request"),
                        ],
                        request_id: None,
                    };
                    if let Some(request) = send_command(pipe, &svp_request_cmd)
                        .and_then(|response| response.data)
                        .and_then(|value| value.as_i64())
                    {
                        if request > last_svp_restart_request {
                            last_svp_restart_request = request;
                            match crate::restart_svp_from_settings(&app_handle) {
                                Ok(()) => show_hdr_message(pipe, "SVP restarted"),
                                Err(err) => {
                                    show_hdr_message(pipe, &format!("Could not restart SVP: {err}"))
                                }
                            }
                        }
                    }

                    let smart_next_request_cmd = MpvCommand {
                        command: vec![
                            serde_json::json!("get_property"),
                            serde_json::json!("user-data/streamee-smart-next-request"),
                        ],
                        request_id: None,
                    };
                    if let Some(request) = send_command(pipe, &smart_next_request_cmd)
                        .and_then(|response| response.data)
                        .and_then(|value| value.as_i64())
                    {
                        if request > 0 && request != last_smart_next_request {
                            last_smart_next_request = request;
                            let direction = get_property_value(
                                pipe,
                                "user-data/streamee-smart-episode-direction",
                            )
                            .and_then(|value| value.as_str().map(str::to_owned))
                            .map(|value| match value.as_str() {
                                "previous" => SmartEpisodeDirection::Previous,
                                _ => SmartEpisodeDirection::Next,
                            })
                            .unwrap_or(SmartEpisodeDirection::Next);
                            // The episode menu writes a specific target; the
                            // previous/next buttons do not. Clear it so that a
                            // later previous/next request does not reuse it.
                            let target =
                                get_property_value(pipe, "user-data/streamee-smart-episode-target")
                                    .and_then(|value| {
                                        value.as_str().and_then(parse_smart_episode_target)
                                    });
                            if target.is_some() {
                                let clear_target_cmd = MpvCommand {
                                    command: vec![
                                        serde_json::json!("set_property"),
                                        serde_json::json!(
                                            "user-data/streamee-smart-episode-target"
                                        ),
                                        serde_json::json!(""),
                                    ],
                                    request_id: None,
                                };
                                let _ = send_command(pipe, &clear_target_cmd);
                            }
                            let clear_request_cmd = MpvCommand {
                                command: vec![
                                    serde_json::json!("set_property"),
                                    serde_json::json!("user-data/streamee-smart-next-request"),
                                    serde_json::json!(0),
                                ],
                                request_id: None,
                            };
                            let _ = send_command(pipe, &clear_request_cmd);
                            let accepted = SMART_NEXT_PENDING_REQUEST
                                .lock()
                                .map(|mut pending| {
                                    if pending.is_none() {
                                        *pending = Some(SmartNextPendingRequest {
                                            request_id: request,
                                            mpv_pid,
                                            direction,
                                            target,
                                        });
                                        true
                                    } else {
                                        false
                                    }
                                })
                                .unwrap_or(false);
                            if accepted {
                                info!(
                                    "[MPV IPC] Smart episode request {request} retained for renderer (MPV {mpv_pid}, direction={direction:?}, target={target:?})"
                                );
                                let _ = app_handle.emit(
                                    "player://smart-next-requested",
                                    serde_json::json!({
                                        "request_id": request,
                                        "mpv_pid": mpv_pid,
                                        "direction": direction,
                                        "target": target,
                                        "filename": current_state.filename,
                                        "playlist_pos": current_state.playlist_pos,
                                    }),
                                );
                            } else {
                                debug!("[MPV IPC] Ignoring Smart Next request {request}; another request is still pending");
                            }
                        }
                    }

                    let segment_feedback_rendered_request = get_property_value(
                        pipe,
                        "user-data/streamee-segment-feedback-rendered-request",
                    )
                    .and_then(|value| {
                        value
                            .as_i64()
                            .or_else(|| value.as_str().and_then(|text| text.parse::<i64>().ok()))
                    })
                    .unwrap_or(0);
                    if segment_feedback_rendered_request > 0
                        && segment_feedback_rendered_request
                            != last_segment_feedback_rendered_request
                    {
                        last_segment_feedback_rendered_request = segment_feedback_rendered_request;
                        let clear_rendered_request = MpvCommand {
                            command: vec![
                                serde_json::json!("set_property"),
                                serde_json::json!(
                                    "user-data/streamee-segment-feedback-rendered-request"
                                ),
                                serde_json::json!(0),
                            ],
                            request_id: None,
                        };
                        let _ = send_command(pipe, &clear_rendered_request);
                        let _ = app_handle.emit(
                            "player://segment-feedback-rendered",
                            serde_json::json!({
                                "request_id": segment_feedback_rendered_request,
                                "filename": current_state.filename,
                                "playlist_pos": current_state.playlist_pos,
                            }),
                        );
                    }

                    let segment_feedback_request = get_property_value(
                        pipe,
                        "user-data/streamee-segment-feedback-response-request",
                    )
                    .and_then(|value| {
                        value
                            .as_i64()
                            .or_else(|| value.as_str().and_then(|text| text.parse::<i64>().ok()))
                    })
                    .unwrap_or(0);
                    if segment_feedback_request > 0
                        && segment_feedback_request != last_segment_feedback_response_request
                    {
                        let response = get_property_value(
                            pipe,
                            "user-data/streamee-segment-feedback-response",
                        )
                        .and_then(|value| value.as_str().map(str::to_owned));
                        if let Some(response) = response.filter(|value| {
                            matches!(
                                value.as_str(),
                                "yes" | "no" | "not-sure" | "dismissed" | "automatic"
                            )
                        }) {
                            let hidden_reason = get_property_value(
                                pipe,
                                "user-data/streamee-segment-feedback-hidden-reason",
                            )
                            .and_then(|value| value.as_str().map(str::to_owned))
                            .filter(|value| {
                                matches!(
                                    value.as_str(),
                                    "user-response"
                                        | "timeout"
                                        | "countdown-completed"
                                        | "replaced"
                                        | "unknown"
                                )
                            })
                            .unwrap_or_else(|| "unknown".to_string());
                            last_segment_feedback_response_request = segment_feedback_request;
                            let clear_request = MpvCommand {
                                command: vec![
                                    serde_json::json!("set_property"),
                                    serde_json::json!(
                                        "user-data/streamee-segment-feedback-response-request"
                                    ),
                                    serde_json::json!(0),
                                ],
                                request_id: None,
                            };
                            let _ = send_command(pipe, &clear_request);
                            let _ = app_handle.emit(
                                "player://segment-feedback",
                                serde_json::json!({
                                    "request_id": segment_feedback_request,
                                    "response": response,
                                    "hidden_reason": hidden_reason,
                                    "filename": current_state.filename,
                                    "playlist_pos": current_state.playlist_pos,
                                }),
                            );
                        }
                    }
                }

                let events = read_events(pipe);
                if !events.is_empty() {
                    for resp in events {
                        if let Some(event_type) = resp.event.as_deref() {
                            match event_type {
                                "property-change" => {
                                    let id = resp.id.unwrap_or(0);
                                    let name = resp.name.clone().unwrap_or_default();
                                    let data = resp.data.clone();

                                    match id {
                                        1 if name == "pause" => {
                                            if let Some(data_val) = data {
                                                if let Some(is_paused) = data_val.as_bool() {
                                                    if is_paused && !was_paused {
                                                        refresh_playback_position(
                                                            pipe,
                                                            &mut current_state,
                                                        );
                                                        info!(
                                                            "[MPV IPC] Pause detected at {}%",
                                                            current_state.percent_pos
                                                        );
                                                        let _ = app_handle.emit("player://pause", serde_json::json!({
                                                        "percent_pos": current_state.percent_pos,
                                                        "playback_time": current_state.playback_time,
                                                        "duration": current_state.duration,
                                                        "filename": current_state.filename,
                                                        "playlist_pos": current_state.playlist_pos,
                                                    }));
                                                        // Always emit progress on pause so position is saved
                                                        let _ = app_handle.emit("player://progress", serde_json::json!({
                                                        "percent_pos": current_state.percent_pos,
                                                        "playback_time": current_state.playback_time,
                                                        "duration": current_state.duration,
                                                        "filename": current_state.filename,
                                                        "playlist_pos": current_state.playlist_pos,
                                                    }));
                                                        last_progress_emit =
                                                            std::time::Instant::now();
                                                    } else if !is_paused && was_paused {
                                                        info!("[MPV IPC] Play detected");
                                                        let _ = app_handle.emit("player://play", serde_json::json!({
                                                        "percent_pos": current_state.percent_pos,
                                                        "playback_time": current_state.playback_time,
                                                        "duration": current_state.duration,
                                                        "filename": current_state.filename,
                                                        "playlist_pos": current_state.playlist_pos,
                                                    }));
                                                    }
                                                    current_state.paused = is_paused;
                                                    was_paused = is_paused;
                                                }
                                            }
                                        }
                                        2 if name == "percent-pos" => {
                                            if let Some(data_val) = data {
                                                if let Some(pos) = data_val.as_f64() {
                                                    current_state.update_progress(pos);

                                                    // Throttle progress events to every 2 seconds
                                                    if last_progress_emit.elapsed()
                                                        >= progress_interval
                                                    {
                                                        let _ = app_handle.emit("player://progress", serde_json::json!({
                                                        "percent_pos": pos,
                                                        "playback_time": current_state.playback_time,
                                                        "duration": current_state.duration,
                                                        "filename": current_state.filename,
                                                        "playlist_pos": current_state.playlist_pos,
                                                    }));
                                                        last_progress_emit =
                                                            std::time::Instant::now();
                                                    }
                                                }
                                            }
                                        }
                                        3 if name == "playback-time" => {
                                            if let Some(data_val) = data {
                                                if let Some(time) = data_val.as_f64() {
                                                    current_state.update_playback_time(time);
                                                    if last_progress_emit.elapsed()
                                                        >= progress_interval
                                                    {
                                                        let _ = app_handle.emit("player://progress", serde_json::json!({
                                                        "percent_pos": current_state.percent_pos,
                                                        "playback_time": current_state.playback_time,
                                                        "duration": current_state.duration,
                                                        "filename": current_state.filename,
                                                        "playlist_pos": current_state.playlist_pos,
                                                    }));
                                                        last_progress_emit =
                                                            std::time::Instant::now();
                                                    }
                                                }
                                            }
                                        }
                                        4 if name == "duration" => {
                                            if let Some(data_val) = data {
                                                if let Some(dur) = data_val.as_f64() {
                                                    current_state.update_duration(dur);
                                                }
                                            }
                                        }
                                        5 if name == "filename" => {
                                            if let Some(data_val) = data {
                                                let previous_filename =
                                                    current_state.filename.clone();
                                                if let Some(n) = data_val.as_str() {
                                                    current_state.update_filename(n.to_string());
                                                } else if let Some(n) = data_val.as_i64() {
                                                    current_state.update_filename(n.to_string());
                                                }
                                                playlist_identity_dirty |=
                                                    current_state.filename != previous_filename;
                                            }
                                        }
                                        6 if name == "playlist-pos" => {
                                            if let Some(data_val) = data {
                                                if let Some(pos) = data_val.as_i64() {
                                                    if pos != last_playlist_pos {
                                                        current_state.update_playlist_pos(pos);
                                                        playlist_identity_dirty = true;
                                                    }
                                                }
                                            }
                                        }
                                        7 if name == "aid" => {
                                            let track_id = data.as_ref().and_then(|value| {
                                                value.as_i64().or_else(|| {
                                                    value
                                                        .as_str()
                                                        .and_then(|text| text.parse::<i64>().ok())
                                                })
                                            });
                                            if !audio_track_initialized
                                                || track_id != last_audio_track_id
                                            {
                                                audio_track_initialized = true;
                                                last_audio_track_id = track_id;
                                                let _ = app_handle.emit(
                                                    "player://audio-track-changed",
                                                    serde_json::json!({ "track_id": track_id }),
                                                );
                                            }
                                        }
                                        _ => {}
                                    }
                                }
                                "end-file" => {
                                    let reason = resp.reason.as_deref().unwrap_or("");
                                    if reason != "eof" {
                                        debug!("[MPV IPC] File ended: {}", reason);
                                        continue;
                                    }
                                    if !ended_near_end(&current_state) {
                                        warn!(
                                            "[MPV IPC] Stream ended early at {}%; not treating it as the end",
                                            current_state.percent_pos
                                        );
                                        continue;
                                    }
                                    info!(
                                        "[MPV IPC] EOF reached at {}%",
                                        current_state.percent_pos
                                    );
                                    current_state.mark_end_observed();
                                    let _ =
                                        emit_eof_once(&app_handle, &mut current_state, "end-file");
                                    let _ = app_handle.emit(
                                        "player://stop",
                                        serde_json::json!({
                                            "percent_pos": current_state.percent_pos,
                                            "playback_time": current_state.playback_time,
                                            "duration": current_state.duration,
                                            "filename": current_state.filename,
                                            "playlist_pos": current_state.playlist_pos,
                                        }),
                                    );
                                }
                                "seek" => {
                                    info!("[MPV IPC] Seek detected");
                                    current_state.mark_seek_started();
                                    refresh_playback_position(pipe, &mut current_state);
                                    let _ = app_handle.emit(
                                        "player://seek",
                                        serde_json::json!({
                                            "percent_pos": current_state.percent_pos,
                                            "playback_time": current_state.playback_time,
                                            "duration": current_state.duration,
                                            "filename": current_state.filename,
                                            "playlist_pos": current_state.playlist_pos,
                                        }),
                                    );
                                }
                                "playback-restart" => {
                                    info!("[MPV IPC] Playback restart after seek/load");
                                    current_state.mark_playback_restart();
                                    current_state.paused = false;
                                    was_paused = false;
                                    refresh_playback_position(pipe, &mut current_state);
                                    let _ = app_handle.emit(
                                        "player://progress",
                                        serde_json::json!({
                                            "percent_pos": current_state.percent_pos,
                                            "playback_time": current_state.playback_time,
                                            "duration": current_state.duration,
                                            "filename": current_state.filename,
                                            "playlist_pos": current_state.playlist_pos,
                                        }),
                                    );
                                    last_progress_emit = std::time::Instant::now();
                                }
                                "idle" => {
                                    if current_state.seek_guard_active()
                                        && !current_state.eof_emitted
                                    {
                                        debug!("[MPV IPC] Ignoring idle during seek grace");
                                        continue;
                                    }
                                    info!("[MPV IPC] Idle state");
                                    let _ = app_handle.emit(
                                        "player://stop",
                                        serde_json::json!({
                                            "percent_pos": current_state.percent_pos,
                                            "playback_time": current_state.playback_time,
                                            "duration": current_state.duration,
                                            "filename": current_state.filename,
                                            "playlist_pos": current_state.playlist_pos,
                                        }),
                                    );
                                }
                                "shutdown" => {
                                    // MPV is closing (user quit, Streamee stopped it, or the
                                    // playlist ended) and closes this pipe right after.
                                    info!("[MPV IPC] Player announced shutdown");
                                    shutdown_announced = true;
                                    emit_session_end(&app_handle, &mut current_state, "shutdown");
                                }
                                _ => {}
                            }
                        }
                    }
                    if shutdown_announced {
                        pipe_disconnected = true;
                        ENDED_MPV_PID.store(mpv_pid, Ordering::SeqCst);
                        unsafe {
                            let _ = CloseHandle(pipe);
                        }
                        break;
                    }
                } else {
                    // Detect the end from the pipe and the process rather than a probe
                    // command, which a busy player can miss and which consumes events.
                    if last_pipe_health_check.elapsed() >= pipe_health_check_interval {
                        last_pipe_health_check = std::time::Instant::now();
                        if pipe_connection_lost(pipe, mpv_pid) {
                            pipe_disconnected = true;
                            emit_session_end(&app_handle, &mut current_state, "pipe-disconnect");
                            unsafe {
                                let _ = CloseHandle(pipe);
                            }
                            break;
                        }
                    }
                    std::thread::sleep(Duration::from_millis(100));
                }

                if playlist_identity_dirty {
                    if let Some(identity) = read_current_playlist_identity() {
                        let identity_changed = identity.playlist_pos != last_playlist_pos
                            || identity.filename != last_playlist_filename
                            || identity.path != last_playlist_path;

                        if identity_changed {
                            if identity.playlist_pos != last_playlist_pos {
                                current_state.reset_for_playlist_item(identity.playlist_pos);
                            }
                            current_state.update_playlist_pos(identity.playlist_pos);
                            current_state.update_filename(identity.filename.clone());

                            info!(
                                "[MPV IPC] Playlist identity changed: pos {} -> {}, filename={:?}, media_title={:?}",
                                last_playlist_pos,
                                identity.playlist_pos,
                                identity.filename,
                                identity.media_title
                            );
                            let _ = app_handle.emit(
                                "player://playlist_changed",
                                serde_json::json!({
                                    "playlist_pos": identity.playlist_pos,
                                    "filename": identity.filename,
                                    "path": identity.path,
                                    "media_title": identity.media_title,
                                }),
                            );

                            last_playlist_pos = identity.playlist_pos;
                            last_playlist_filename = identity.filename;
                            last_playlist_path = identity.path;
                        }
                        playlist_identity_dirty = false;
                    }
                }
            }

            unsafe {
                let _ = CloseHandle(pipe);
            }
            if pipe_disconnected {
                crate::restore_auto_enabled_hdr_after_mpv_exit(&app_handle);
            }
            if main_window_always_on_top == Some(true) {
                set_main_window_always_on_top(&app_handle, false);
            }
            let _ =
                WATCHED_MPV_PID.compare_exchange(mpv_pid, 0, Ordering::SeqCst, Ordering::SeqCst);
            let _ =
                SPAWNED_MPV_PID.compare_exchange(mpv_pid, 0, Ordering::SeqCst, Ordering::SeqCst);
            let _ =
                EXPECTED_RIFE_PID.compare_exchange(mpv_pid, 0, Ordering::SeqCst, Ordering::SeqCst);
            if EXPECTED_RIFE_PID.load(Ordering::SeqCst) == 0 {
                EXPECTED_RIFE_MULTIPLIER.store(0, Ordering::SeqCst);
            }
            clear_rife_playback_status(mpv_pid);
            for kind in ["status", "control", "failed"] {
                let _ = std::fs::remove_file(rife_state_path(mpv_pid, kind));
            }
            let _ =
                std::fs::remove_file(rife_state_path(mpv_pid, "status").with_extension("json.tmp"));
            clear_optiflow_expectation(mpv_pid);
            clear_pending_smart_next_request_for_pid(mpv_pid, "MPV session ended");
            std::thread::sleep(Duration::from_millis(500));
        }

        info!("MPV IPC watcher stopped");
        WATCHER_RUNNING.store(false, Ordering::SeqCst);
    });
}

#[cfg(target_os = "windows")]
pub async fn wait_for_player_pipe_release(pid: u32, timeout: Duration) -> Result<(), String> {
    let started = std::time::Instant::now();
    while WATCHED_MPV_PID.load(Ordering::SeqCst) == pid {
        if started.elapsed() >= timeout {
            return Err(format!(
                "Timed out waiting for MPV process {pid} IPC session to close"
            ));
        }
        tokio::time::sleep(Duration::from_millis(50)).await;
    }
    Ok(())
}

#[cfg(target_os = "windows")]
pub fn stop_player_watcher() {
    info!("Stopping MPV IPC watcher");
    WATCHER_RUNNING.store(false, Ordering::SeqCst);
    if let Ok(mut pending) = SMART_NEXT_PENDING_REQUEST.lock() {
        *pending = None;
    }
}

#[cfg(test)]
mod smart_next_tests {
    use super::{
        cached_tail_seconds, cached_window_end_seconds, mpv_start_option,
        next_smart_next_request_id, parse_smart_episode_target, rife_sustaining,
        should_request_smart_next, SmartEpisodeDirection, SmartEpisodeTarget,
        SmartNextPendingRequest,
    };

    #[test]
    fn rife_startup_failure_is_read_only_for_its_own_player() {
        let report = br#"{"pid":123,"failedAt":1000.5,"error":"operator (): enqueue error"}"#;
        let failure = super::parse_rife_startup_failure(report, 123).expect("failure report");
        assert_eq!(failure.error, "operator (): enqueue error");
        assert_eq!(failure.failed_at, 1000.5);
        assert!(super::parse_rife_startup_failure(report, 456).is_none());
        assert!(super::parse_rife_startup_failure(b"{", 123).is_none());
    }

    #[test]
    fn rife_failure_of_the_previous_file_does_not_count_for_the_next_file() {
        let second = std::time::Duration::from_secs(1);
        assert!(super::rife_failure_is_current(10.0, None, second));
        assert!(!super::rife_failure_is_current(10.0, Some(10.0), second));
        assert!(super::rife_failure_is_current(11.0, Some(10.0), second));
        // The filter did not start again: the old failure still applies.
        assert!(super::rife_failure_is_current(
            10.0,
            Some(10.0),
            super::RIFE_HEALTH_FAILURE_DEADLINE
        ));
    }

    #[test]
    fn rife_restart_backs_off_and_then_stops() {
        assert_eq!(
            super::rife_restart_delay(0),
            Some(std::time::Duration::from_secs(3))
        );
        assert!(super::rife_restart_delay(1) > super::rife_restart_delay(0));
        assert!(super::rife_restart_delay(2) > super::rife_restart_delay(1));
        assert_eq!(
            super::rife_restart_delay(super::RIFE_RESTART_DELAYS.len()),
            None
        );
    }

    #[test]
    fn rife_health_reports_fallback_instead_of_nominal_output_rate() {
        let mut telemetry = super::RifeTelemetry {
            pid: 123,
            updated_at: 1000.0,
            mode: "fallback".to_string(),
            speed: 0.5,
            source_fps: 12.0,
            generated_fps: 0.0,
            generated_frames: 100,
            fallback_frames: 200,
            fallback_reason: None,
        };
        assert!(super::valid_rife_telemetry(&telemetry, 123, 1001.0));
        assert!(!super::valid_rife_telemetry(&telemetry, 456, 1001.0));
        assert!(!super::valid_rife_telemetry(&telemetry, 123, 1004.0));
        assert_eq!(
            super::rife_health_details(Some(&telemetry), false).0,
            "fallback"
        );
        telemetry.fallback_reason = Some("color-metadata".to_string());
        assert_eq!(
            super::rife_health_details(Some(&telemetry), false).1,
            "color-metadata"
        );
        telemetry.fallback_reason = None;
        telemetry.mode = "interpolating".to_string();
        telemetry.generated_fps = 12.0;
        assert_eq!(
            super::rife_health_details(Some(&telemetry), false).0,
            "active"
        );
        assert_eq!(
            super::rife_health_details(Some(&telemetry), true).0,
            "pending"
        );
        assert_eq!(super::rife_health_details(None, false).0, "pending");
        telemetry.mode = "trial".to_string();
        assert_eq!(
            super::rife_health_details(Some(&telemetry), false).0,
            "pending"
        );
        telemetry.generated_fps = f64::NAN;
        assert!(!super::valid_rife_telemetry(&telemetry, 123, 1001.0));
    }

    #[test]
    fn pending_request_belongs_only_to_its_mpv_session() {
        let request = SmartNextPendingRequest {
            request_id: 10_000,
            mpv_pid: 200,
            direction: SmartEpisodeDirection::Previous,
            target: None,
        };

        assert!(request.belongs_to(200));
        assert!(!request.belongs_to(100));
        assert!(!SmartNextPendingRequest {
            request_id: 10_000,
            mpv_pid: 0,
            direction: SmartEpisodeDirection::Next,
            target: None,
        }
        .belongs_to(0));
    }

    #[test]
    fn pending_previous_request_serializes_for_the_renderer_contract() {
        let request = SmartNextPendingRequest {
            request_id: 10_001,
            mpv_pid: 200,
            direction: SmartEpisodeDirection::Previous,
            target: None,
        };

        assert_eq!(
            serde_json::to_value(request).unwrap(),
            serde_json::json!({
                "request_id": 10_001,
                "mpv_pid": 200,
                "direction": "previous",
            }),
        );
    }

    #[test]
    fn episode_menu_targets_parse_season_and_episode() {
        assert_eq!(
            parse_smart_episode_target("2:7"),
            Some(SmartEpisodeTarget {
                season: 2,
                episode: 7
            })
        );
        assert_eq!(
            parse_smart_episode_target(" 0 : 3 "),
            Some(SmartEpisodeTarget {
                season: 0,
                episode: 3
            })
        );
        assert_eq!(parse_smart_episode_target(""), None);
        assert_eq!(parse_smart_episode_target("2"), None);
        assert_eq!(parse_smart_episode_target("a:b"), None);
        assert_eq!(parse_smart_episode_target("-1:3"), None);
    }

    #[test]
    fn remote_next_uses_smart_next_only_at_the_playlist_end() {
        assert!(should_request_smart_next(1, 0, "no", true));
        assert!(should_request_smart_next(3, 2, "no", true));
        assert!(!should_request_smart_next(3, 1, "no", true));
        assert!(!should_request_smart_next(1, 0, "inf", true));
        assert!(!should_request_smart_next(1, 0, "no", false));
    }

    #[test]
    fn remote_smart_next_request_ids_are_monotonic() {
        assert_eq!(next_smart_next_request_id(50, 1_000), 1_000);
        assert_eq!(next_smart_next_request_id(1_000, 900), 1_001);
        assert_eq!(next_smart_next_request_id(i64::MAX, 900), i64::MAX);
    }

    #[test]
    fn mpv_start_option_uses_a_bounded_percent_value() {
        assert_eq!(mpv_start_option(Some(50.25)), Some("50.25%".to_string()));
        assert_eq!(mpv_start_option(Some(150.0)), Some("100%".to_string()));
        assert_eq!(mpv_start_option(Some(0.0)), None);
        assert_eq!(mpv_start_option(Some(f64::NAN)), None);
    }

    #[test]
    fn rife_sustaining_allows_small_frame_rate_jitter() {
        assert_eq!(rife_sustaining(Some(24.0), Some(46.0), 2), Some(true));
        assert_eq!(rife_sustaining(Some(24.0), Some(45.0), 2), Some(false));
        assert_eq!(rife_sustaining(Some(24.0), None, 2), None);
        assert_eq!(rife_sustaining(Some(0.0), Some(60.0), 2), None);
    }

    #[test]
    fn cached_opening_accepts_small_timestamp_offset_and_rejects_resume() {
        let state = serde_json::json!({
            "bof-cached": true,
            "seekable-ranges": [
                { "start": 120.0, "end": 301.0 },
                { "start": 0.0, "end": 120.25 },
                { "start": 500.0, "end": 600.0 }
            ]
        });
        assert!((cached_window_end_seconds(&state, 0.0) - 301.0).abs() < f64::EPSILON);

        let mkv_start_offset_state = serde_json::json!({
            "bof-cached": false,
            "seekable-ranges": [{ "start": 1.001, "end": 646.020 }]
        });
        assert!((cached_window_end_seconds(&mkv_start_offset_state, 0.0) - 645.019).abs() < 0.001);

        let resumed_state = serde_json::json!({
            "bof-cached": false,
            "seekable-ranges": [{ "start": 1_800.0, "end": 2_200.0 }]
        });
        assert_eq!(cached_window_end_seconds(&resumed_state, 0.0), 0.0);
    }

    #[test]
    fn cached_window_accepts_part_two_coverage_without_timestamp_zero() {
        let ready = serde_json::json!({
            "bof-cached": false,
            "seekable-ranges": [
                { "start": 30.0, "end": 500.0 },
                { "start": 500.25, "end": 839.0 }
            ]
        });
        assert_eq!(cached_window_end_seconds(&ready, 360.0), 839.0);

        let missing_start = serde_json::json!({
            "bof-cached": false,
            "seekable-ranges": [{ "start": 361.0, "end": 839.0 }]
        });
        assert_eq!(cached_window_end_seconds(&missing_start, 360.0), 0.0);
    }

    #[test]
    fn cached_tail_requires_eof_or_a_range_reaching_duration() {
        let ready = serde_json::json!({
            "eof-cached": true,
            "seekable-ranges": [
                { "start": 2_700.0, "end": 3_000.0 },
                { "start": 2_400.0, "end": 2_700.25 }
            ]
        });
        assert!((cached_tail_seconds(&ready, 3_000.0) - 600.0).abs() < f64::EPSILON);

        let incomplete = serde_json::json!({
            "eof-cached": false,
            "seekable-ranges": [{ "start": 2_400.0, "end": 2_900.0 }]
        });
        assert_eq!(cached_tail_seconds(&incomplete, 3_000.0), 0.0);

        let duration_reached = serde_json::json!({
            "eof-cached": false,
            "seekable-ranges": [{ "start": 2_760.0, "end": 3_000.0 }]
        });
        assert!((cached_tail_seconds(&duration_reached, 3_000.0) - 240.0).abs() < f64::EPSILON);
    }
}

#[tauri::command]
pub async fn start_player_observing(app_handle: AppHandle) -> Result<String, String> {
    info!("DEBUG: start_player_observing called");
    // Only start if not already running - avoid duplicate watchers
    if WATCHER_RUNNING.load(Ordering::SeqCst) {
        info!("DEBUG: Player watcher already running, skipping start");
        return Ok("Player already observing".to_string());
    }

    stop_player_watcher();
    // Small delay to let old thread finish
    std::thread::sleep(Duration::from_millis(100));
    MPV_IPC_RUNNING.store(false, Ordering::SeqCst);

    info!("DEBUG: Starting player watcher");
    start_player_watcher(app_handle);
    MPV_IPC_RUNNING.store(true, Ordering::SeqCst);
    info!("DEBUG: Player observing started successfully");
    Ok("Player observing started".to_string())
}

#[tauri::command]
pub async fn stop_player_observing() -> Result<String, String> {
    info!("DEBUG: stop_player_observing called");
    stop_player_watcher();
    MPV_IPC_RUNNING.store(false, Ordering::SeqCst);
    Ok("Player observing stopped".to_string())
}

#[tauri::command]
pub async fn get_player_info() -> Result<serde_json::Value, String> {
    #[cfg(target_os = "windows")]
    {
        let pipe = match connect_to_mpv_pipe() {
            Some(p) => p,
            None => return Err("MPV not connected".to_string()),
        };

        let mut player_info = serde_json::json!({
            "connected": true,
            "mpv_pid": null,
            "fullscreen": null,
            "paused": null,
            "percent_pos": null,
            "playback_time": null,
            "duration": null,
            "filename": null,
            "playlist_pos": null,
        });

        let cmd = MpvCommand {
            command: vec![serde_json::json!("get_property"), serde_json::json!("pid")],
            request_id: None,
        };
        if let Some(resp) = send_command(pipe, &cmd) {
            if let Some(data) = resp.data {
                player_info["mpv_pid"] = data;
            }
        }

        let cmd = MpvCommand {
            command: vec![
                serde_json::json!("get_property"),
                serde_json::json!("fullscreen"),
            ],
            request_id: None,
        };
        if let Some(resp) = send_command(pipe, &cmd) {
            if let Some(data) = resp.data {
                player_info["fullscreen"] = data;
            }
        }

        let cmd = MpvCommand {
            command: vec![
                serde_json::json!("get_property"),
                serde_json::json!("pause"),
            ],
            request_id: None,
        };
        if let Some(resp) = send_command(pipe, &cmd) {
            if let Some(data) = resp.data {
                player_info["paused"] = data;
            }
        }

        let cmd = MpvCommand {
            command: vec![
                serde_json::json!("get_property"),
                serde_json::json!("percent-pos"),
            ],
            request_id: None,
        };
        if let Some(resp) = send_command(pipe, &cmd) {
            if let Some(data) = resp.data {
                player_info["percent_pos"] = data;
            }
        }

        let cmd = MpvCommand {
            command: vec![
                serde_json::json!("get_property"),
                serde_json::json!("playback-time"),
            ],
            request_id: None,
        };
        if let Some(resp) = send_command(pipe, &cmd) {
            if let Some(data) = resp.data {
                player_info["playback_time"] = data;
            }
        }

        let cmd = MpvCommand {
            command: vec![
                serde_json::json!("get_property"),
                serde_json::json!("duration"),
            ],
            request_id: None,
        };
        if let Some(resp) = send_command(pipe, &cmd) {
            if let Some(data) = resp.data {
                player_info["duration"] = data;
            }
        }

        let cmd = MpvCommand {
            command: vec![
                serde_json::json!("get_property"),
                serde_json::json!("filename"),
            ],
            request_id: None,
        };
        if let Some(resp) = send_command(pipe, &cmd) {
            if let Some(data) = resp.data {
                player_info["filename"] = data;
            }
        }

        let cmd = MpvCommand {
            command: vec![
                serde_json::json!("get_property"),
                serde_json::json!("playlist-pos"),
            ],
            request_id: None,
        };
        if let Some(resp) = send_command(pipe, &cmd) {
            if let Some(data) = resp.data {
                player_info["playlist_pos"] = data;
            }
        }

        unsafe {
            let _ = CloseHandle(pipe);
        }

        Ok(player_info)
    }

    #[cfg(not(target_os = "windows"))]
    {
        Err("Not implemented for this platform".to_string())
    }
}

#[cfg(not(target_os = "windows"))]
pub fn start_player_watcher(_app_handle: AppHandle) {}

#[cfg(not(target_os = "windows"))]
pub fn stop_player_watcher() {}

#[cfg(target_os = "windows")]
pub fn stop_player_session() -> Result<(), String> {
    let pipe = connect_to_mpv_pipe().ok_or_else(|| "MPV not connected".to_string())?;
    let quit_cmd = MpvCommand {
        command: vec![serde_json::json!("quit")],
        request_id: None,
    };

    let result = send_command(pipe, &quit_cmd);
    unsafe {
        let _ = CloseHandle(pipe);
    }

    match result {
        Some(resp) if resp.error.as_deref().unwrap_or("success") == "success" => Ok(()),
        Some(resp) => Err(resp
            .error
            .unwrap_or_else(|| "Failed to stop player".to_string())),
        None => Err("No response from MPV".to_string()),
    }
}

#[cfg(not(target_os = "windows"))]
pub fn stop_player_session() -> Result<(), String> {
    Err("Not implemented for this platform".to_string())
}

#[cfg(not(target_os = "windows"))]
#[tauri::command]
pub async fn start_player_observing(_app_handle: AppHandle) -> Result<String, String> {
    Err("Not implemented for this platform".to_string())
}

#[tauri::command]
pub async fn playlist_add(url: String, title: Option<String>) -> Result<(), String> {
    #[cfg(target_os = "windows")]
    {
        let pipe = match connect_to_mpv_pipe() {
            Some(p) => p,
            None => return Err("MPV not connected".to_string()),
        };
        let mut command = vec![
            serde_json::json!("loadfile"),
            serde_json::json!(url),
            serde_json::json!("append"),
        ];
        if let Some(title) = title.filter(|title| !title.trim().is_empty()) {
            command.push(serde_json::json!(-1));
            command.push(serde_json::json!({
                "force-media-title": title,
            }));
        }
        let cmd = MpvCommand {
            command,
            request_id: None,
        };
        let result = send_command(pipe, &cmd);
        unsafe {
            let _ = CloseHandle(pipe);
        }
        confirmed_unit_command(result, "playlist append")
    }
    #[cfg(not(target_os = "windows"))]
    {
        Err("Not implemented for this platform".to_string())
    }
}

fn mpv_start_option(start_position: Option<f64>) -> Option<String> {
    start_position
        .filter(|position| position.is_finite() && *position > 0.0)
        .map(|position| format!("{}%", position.clamp(0.0, 100.0)))
}

pub fn load_file_replace_with_title(
    url: &str,
    title: Option<&str>,
    start_position: Option<f64>,
) -> Result<(), String> {
    #[cfg(target_os = "windows")]
    {
        let pipe = connect_to_mpv_pipe().ok_or_else(|| "MPV not connected".to_string())?;
        let mut command = vec![
            serde_json::json!("loadfile"),
            serde_json::json!(url),
            serde_json::json!("replace"),
        ];
        let mut options = serde_json::Map::new();
        if let Some(title) = title.filter(|title| !title.trim().is_empty()) {
            options.insert("force-media-title".to_string(), serde_json::json!(title));
        }
        if let Some(start) = mpv_start_option(start_position) {
            info!("[MPV IPC] Loading file with atomic resume start {start}");
            options.insert("start".to_string(), serde_json::json!(start));
        }
        if !options.is_empty() {
            command.push(serde_json::json!(-1));
            command.push(serde_json::Value::Object(options));
        }
        let cmd = MpvCommand {
            command,
            request_id: None,
        };
        let result = send_command(pipe, &cmd);
        unsafe {
            let _ = CloseHandle(pipe);
        }

        match result.and_then(|response| response.error) {
            Some(error) if error == "success" => Ok(()),
            Some(error) => Err(format!("MPV loadfile failed: {}", error)),
            None => Err("MPV did not confirm loadfile".to_string()),
        }
    }
    #[cfg(not(target_os = "windows"))]
    {
        let _ = url;
        let _ = title;
        Err("Not implemented for this platform".to_string())
    }
}

#[tauri::command]
pub async fn playlist_next() -> Result<(), String> {
    #[cfg(target_os = "windows")]
    {
        let pipe = match connect_to_mpv_pipe() {
            Some(p) => p,
            None => return Err("MPV not connected".to_string()),
        };
        let cmd = MpvCommand {
            command: vec![serde_json::json!("playlist_next")],
            request_id: None,
        };
        let result = send_command(pipe, &cmd);
        unsafe {
            let _ = CloseHandle(pipe);
        }
        confirmed_unit_command(result, "playlist next")
    }
    #[cfg(not(target_os = "windows"))]
    {
        Err("Not implemented for this platform".to_string())
    }
}

#[tauri::command]
pub async fn playlist_prev() -> Result<(), String> {
    #[cfg(target_os = "windows")]
    {
        let pipe = match connect_to_mpv_pipe() {
            Some(p) => p,
            None => return Err("MPV not connected".to_string()),
        };
        let cmd = MpvCommand {
            command: vec![serde_json::json!("playlist_prev")],
            request_id: None,
        };
        let result = send_command(pipe, &cmd);
        unsafe {
            let _ = CloseHandle(pipe);
        }
        confirmed_unit_command(result, "playlist previous")
    }
    #[cfg(not(target_os = "windows"))]
    {
        Err("Not implemented for this platform".to_string())
    }
}

#[tauri::command]
pub async fn get_playlist_info() -> Result<serde_json::Value, String> {
    #[cfg(target_os = "windows")]
    {
        let pipe = match connect_to_mpv_pipe() {
            Some(p) => p,
            None => return Err("MPV not connected".to_string()),
        };
        let cmd = MpvCommand {
            command: vec![
                serde_json::json!("get_property"),
                serde_json::json!("playlist"),
            ],
            request_id: None,
        };
        let result = send_command(pipe, &cmd);
        unsafe {
            let _ = CloseHandle(pipe);
        }
        match result {
            Some(response) if response.error.as_deref() == Some("success") => {
                Ok(response.data.unwrap_or(serde_json::json!([])))
            }
            Some(response) => Err(format!(
                "MPV playlist query failed: {}",
                response
                    .error
                    .unwrap_or_else(|| "unknown error".to_string())
            )),
            None => Err("MPV did not confirm playlist query".to_string()),
        }
    }
    #[cfg(not(target_os = "windows"))]
    {
        Err("Not implemented for this platform".to_string())
    }
}

#[cfg(not(target_os = "windows"))]
#[tauri::command]
pub async fn stop_player_observing() -> Result<String, String> {
    Err("Not implemented for this platform".to_string())
}

#[cfg(not(target_os = "windows"))]
#[tauri::command]
pub async fn get_player_info() -> Result<serde_json::Value, String> {
    Err("Not implemented for this platform".to_string())
}

#[cfg(all(test, target_os = "windows"))]
mod session_end_tests {
    use super::*;
    use windows::core::PCWSTR;
    use windows::Win32::Storage::FileSystem::PIPE_ACCESS_DUPLEX;
    use windows::Win32::System::Pipes::{ConnectNamedPipe, CreateNamedPipeW, PIPE_TYPE_BYTE};

    #[test]
    fn a_close_right_after_a_seek_is_still_reported() {
        let mut state = PlaybackSessionState::new();
        state.duration = 3600.0;
        state.playback_time = 600.0;
        state.percent_pos = 16.0;
        state.mark_seek_started();
        assert_eq!(classify_disconnect(&state), "closed");
        state.mark_end_observed();
        assert_eq!(classify_disconnect(&state), "eof");
    }

    #[test]
    fn an_early_stream_end_is_not_the_natural_end() {
        let mut state = PlaybackSessionState::new();
        state.duration = 3600.0;
        state.playback_time = 1440.0;
        state.percent_pos = 40.0;
        assert!(!ended_near_end(&state));
        state.percent_pos = 96.0;
        assert!(ended_near_end(&state));
        state.percent_pos = 0.0;
        state.playback_time = 3550.0;
        assert!(ended_near_end(&state));

        state.duration = 100.0;
        state.playback_time = 90.0;
        assert!(!ended_near_end(&state));
    }

    /// Serves one command on a private pipe, answering with `reply(request_id)`.
    fn serve_once(reply: fn(i64) -> Option<String>) -> (String, std::thread::JoinHandle<()>) {
        let name = format!(r"\\.\pipe\streamee-ipc-test-{}", uuid::Uuid::new_v4());
        let wide: Vec<u16> = name.encode_utf16().chain(Some(0)).collect();
        let server = unsafe {
            CreateNamedPipeW(
                PCWSTR(wide.as_ptr()),
                PIPE_ACCESS_DUPLEX,
                PIPE_TYPE_BYTE,
                1,
                4096,
                4096,
                0,
                None,
            )
        };
        assert!(
            !server.is_invalid(),
            "{name}: {}",
            windows::core::Error::from_win32()
        );
        let raw = server.0 as usize;
        let thread = std::thread::spawn(move || {
            let server = HANDLE(raw as *mut std::ffi::c_void);
            unsafe {
                let _ = ConnectNamedPipe(server, None);
                let mut buffer = [0u8; 1024];
                let mut read = 0u32;
                ReadFile(server, Some(&mut buffer), Some(&mut read), None).unwrap();
                let command: serde_json::Value =
                    serde_json::from_slice(&buffer[..read as usize]).unwrap();
                let request_id = command["request_id"].as_i64().unwrap();
                if let Some(text) = reply(request_id) {
                    let mut written = 0u32;
                    WriteFile(server, Some(text.as_bytes()), Some(&mut written), None).unwrap();
                }
                std::thread::sleep(Duration::from_millis(2_500));
                let _ = CloseHandle(server);
            }
        });
        (name, thread)
    }

    fn connect(name: &str) -> HANDLE {
        let wide: Vec<u16> = name.encode_utf16().chain(Some(0)).collect();
        unsafe {
            CreateFileW(
                PCWSTR(wide.as_ptr()),
                0xC0000000u32,
                FILE_SHARE_MODE(0),
                None,
                OPEN_EXISTING,
                FILE_FLAGS_AND_ATTRIBUTES(0),
                None,
            )
        }
        .unwrap()
    }

    fn get_pause() -> MpvCommand {
        MpvCommand {
            command: vec![
                serde_json::json!("get_property"),
                serde_json::json!("pause"),
            ],
            request_id: None,
        }
    }

    #[test]
    fn a_reply_is_matched_to_its_own_request() {
        let (name, server) = serve_once(|id| {
            Some(format!(
                "{{\"request_id\":{},\"error\":\"success\",\"data\":\"stale\"}}\n\
                 {{\"event\":\"seek\"}}\n\
                 {{\"request_id\":{id},\"error\":\"success\",\"data\":\"fresh\"}}\n",
                id - 1
            ))
        });
        let pipe = connect(&name);
        let reply = send_command(pipe, &get_pause()).expect("reply");
        assert_eq!(reply.data, Some(serde_json::json!("fresh")));
        unsafe {
            let _ = CloseHandle(pipe);
        }
        server.join().unwrap();
    }

    /// A player with one RIFE filter. It runs every command, but gives no reply
    /// to the toggles whose number is in `silent`.
    fn serve_filter(
        enabled: bool,
        silent: &'static [usize],
        ignore_toggles: bool,
    ) -> (String, std::thread::JoinHandle<(bool, usize)>) {
        let name = format!(r"\\.\pipe\streamee-ipc-test-{}", uuid::Uuid::new_v4());
        let wide: Vec<u16> = name.encode_utf16().chain(Some(0)).collect();
        let server = unsafe {
            CreateNamedPipeW(
                PCWSTR(wide.as_ptr()),
                PIPE_ACCESS_DUPLEX,
                PIPE_TYPE_BYTE,
                1,
                4096,
                4096,
                0,
                None,
            )
        };
        assert!(!server.is_invalid());
        let raw = server.0 as usize;
        let thread = std::thread::spawn(move || {
            let server = HANDLE(raw as *mut std::ffi::c_void);
            let (mut enabled, mut toggles) = (enabled, 0usize);
            unsafe {
                let _ = ConnectNamedPipe(server, None);
                let mut buffer = [0u8; 1024];
                let mut read = 0u32;
                while ReadFile(server, Some(&mut buffer), Some(&mut read), None).is_ok() && read > 0
                {
                    let command: serde_json::Value =
                        serde_json::from_slice(&buffer[..read as usize]).unwrap();
                    if command["command"][0] == "vf" {
                        toggles += 1;
                        enabled ^= !ignore_toggles;
                        if silent.contains(&toggles) {
                            continue;
                        }
                    }
                    let reply = serde_json::json!({
                        "request_id": command["request_id"],
                        "error": "success",
                        "data": [{"label": "streamee-rife", "enabled": enabled}],
                    });
                    let mut written = 0u32;
                    let _ = WriteFile(
                        server,
                        Some(format!("{reply}\n").as_bytes()),
                        Some(&mut written),
                        None,
                    );
                }
                let _ = CloseHandle(server);
            }
            (enabled, toggles)
        });
        (name, thread)
    }

    #[test]
    fn a_rife_restart_never_leaves_the_filter_off_after_a_late_reply() {
        for (enabled, silent, ignore_toggles, restarted, result) in [
            (true, &[][..], false, true, (true, 2)),
            // Either reply is late, but both toggles run.
            (true, &[1][..], false, true, (true, 2)),
            (true, &[2][..], false, true, (true, 2)),
            // An earlier attempt left the filter off: enable it only.
            (false, &[][..], false, true, (true, 1)),
            // MPV refuses the toggle.
            (true, &[][..], true, false, (true, 1)),
        ] {
            let (name, server) = serve_filter(enabled, silent, ignore_toggles);
            let pipe = connect(&name);
            assert_eq!(restart_rife_filter(pipe), restarted, "silent={silent:?}");
            unsafe {
                let _ = CloseHandle(pipe);
            }
            assert_eq!(server.join().unwrap(), result, "silent={silent:?}");
        }
    }

    #[test]
    fn a_property_is_sent_again_when_a_busy_player_does_not_answer() {
        let (silent, silent_server) = serve_once(|_| None);
        let (ready, ready_server) =
            serve_once(|id| Some(format!("{{\"request_id\":{id},\"error\":\"success\"}}\n")));
        let names = std::sync::Mutex::new(vec![ready, silent]);
        let latest = AtomicU64::new(0);
        let result = set_property_until_answered(&latest, "sid", serde_json::json!(3), || {
            names.lock().unwrap().pop().map(|name| connect(&name))
        });
        assert_eq!(result, Ok(()));
        assert!(names.lock().unwrap().is_empty(), "both attempts must run");
        silent_server.join().unwrap();
        ready_server.join().unwrap();
    }

    #[test]
    fn a_refused_property_and_a_closed_player_are_not_tried_again() {
        let (refusing, server) = serve_once(|id| {
            Some(format!(
                "{{\"request_id\":{id},\"error\":\"property unavailable\"}}\n"
            ))
        });
        let calls = std::sync::atomic::AtomicUsize::new(0);
        let latest = AtomicU64::new(0);
        let result = set_property_until_answered(&latest, "sid", serde_json::json!(3), || {
            calls.fetch_add(1, Ordering::SeqCst);
            Some(connect(&refusing))
        });
        assert_eq!(result, Err("property unavailable".to_string()));
        assert_eq!(calls.load(Ordering::SeqCst), 1);
        let result = set_property_until_answered(&latest, "sid", serde_json::json!(3), || None);
        assert_eq!(result, Err("MPV not connected".to_string()));
        server.join().unwrap();
    }

    #[test]
    fn an_older_property_request_does_not_replace_a_newer_one() {
        let (silent, server) = serve_once(|_| None);
        let calls = std::sync::atomic::AtomicUsize::new(0);
        let latest = AtomicU64::new(0);
        let result = set_property_until_answered(&latest, "sid", serde_json::json!(3), || {
            calls.fetch_add(1, Ordering::SeqCst);
            // The user selects another track while the first request waits.
            latest.fetch_add(1, Ordering::SeqCst);
            Some(connect(&silent))
        });
        assert_eq!(result, Ok(()));
        assert_eq!(calls.load(Ordering::SeqCst), 1);
        server.join().unwrap();
    }

    #[test]
    fn a_player_that_never_replies_does_not_block_the_caller() {
        let (name, server) = serve_once(|_| None);
        let pipe = connect(&name);
        let started = std::time::Instant::now();
        assert!(send_command(pipe, &get_pause()).is_none());
        let waited = started.elapsed();
        assert!(waited >= COMMAND_REPLY_TIMEOUT, "{waited:?}");
        assert!(
            waited < COMMAND_REPLY_TIMEOUT + Duration::from_secs(1),
            "{waited:?}"
        );
        unsafe {
            let _ = CloseHandle(pipe);
        }
        server.join().unwrap();
    }
}
