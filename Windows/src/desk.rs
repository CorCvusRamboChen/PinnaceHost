//! The PC's desktop as one session's phone works it, on a thread of its own with COM, as the Mac host's
//! `FrontAppFeed` and `StageWindows` follow the Mac: the front app's menu bar, pushed when another app comes forward;
//! the text input focus is in, so the phone brings up its keyboard; whether the screen is locked; and windows opened,
//! brought forward and closed from the launcher.
//!
//! The stage is the PC's own monitor, with every window on it, so a window shown on the phone is the PC's window
//! maximized there, not one moved to a display of the phone's own.

use std::sync::mpsc::{self, RecvTimeoutError};
use std::time::{Duration, Instant};

use pinnace_ffi::codec::{ControlResponse, Failure, Integer, MacUser, MenuBar, TextInputState, CgRect, WireRect};
use windows::Win32::Foundation::{HWND, LPARAM, POINT, RECT, WPARAM};
use windows::Win32::Graphics::Gdi::{
    ClientToScreen, MONITOR_DEFAULTTONEAREST, MonitorFromPoint, MonitorFromWindow,
};
use windows::Win32::System::Com::{
    CLSCTX_INPROC_SERVER, COINIT_APARTMENTTHREADED, CoCreateInstance, CoInitializeEx, CoUninitialize, SAFEARRAY,
};
use windows::Win32::System::Ole::{SafeArrayAccessData, SafeArrayDestroy, SafeArrayGetLBound, SafeArrayGetUBound, SafeArrayUnaccessData};
use windows::Win32::System::Threading::{AttachThreadInput, GetCurrentProcessId, GetCurrentThreadId};
use windows::Win32::UI::Accessibility::{
    CUIAutomation, IUIAutomation, IUIAutomationElement, IUIAutomationTextPattern2, IUIAutomationValuePattern,
    TextUnit_Character, UIA_DocumentControlTypeId, UIA_EditControlTypeId, UIA_TextPattern2Id, UIA_ValuePatternId,
};
use windows::Win32::UI::Shell::{SEE_MASK_FLAG_NO_UI, SEE_MASK_NOASYNC, SHELLEXECUTEINFOW, ShellExecuteExW};
use windows::Win32::UI::WindowsAndMessaging::{
    BringWindowToTop, GA_ROOTOWNER, GUITHREADINFO, GWL_STYLE, GetAncestor, GetForegroundWindow, GetGUIThreadInfo,
    GetWindowLongW, GetWindowThreadProcessId, IsIconic, IsWindow, IsWindowVisible, IsZoomed,
    PostMessageW, SC_CLOSE, SW_MAXIMIZE, SW_RESTORE, SW_SHOW, SW_SHOWNORMAL, SWP_NOACTIVATE, SWP_NOSIZE,
    SWP_NOZORDER, SetForegroundWindow, SetWindowPos, ShowWindow, WM_SYSCOMMAND, WS_MAXIMIZEBOX,
};
use windows::core::{BOOL, HSTRING, PCWSTR};

use crate::capture::Stage;
use crate::launcher;
use crate::menus;

/// How often the desktop is looked at: the front app, focus, the window on the phone.
const POLL: Duration = Duration::from_millis(150);
/// How long an app gets to open a window after `openApp`.
const OPEN_TIMEOUT: Duration = Duration::from_secs(10);
/// How long a window gets to close after `closeWindow`, as on the Mac.
const CLOSE_TIMEOUT: Duration = Duration::from_secs(2);

pub enum Request {
    FetchMenuBar,
    FetchMenu { pid: i32, index: usize },
    PressMenuItem { pid: i32, path: Vec<usize> },
    LeaveTextInput,
    OpenApp(String),
    ShowWindow(u32),
    CloseWindow(Option<u32>),
    /// The phone pressed a button: a press into an input the phone left takes it back in.
    Clicked,
    /// This session operates the PC now, or no longer.
    Controlling(bool),
}

/// One session's desktop thread, which ends when this is dropped.
pub struct Desk {
    requests: mpsc::Sender<Request>,
}

