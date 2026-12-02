//! Keeps the Windows taskbar below fullscreen MPV.
//!
//! Streamee makes MPV an owned tool window without a taskbar button, so
//! Explorer does not treat it as a fullscreen app and leaves the taskbar on
//! top. Two measures compensate:
//! - the window is explicitly marked fullscreen for the taskbar while MPV is
//!   fullscreen, and
//! - while MPV is fullscreen and the user is in Streamee, MPV is kept topmost.
//!   As soon as another app takes the foreground, MPV drops behind it.

#![cfg(target_os = "windows")]

use tracing::{debug, info, warn};
use windows::Win32::Foundation::HWND;
use windows::Win32::UI::WindowsAndMessaging::{
    GetForegroundWindow, GetWindowLongW, GetWindowThreadProcessId, IsWindow, SetWindowPos,
    GWL_EXSTYLE, HWND_NOTOPMOST, HWND_TOPMOST, SWP_NOACTIVATE, SWP_NOMOVE, SWP_NOSIZE,
    WS_EX_TOPMOST,
};

/// Whether Streamee should hold MPV above the taskbar right now.
fn wants_topmost(fullscreen: bool, mpv_ontop: bool, app_in_foreground: bool) -> bool {
    // MPV's own always-on-top setting already keeps it topmost; leave that
    // window state to MPV.
    fullscreen && !mpv_ontop && app_in_foreground
}

#[derive(Default)]
pub(crate) struct FullscreenGuard {
    hwnd: Option<isize>,
    marked_fullscreen: bool,
    holding_topmost: bool,
}

impl FullscreenGuard {
    pub(crate) fn new() -> Self {
        Self::default()
    }

    /// Applies the taskbar marker and topmost state for the current MPV
    /// fullscreen and focus state. Cheap when nothing changed.
    pub(crate) fn sync(
        &mut self,
        mpv_pid: u32,
        main_hwnd: Option<HWND>,
        fullscreen: bool,
        mpv_ontop: bool,
    ) {
        let Some(hwnd) = self.window(mpv_pid) else {
            return;
        };

        if fullscreen != self.marked_fullscreen {
            match mark_fullscreen(hwnd, fullscreen) {
                Ok(()) => info!(
                    subsystem = "mpv_window",
                    "Marked MPV window fullscreen={fullscreen} for the taskbar"
                ),
                Err(error) => warn!(
                    subsystem = "mpv_window",
                    "Could not mark MPV window fullscreen={fullscreen} for the taskbar: {error}"
                ),
            }
            self.marked_fullscreen = fullscreen;
        }

        let foreground = unsafe { GetForegroundWindow() };
        let app_in_foreground = !foreground.is_invalid()
            && (foreground == hwnd
                || Some(foreground) == main_hwnd
                || window_pid(foreground) == mpv_pid);
        let desired = wants_topmost(fullscreen, mpv_ontop, app_in_foreground);
        if mpv_ontop {
            // MPV owns its topmost state while its own on-top option is set.
            self.holding_topmost = false;
            return;
        }
        if desired == self.holding_topmost {
            return;
        }

        let insert_after = if desired {
            HWND_TOPMOST
        } else if !foreground.is_invalid() && foreground != hwnd && !is_topmost(foreground) {
            // Dropping behind the app the user switched to keeps MPV from
            // covering it; a window placed after a non-topmost window loses
            // its topmost status.
            foreground
        } else {
            HWND_NOTOPMOST
        };
        match unsafe {
            SetWindowPos(
                hwnd,
                Some(insert_after),
                0,
                0,
                0,
                0,
                SWP_NOMOVE | SWP_NOSIZE | SWP_NOACTIVATE,
            )
        } {
            Ok(()) => {
                debug!(
                    subsystem = "mpv_window",
                    "MPV fullscreen topmost={desired} (app_in_foreground={app_in_foreground})"
                );
                self.holding_topmost = desired;
            }
            Err(error) => warn!(
                subsystem = "mpv_window",
                "Could not set MPV fullscreen topmost={desired}: {error}"
            ),
        }
    }

    fn window(&mut self, mpv_pid: u32) -> Option<HWND> {
        if let Some(raw) = self.hwnd {
            let hwnd = HWND(raw as *mut core::ffi::c_void);
            if unsafe { IsWindow(Some(hwnd)) }.as_bool() && window_pid(hwnd) == mpv_pid {
                return Some(hwnd);
            }
        }
        // A new or replaced MPV window starts without Streamee's state.
        *self = Self::default();
        let hwnd = crate::find_mpv_window_by_pid(mpv_pid).ok().flatten()?;
        self.hwnd = Some(hwnd.0 as isize);
        Some(hwnd)
    }
}

fn window_pid(hwnd: HWND) -> u32 {
    let mut pid = 0u32;
    unsafe {
        GetWindowThreadProcessId(hwnd, Some(&mut pid));
    }
    pid
}

fn is_topmost(hwnd: HWND) -> bool {
    (unsafe { GetWindowLongW(hwnd, GWL_EXSTYLE) } as u32) & WS_EX_TOPMOST.0 != 0
}

fn mark_fullscreen(hwnd: HWND, fullscreen: bool) -> windows::core::Result<()> {
    use windows::Win32::System::Com::{
        CoCreateInstance, CoInitializeEx, CoUninitialize, CLSCTX_INPROC_SERVER,
        COINIT_APARTMENTTHREADED,
    };
    use windows::Win32::UI::Shell::{ITaskbarList2, TaskbarList};

    unsafe {
        let init = CoInitializeEx(None, COINIT_APARTMENTTHREADED);
        let result = (|| {
            let taskbar: ITaskbarList2 =
                CoCreateInstance(&TaskbarList, None, CLSCTX_INPROC_SERVER)?;
            taskbar.HrInit()?;
            taskbar.MarkFullscreenWindow(hwnd, fullscreen)
        })();
        // S_FALSE (already initialized on this thread) also needs balancing.
        if init.is_ok() {
            CoUninitialize();
        }
        result
    }
}

#[cfg(test)]
mod tests {
    use super::wants_topmost;

    #[test]
    fn holds_topmost_only_while_fullscreen_and_in_streamee() {
        assert!(wants_topmost(true, false, true));
        assert!(
            !wants_topmost(true, false, false),
            "another app is in front"
        );
        assert!(!wants_topmost(false, false, true), "windowed playback");
        assert!(
            !wants_topmost(true, true, true),
            "MPV manages its own on-top option"
        );
    }
}