impl Desk {
    /// `send` takes what the desktop tells the phone; `user` is whose password unlocks the PC.
    pub fn start(stage: Stage, controlling: bool, user: MacUser, send: Box<dyn Fn(ControlResponse) + Send>) -> Desk {
        let (requests, received) = mpsc::channel();
        std::thread::Builder::new()
            .name("pinnace-desk".into())
            .spawn(move || {
                // SAFETY: COM for this thread, undone when it ends, after every object of it is gone.
                let com = unsafe { CoInitializeEx(None, COINIT_APARTMENTTHREADED) }.is_ok();
                Worker::new(stage, controlling, user, send).run(&received);
                if com {
                    // SAFETY: as above.
                    unsafe { CoUninitialize() };
                }
            })
            .expect("a thread for the desktop");
        Desk { requests }
    }

    pub fn request(&self, request: Request) {
        let _ = self.requests.send(request);
    }
}

struct Worker {
    stage: Stage,
    controlling: bool,
    user: MacUser,
    send: Box<dyn Fn(ControlResponse) + Send>,
    automation: Option<IUIAutomation>,
    /// The front app's process, whose menu bar the phone was told.
    front_pid: Option<u32>,
    /// The text input focus was in at the last look.
    input: Option<IUIAutomationElement>,
    /// What the phone was last told of it.
    told: Option<TextInputState>,
    /// The phone left `input` (`leaveTextInput`): it hears of it again once focus moves, or the phone presses.
    dismissed: bool,
    /// The window the phone opened or brought forward, which it hears of when it closes.
    placed: Option<isize>,
    locked: bool,
    last_lock_check: Instant,
}

impl Worker {
    fn new(stage: Stage, controlling: bool, user: MacUser, send: Box<dyn Fn(ControlResponse) + Send>) -> Self {
        // SAFETY: a COM call on this thread's apartment.
        let automation = unsafe { CoCreateInstance(&CUIAutomation, None, CLSCTX_INPROC_SERVER) }
            .map_err(|error| log::error!("UI Automation won't start, so no menus or text focus: {error}"))
            .ok();
        Worker {
            stage,
            controlling,
            user,
            send,
            automation,
            front_pid: None,
            input: None,
            told: None,
            dismissed: false,
            placed: None,
            locked: crate::system::screen_locked(),
            last_lock_check: Instant::now(),
        }
    }

    fn run(&mut self, requests: &mpsc::Receiver<Request>) {
        let mut last_poll = Instant::now() - POLL;
        loop {
            match requests.recv_timeout(POLL.saturating_sub(last_poll.elapsed())) {
                Ok(request) => self.handle(request),
                Err(RecvTimeoutError::Timeout) => {}
                Err(RecvTimeoutError::Disconnected) => return,
            }
            if last_poll.elapsed() >= POLL {
                last_poll = Instant::now();
                self.poll();
            }
        }
    }

    fn handle(&mut self, request: Request) {
        // A Mac host takes these from the operating phone only.
        let operates = matches!(
            request,
            Request::PressMenuItem { .. }
                | Request::LeaveTextInput
                | Request::OpenApp(_)
                | Request::ShowWindow(_)
                | Request::CloseWindow(_)
        );
        if operates && !self.controlling {
            return;
        }
        match request {
            Request::FetchMenuBar => {
                if let Some(front) = front_window() {
                    self.front_pid = Some(launcher::window_app(front).0);
                    let bar = self.menu_bar(front);
                    (self.send)(ControlResponse::MenuBar(bar));
                }
            }
            Request::FetchMenu { pid, index } => {
                let response = match self.app_window(pid) {
                    None => ControlResponse::MenuFailed { failure: Failure::Changed {} },
                    Some(window) => match menus::find(self.automation.as_ref(), window) {
                        None => ControlResponse::MenuFailed { failure: Failure::NoMenuBar {} },
                        Some(bar) => match menus::items(self.automation.as_ref(), &bar, index) {
                            Ok(items) => ControlResponse::Menu { pid, index: Integer(index as i64), items },
                            Err(failure) => ControlResponse::MenuFailed { failure },
                        },
                    },
                };
                (self.send)(response);
            }
            Request::PressMenuItem { pid, path } => {
                let failure = match self.app_window(pid) {
                    None => Some(Failure::Changed {}),
                    Some(window) => match menus::find(self.automation.as_ref(), window) {
                        None => Some(Failure::NoMenuBar {}),
                        Some(bar) => menus::press(self.automation.as_ref(), &bar, &path).err(),
                    },
                };
                // A press answers only when it fails.
                if let Some(failure) = failure {
                    (self.send)(ControlResponse::MenuFailed { failure });
                }
            }
            Request::LeaveTextInput => {
                if self.input.is_some() {
                    self.dismissed = true;
                }
            }
            Request::Clicked => self.dismissed = false,
            Request::Controlling(controlling) => {
                self.controlling = controlling;
                self.told = None;
                self.input = None;
            }
            Request::OpenApp(path) => self.open(&path),
            Request::ShowWindow(id) => {
                let response = match self.show(HWND(id as usize as *mut _)) {
                    Ok(()) => ControlResponse::Launched {},
                    Err(failure) => ControlResponse::LaunchFailed { failure },
                };
                (self.send)(response);
            }
            Request::CloseWindow(Some(id)) => {
                let window = HWND(id as usize as *mut _);
                let response = if close(window, true) {
                    ControlResponse::Launcher { contents: launcher::contents(self.stage.scale) }
                } else {
                    ControlResponse::CloseFailed { failure: Failure::StillOpen {} }
                };
                (self.send)(response);
            }
            Request::CloseWindow(None) => {
                // The window in front, as its close button does; nothing answers.
                if let Some(front) = front_window().filter(|window| launcher::is_app_window(*window)) {
                    close(front, false);
                }
            }
        }
    }

    // MARK: Looking

    fn poll(&mut self) {
        self.follow_front_app();
        if self.controlling {
            self.follow_focus();
            self.follow_placed();
        }
        if self.last_lock_check.elapsed() >= Duration::from_secs(1) {
            self.last_lock_check = Instant::now();
            let locked = crate::system::screen_locked();
            if locked != self.locked {
                self.locked = locked;
                log::info!("The PC's screen {}", if locked { "locked" } else { "unlocked" });
                (self.send)(if locked {
                    ControlResponse::ScreenLocked { user: self.user.clone() }
                } else {
                    ControlResponse::ScreenUnlocked {}
                });
            }
        }
    }

    /// Another app came forward: the phone hears its menu bar.
    fn follow_front_app(&mut self) {
        let Some(front) = front_window() else { return };
        let (pid, path) = launcher::window_app(front);
        // SAFETY: a plain query.
        if pid == 0 || pid == unsafe { GetCurrentProcessId() } || self.front_pid == Some(pid) {
            return;
        }
        // A Store app's frame, before the app's own window is in it: the app is told of once it is.
        if path.as_deref().is_some_and(launcher::is_app_frame) {
            return;
        }
        self.front_pid = Some(pid);
        let bar = self.menu_bar(front);
        log::debug!("{:?} came forward, with {} menus", bar.app_name, bar.titles.len());
        (self.send)(ControlResponse::MenuBar(bar));
    }

    fn menu_bar(&self, window: HWND) -> MenuBar {
        let (pid, path) = launcher::window_app(window);
        let titles = menus::find(self.automation.as_ref(), window)
            .map(|bar| menus::titles(self.automation.as_ref(), &bar))
            .unwrap_or_default();
        MenuBar { pid: pid as i32, app_name: path.as_deref().map(launcher::program_name), titles }
    }

    /// The main window of process `pid`: the one in front when it is that app's, else its frontmost.
    fn app_window(&self, pid: i32) -> Option<HWND> {
        let of_app = |window: &HWND| launcher::window_app(*window).0 as i32 == pid;
        front_window().filter(of_app).or_else(|| launcher::app_windows().into_iter().find(of_app))
    }

    /// Tells the phone when focus moves into a text input on the stage, out of one, or when its insertion point moves.
    fn follow_focus(&mut self) {
        let found = self.focused_input();
        let same = match (&self.input, &found) {
            (Some(before), Some((now, _))) => self.is_same(before, now),
            (None, None) => true,
            _ => false,
        };
        let (input, state) = match found {
            Some((input, state)) => (Some(input), state),
            None => (None, None),
        };
        if !same {
            self.input = input;
            self.dismissed = false;
        }
        let wanted = if self.dismissed { None } else { state };
        if wanted == self.told {
            return;
        }
        let response = match (&wanted, &self.told) {
            (Some(state), Some(_)) if same => ControlResponse::TextInputMoved { state: *state },
            _ => ControlResponse::TextInputFocus { state: wanted },
        };
        log::debug!("Text input: {response:?}");
        self.told = wanted;
        (self.send)(response);
    }

    fn is_same(&self, a: &IUIAutomationElement, b: &IUIAutomationElement) -> bool {
        let Some(automation) = &self.automation else { return false };
        // SAFETY: a COM call on this thread's apartment.
        unsafe { automation.CompareElements(a, b) }.is_ok_and(|same| same.as_bool())
    }

    /// The text input keyboard focus is in, with where it is on the stage, which is `None` when it isn't on it.
    fn focused_input(&self) -> Option<(IUIAutomationElement, Option<TextInputState>)> {
        let automation = self.automation.as_ref()?;
        // SAFETY: COM calls on this thread's apartment.
        let (element, kind, frame) = unsafe {
            let element = automation.GetFocusedElement().ok()?;
            let kind = element.CurrentControlType().ok()?;
            let frame = element.CurrentBoundingRectangle().ok()?;
            (element, kind, frame)
        };
        let read_only = || {
            // SAFETY: COM calls on this thread's apartment.
            unsafe {
                element
                    .GetCurrentPatternAs::<IUIAutomationValuePattern>(UIA_ValuePatternId)
                    .ok()
                    .and_then(|value| value.CurrentIsReadOnly().ok())
                    .map(|read_only| read_only.as_bool())
            }
        };
        // A text field takes typing unless it says it doesn't; a document only when it says it does, as a web page
        // in a browser is a document too.
        let editable = if kind == UIA_EditControlTypeId {
            read_only() != Some(true)
        } else if kind == UIA_DocumentControlTypeId {
            read_only() == Some(false)
        } else {
            false
        };
        if !editable {
            return None;
        }
        let frame = rect(&frame);
        let caret = caret(&element).or_else(gui_caret).filter(|caret| {
            let (x, y) = (caret.x + caret.width / 2.0, caret.y + caret.height / 2.0);
            // Some inputs report their insertion point somewhere outside themselves.
            x >= frame.x - 2.0 && x <= frame.x + frame.width + 2.0 && y >= frame.y - 2.0 && y <= frame.y + frame.height + 2.0
        });
        let state = self.on_stage(frame).map(|frame| TextInputState { frame, caret: caret.and_then(|caret| self.on_stage(caret)) });
        Some((element, state))
    }

    /// `rect`, in the PC's pixels, as fractions of the stage from its top-left; `None` when its middle is off it.
    fn on_stage(&self, rect: WireRect) -> Option<CgRect> {
        let stage = &self.stage;
        let (width, height) = (f64::from(stage.width), f64::from(stage.height));
        let (x, y) = (rect.x - f64::from(stage.left), rect.y - f64::from(stage.top));
        let (middle_x, middle_y) = (x + rect.width / 2.0, y + rect.height / 2.0);
        if !(0.0..=width).contains(&middle_x) || !(0.0..=height).contains(&middle_y) {
            return None;
        }
        Some(CgRect(WireRect { x: x / width, y: y / height, width: rect.width / width, height: rect.height / height }))
    }

    /// Tells the phone when the window it showed is gone.
    fn follow_placed(&mut self) {
        let Some(placed) = self.placed else { return };
        let window = HWND(placed as *mut _);
        // SAFETY: plain queries on a window that may be gone.
        if unsafe { IsWindow(Some(window)).as_bool() && IsWindowVisible(window).as_bool() } {
            return;
        }
        log::info!("The window the phone showed closed");
        self.placed = None;
        (self.send)(ControlResponse::WindowClosed {});
    }

    // MARK: Windows

    /// Opens the app at `path` and shows the window it opens, as `openApp` asks.
    fn open(&mut self, path: &str) {
        let before: Vec<isize> = launcher::app_windows().iter().map(|window| window.0 as isize).collect();
        let front_before = front_window().map(|window| window.0 as isize);
        let file = HSTRING::from(path);
        let mut info = SHELLEXECUTEINFOW {
            cbSize: size_of::<SHELLEXECUTEINFOW>() as u32,
            fMask: SEE_MASK_FLAG_NO_UI | SEE_MASK_NOASYNC,
            lpFile: PCWSTR(file.as_ptr()),
            nShow: SW_SHOWNORMAL.0,
            ..Default::default()
        };
        // SAFETY: `info` and the string it points at live for the call.
        if let Err(error) = unsafe { ShellExecuteExW(&mut info) } {
            log::info!("Couldn't open {path}: {error}");
            return (self.send)(ControlResponse::LaunchFailed { failure: Failure::OpenFailed { detail: error.message() } });
        }
        let name = launcher::shell_name(path).unwrap_or_else(|| {
            std::path::Path::new(path).file_stem().map(|stem| stem.to_string_lossy().into_owned()).unwrap_or_default()
        });
        log::info!("Opened {name}; waiting for its window");
        (self.send)(ControlResponse::AwaitingWindow { app_name: name });
        let deadline = Instant::now() + OPEN_TIMEOUT;
        while Instant::now() < deadline {
            std::thread::sleep(Duration::from_millis(100));
            // A new window, or one brought forward, as an app already running does with its own.
            let windows = launcher::app_windows();
            let new = windows.iter().find(|window| !before.contains(&(window.0 as isize))).copied().or_else(|| {
                front_window()
                    .filter(|front| Some(front.0 as isize) != front_before && launcher::is_app_window(*front))
            });
            if let Some(window) = new {
                let response = match self.show(window) {
                    Ok(()) => ControlResponse::Launched {},
                    Err(failure) => ControlResponse::LaunchFailed { failure },
                };
                return (self.send)(response);
            }
        }
        log::info!("{path} opened no window in time");
        (self.send)(ControlResponse::NoWindowOpened {});
    }

    /// Brings `window` forward on the stage, maximized when it can be, as `showWindow` asks.
    fn show(&mut self, window: HWND) -> Result<(), Failure> {
        // SAFETY: plain calls on a window that may be gone, which then do nothing.
        unsafe {
            if !IsWindow(Some(window)).as_bool() {
                return Err(Failure::WindowGone {});
            }
            if IsIconic(window).as_bool() {
                let _ = ShowWindow(window, SW_RESTORE);
            }
            // A window on another monitor comes over to the stage first.
            let stage_monitor =
                MonitorFromPoint(POINT { x: self.stage.left + 1, y: self.stage.top + 1 }, MONITOR_DEFAULTTONEAREST);
            if MonitorFromWindow(window, MONITOR_DEFAULTTONEAREST) != stage_monitor {
                if IsZoomed(window).as_bool() {
                    let _ = ShowWindow(window, SW_RESTORE);
                }
                let _ = SetWindowPos(
                    window,
                    None,
                    self.stage.left + 40,
                    self.stage.top + 40,
                    0,
                    0,
                    SWP_NOSIZE | SWP_NOZORDER | SWP_NOACTIVATE,
                );
            }
            let resizable = GetWindowLongW(window, GWL_STYLE) as u32 & WS_MAXIMIZEBOX.0 != 0;
            let _ = ShowWindow(window, if resizable { SW_MAXIMIZE } else { SW_SHOW });
            bring_forward(window);
        }
        self.placed = Some(window.0 as isize);
        Ok(())
    }
}

/// The window in front, as its app's top window.
fn front_window() -> Option<HWND> {
    // SAFETY: plain queries.
    unsafe {
        let front = GetForegroundWindow();
        if front.is_invalid() {
            return None;
        }
        let root = GetAncestor(front, GA_ROOTOWNER);
        Some(if root.is_invalid() { front } else { root })
    }
}

/// Puts `window` in front. Windows lets only the app a person last used do that, so this thread borrows the front
/// window's input state for a moment, as that app.
fn bring_forward(window: HWND) {
    // SAFETY: plain calls; the input states attached are detached again.
    unsafe {
        let front = GetForegroundWindow();
        let front_thread = GetWindowThreadProcessId(front, None);
        let own = GetCurrentThreadId();
        let attached = front_thread != 0 && front_thread != own && AttachThreadInput(own, front_thread, true).as_bool();
        let _ = BringWindowToTop(window);
        let _ = SetForegroundWindow(window);
        if attached {
            let _ = AttachThreadInput(own, front_thread, false);
        }
    }
}

/// Closes `window` as its close button does; when `wait`, waits for it to go and says whether it did. An app that
/// asks whether to save keeps it open.
fn close(window: HWND, wait: bool) -> bool {
    // SAFETY: plain calls on a window that may be gone.
    unsafe {
        if !IsWindow(Some(window)).as_bool() {
            return true;
        }
        if PostMessageW(Some(window), WM_SYSCOMMAND, WPARAM(SC_CLOSE as usize), LPARAM(0)).is_err() {
            return false;
        }
    }
    if !wait {
        return true;
    }
    let deadline = Instant::now() + CLOSE_TIMEOUT;
    while Instant::now() < deadline {
        std::thread::sleep(Duration::from_millis(100));
        // SAFETY: as above.
        if unsafe { !IsWindow(Some(window)).as_bool() || !IsWindowVisible(window).as_bool() } {
            return true;
        }
    }
    false
}

fn rect(rect: &RECT) -> WireRect {
    WireRect {
        x: f64::from(rect.left),
        y: f64::from(rect.top),
        width: f64::from(rect.right - rect.left),
        height: f64::from(rect.bottom - rect.top),
    }
}

/// The insertion point of `element`, from its text pattern, in the PC's pixels.
fn caret(element: &IUIAutomationElement) -> Option<WireRect> {
    // SAFETY: COM calls on this thread's apartment.
    unsafe {
        let text = element.GetCurrentPatternAs::<IUIAutomationTextPattern2>(UIA_TextPattern2Id).ok()?;
        let mut active = BOOL::default();
        let range = text.GetCaretRange(&mut active).ok()?;
        // An empty range often has no rectangle: the character after it does, and the caret is at its left edge.
        let mut rects = doubles(range.GetBoundingRectangles().ok()?);
        if rects.len() < 4 {
            range.ExpandToEnclosingUnit(TextUnit_Character).ok()?;
            rects = doubles(range.GetBoundingRectangles().ok()?);
        }
        let [x, y, _, height] = rects.get(..4)?.try_into().ok()?;
        (height > 0.0).then_some(WireRect { x, y, width: 1.0, height })
    }
}

/// The values of a SAFEARRAY of doubles, which is destroyed.
unsafe fn doubles(array: *mut SAFEARRAY) -> Vec<f64> {
    if array.is_null() {
        return vec![];
    }
    let mut values = Vec::new();
    // SAFETY: the array is one-dimensional, of doubles, as UI Automation documents GetBoundingRectangles' to be.
    unsafe {
        let lower = SafeArrayGetLBound(array, 1).unwrap_or(0);
        let upper = SafeArrayGetUBound(array, 1).unwrap_or(-1);
        let mut data: *mut core::ffi::c_void = std::ptr::null_mut();
        if upper >= lower && SafeArrayAccessData(array, &mut data).is_ok() {
            values = std::slice::from_raw_parts(data as *const f64, (upper - lower + 1) as usize).to_vec();
            let _ = SafeArrayUnaccessData(array);
        }
        let _ = SafeArrayDestroy(array);
    }
    values
}

/// The system caret of the front window's thread, which classic text inputs show, in the PC's pixels.
fn gui_caret() -> Option<WireRect> {
    // SAFETY: plain queries into a structure of the right size.
    unsafe {
        let thread = GetWindowThreadProcessId(GetForegroundWindow(), None);
        let mut info = GUITHREADINFO { cbSize: size_of::<GUITHREADINFO>() as u32, ..Default::default() };
        GetGUIThreadInfo(thread, &mut info).ok()?;
        if info.hwndCaret.is_invalid() {
            return None;
        }
        let mut top_left = POINT { x: info.rcCaret.left, y: info.rcCaret.top };
        let mut bottom_right = POINT { x: info.rcCaret.right, y: info.rcCaret.bottom };
        if !ClientToScreen(info.hwndCaret, &mut top_left).as_bool() || !ClientToScreen(info.hwndCaret, &mut bottom_right).as_bool() {
            return None;
        }
        let height = f64::from(bottom_right.y - top_left.y);
        (height > 0.0).then_some(WireRect {
            x: f64::from(top_left.x),
            y: f64::from(top_left.y),
            width: f64::from((bottom_right.x - top_left.x).max(1)),
            height,
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn worker() -> Worker {
        let stage = Stage { left: -1920, top: 0, width: 1920, height: 1080, scale: 1.0 };
        let user = MacUser { name: "me".into(), picture: None, computer_name: "PC".into() };
        Worker {
            stage,
            controlling: true,
            user,
            send: Box::new(|_| {}),
            automation: None,
            front_pid: None,
            input: None,
            told: None,
            dismissed: false,
            placed: None,
            locked: false,
            last_lock_check: Instant::now(),
        }
    }

    #[test]
    fn inputs_are_placed_in_fractions_of_the_stage() {
        let worker = worker();
        let frame = worker.on_stage(WireRect { x: -1920.0 + 192.0, y: 108.0, width: 960.0, height: 54.0 }).unwrap();
        assert_eq!(frame.0, WireRect { x: 0.1, y: 0.1, width: 0.5, height: 0.05 });
        assert!(worker.on_stage(WireRect { x: 100.0, y: 100.0, width: 50.0, height: 20.0 }).is_none(), "on another monitor");
    }
}
