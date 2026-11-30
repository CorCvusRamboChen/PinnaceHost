//! Section 5: control messages, JSON on the control channel. Every message is an object with exactly one member; a
//! message without fields is `{"name":{}}`, which is why fieldless messages are empty struct variants here.

use serde::{Deserialize, Serialize};

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", rename_all_fields = "camelCase", deny_unknown_fields)]
pub enum Request {
    RequestCode {
        device_name: String,
    },
    PasskeyCommit {
        round: u8,
        #[serde(with = "base64_bytes")]
        commitment: Vec<u8>,
    },
    PasskeyReveal {
        round: u8,
        #[serde(with = "base64_bytes")]
        nonce: Vec<u8>,
    },
    Authenticate {
        password: String,
        device_name: String,
    },
    RequestPairing {},
    FetchPreview {},
    BeginSession {
        options: SessionOptions,
        role: SessionRole,
    },
    TakeControl {},
    ResizeDisplay {
        pixel_width: u32,
        pixel_height: u32,
    },
    RequestKeyframe {},
    ReceiverReport {
        report: ReceiverReport,
    },
    SetMaxBitrate {
        bitrate: u64,
    },
    SetFitsContent {
        fits: bool,
    },
    Text {
        text: String,
    },
    LeaveTextInput {},
    FetchMenuBar {},
    FetchMenu {
        process_identifier: i32,
        index: u32,
    },
    PressMenuItem {
        process_identifier: i32,
        path: Vec<u32>,
    },
    FetchTouchBar {},
    PressTouchBarItem {
        process_identifier: i32,
        path: Vec<u32>,
    },
    FetchLauncher {
        cached_icons: Vec<String>,
    },
    OpenApp {
        path: String,
    },
    ShowWindow {
        id: u32,
        process_identifier: i32,
    },
    CloseWindow {
        id: u32,
        process_identifier: i32,
    },
    Unlock {
        password: String,
    },
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", rename_all_fields = "camelCase", deny_unknown_fields)]
pub enum Response {
    Hello {
        capabilities: HostCapabilities,
    },
    PairingRequired {},
    PasswordRequired {
        user: MacUser,
    },
    PasswordRejected {},
    EnterCode {},
    PasskeyCommit {
        round: u8,
        #[serde(with = "base64_bytes")]
        commitment: Vec<u8>,
    },
    PasskeyReveal {
        round: u8,
        #[serde(with = "base64_bytes")]
        nonce: Vec<u8>,
    },
    CodeRejected {
        reason: CodeRejection,
    },
    AuthenticationFailed {
        reason: AuthenticationFailure,
    },
    SessionReady {
        display: DisplayGeometry,
        video_codec: VideoCodec,
        audio_codec: AudioCodec,
    },
    Controller {
        controller: Controller,
        shows_window: bool,
    },
    SessionFailed {
        message: String,
    },
    Display {
        display: DisplayGeometry,
    },
    Quality {
        quality: StreamQuality,
    },
    MenuBar {
        menu_bar: MenuBar,
    },
    Menu {
        process_identifier: i32,
        index: u32,
        items: Vec<MenuItem>,
    },
    MenuFailed {
        message: String,
    },
    Launcher {
        contents: LauncherContents,
    },
    Launched {},
    LaunchFailed {
        message: String,
    },
    AwaitingWindow {
        app_name: String,
    },
    NoWindowOpened {},
    WindowClosed {},
    CloseFailed {
        message: String,
    },
    TouchBar {
        process_identifier: i32,
        snapshot: TouchBarSnapshot,
    },
    TouchBarFailed {
        message: String,
    },
    /// No `state` when focus left every input.
    TextInputFocus {
        #[serde(default, skip_serializing_if = "Option::is_none")]
        state: Option<TextInputState>,
    },
    TextInputMoved {
        state: TextInputState,
    },
    ScreenLocked {
        user: MacUser,
    },
    ScreenUnlocked {},
    UnlockFailed {
        reason: UnlockFailure,
    },
}

impl Request {
    pub fn encode(&self) -> Result<Vec<u8>, serde_json::Error> {
        serde_json::to_vec(self)
    }

    pub fn decode(bytes: &[u8]) -> Result<Self, serde_json::Error> {
        serde_json::from_slice(bytes)
    }
}

impl Response {
    pub fn encode(&self) -> Result<Vec<u8>, serde_json::Error> {
        serde_json::to_vec(self)
    }

    pub fn decode(bytes: &[u8]) -> Result<Self, serde_json::Error> {
        serde_json::from_slice(bytes)
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum SessionRole {
    Control,
    Observe,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", rename_all_fields = "camelCase", deny_unknown_fields)]
pub enum Controller {
    You,
    Nobody,
    Other { name: String },
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum CodeRejection {
    Wrong,
    TooSoon,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum AuthenticationFailure {
    WrongPassword,
    Denied,
    TooManyAttempts,
    PairingClosed,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum UnlockFailure {
    WrongPassword,
    StillLocked,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum Platform {
    Macos,
    Windows,
    Linux,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum Feature {
    Launcher,
    MenuBar,
    TouchBar,
    TextInput,
    Unlock,
    Audio,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub enum VideoCodec {
    #[serde(rename = "hevc")]
    Hevc,
    #[serde(rename = "h264")]
    H264,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub enum AudioCodec {
    #[serde(rename = "aac-eld")]
    AacEld,
    #[serde(rename = "opus")]
    Opus,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct HostCapabilities {
    pub computer_name: String,
    pub platform: Platform,
    pub features: Vec<Feature>,
    /// The device operating the Mac in another connection; absent when none, or when it is this device.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub controller: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct SessionOptions {
    pub display: DisplayGeometry,
    /// Bits per second.
    pub max_bitrate: u64,
    pub decodes_full_chroma: bool,
    pub high_dynamic_range: bool,
    /// Absent: the host decides.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub max_frame_rate: Option<u32>,
    pub fits_content: bool,
    /// Most preferred first.
    pub video_codecs: Vec<VideoCodec>,
    /// Most preferred first.
    pub audio_codecs: Vec<AudioCodec>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct DisplayGeometry {
    pub pixel_width: u32,
    pub pixel_height: u32,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct StreamQuality {
    pub bitrate: u64,
    pub frames_per_second: u32,
    pub full_chroma: bool,
    pub scale: f64,
    pub high_dynamic_range: bool,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct ReceiverReport {
    pub received_bytes: u64,
    pub milliseconds: u64,
    pub queue_delay: i64,
    /// Bits per second; absent without a large enough frame.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub capacity: Option<u64>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct MacUser {
    pub name: String,
    /// A JPEG; absent when none.
    #[serde(default, skip_serializing_if = "Option::is_none", with = "base64_option")]
    pub picture: Option<Vec<u8>>,
    pub computer_name: String,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct MenuBar {
    pub process_identifier: i32,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub app_name: Option<String>,
    pub titles: Vec<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct MenuItem {
    pub title: String,
    pub is_enabled: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub mark: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub shortcut: Option<String>,
    /// Absent for a leaf.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub submenu: Option<Vec<MenuItem>>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct LauncherContents {
    pub windows: Vec<LauncherWindow>,
    pub dock: Vec<LauncherApp>,
    pub apps: Vec<LauncherApp>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub notice: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct LauncherWindow {
    pub id: u32,
    pub process_identifier: i32,
    pub title: String,
    pub app_name: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub app_path: Option<String>,
    /// Points.
    pub width: f64,
    pub height: f64,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct LauncherApp {
    pub path: String,
    pub name: String,
    pub file_name: String,
    pub is_running: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub badge: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct TouchBarSnapshot {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub bundle_identifier: Option<String>,
    pub elements: Vec<TouchBarElement>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct TouchBarElement {
    pub role: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub title: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub label: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub value: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub symbol: Option<String>,
    pub is_pressable: bool,
    pub is_enabled: bool,
    pub is_selected: bool,
    pub frame: Rect,
    pub children: Vec<TouchBarElement>,
}

#[derive(Debug, Clone, Copy, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct TextInputState {
    pub frame: Rect,
    /// Absent when unknown.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub caret: Option<Rect>,
}

#[derive(Debug, Clone, Copy, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Rect {
    pub x: f64,
    pub y: f64,
    pub width: f64,
    pub height: f64,
}

/// Byte strings are standard, padded base64.
mod base64_bytes {
    use base64::Engine;
    use base64::engine::general_purpose::STANDARD;
    use serde::de::Error;
    use serde::{Deserialize, Deserializer, Serializer};

    pub fn serialize<S: Serializer>(bytes: &[u8], serializer: S) -> Result<S::Ok, S::Error> {
        serializer.serialize_str(&STANDARD.encode(bytes))
    }

    pub fn deserialize<'de, D: Deserializer<'de>>(deserializer: D) -> Result<Vec<u8>, D::Error> {
        let text = String::deserialize(deserializer)?;
        STANDARD.decode(text).map_err(D::Error::custom)
    }
}

mod base64_option {
    use base64::Engine;
    use base64::engine::general_purpose::STANDARD;
    use serde::de::Error;
    use serde::{Deserialize, Deserializer, Serializer};

    pub fn serialize<S: Serializer>(bytes: &Option<Vec<u8>>, serializer: S) -> Result<S::Ok, S::Error> {
        match bytes {
            Some(bytes) => serializer.serialize_str(&STANDARD.encode(bytes)),
            None => serializer.serialize_none(),
        }
    }

    pub fn deserialize<'de, D: Deserializer<'de>>(deserializer: D) -> Result<Option<Vec<u8>>, D::Error> {
        let Some(text) = Option::<String>::deserialize(deserializer)? else {
            return Ok(None);
        };
        STANDARD.decode(text).map(Some).map_err(D::Error::custom)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::{Value, json};

    fn request_json(request: &Request) -> Value {
        serde_json::from_slice(&request.encode().unwrap()).unwrap()
    }

    fn response_json(response: &Response) -> Value {
        serde_json::from_slice(&response.encode().unwrap()).unwrap()
    }

    fn rect() -> Rect {
        Rect { x: 1.0, y: 2.5, width: 30.0, height: 40.0 }
    }

    fn options() -> SessionOptions {
        SessionOptions {
            display: DisplayGeometry { pixel_width: 1180, pixel_height: 2556 },
            max_bitrate: 40_000_000,
            decodes_full_chroma: true,
            high_dynamic_range: false,
            max_frame_rate: None,
            fits_content: true,
            video_codecs: vec![VideoCodec::Hevc, VideoCodec::H264],
            audio_codecs: vec![AudioCodec::AacEld, AudioCodec::Opus],
        }
    }

    fn user() -> MacUser {
        MacUser { name: "Ada".into(), picture: Some(vec![0xFF, 0xD8, 0xFF]), computer_name: "Studio".into() }
    }

    fn all_requests() -> Vec<Request> {
        vec![
            Request::RequestCode { device_name: "iPhone".into() },
            Request::PasskeyCommit { round: 0, commitment: vec![1; 32] },
            Request::PasskeyReveal { round: 19, nonce: vec![2; 32] },
            Request::Authenticate { password: "hunter2".into(), device_name: "iPhone".into() },
            Request::RequestPairing {},
            Request::FetchPreview {},
            Request::BeginSession { options: options(), role: SessionRole::Control },
            Request::BeginSession { options: SessionOptions { max_frame_rate: Some(60), ..options() }, role: SessionRole::Observe },
            Request::TakeControl {},
            Request::ResizeDisplay { pixel_width: 1180, pixel_height: 2556 },
            Request::RequestKeyframe {},
            Request::ReceiverReport {
                report: ReceiverReport { received_bytes: 123_456, milliseconds: 250, queue_delay: 4, capacity: None },
            },
            Request::ReceiverReport {
                report: ReceiverReport { received_bytes: 1, milliseconds: 250, queue_delay: -3, capacity: Some(50_000_000) },
            },
            Request::SetMaxBitrate { bitrate: 20_000_000 },
            Request::SetFitsContent { fits: false },
            Request::Text { text: "héllo".into() },
            Request::LeaveTextInput {},
            Request::FetchMenuBar {},
            Request::FetchMenu { process_identifier: 501, index: 2 },
            Request::PressMenuItem { process_identifier: 501, path: vec![2, 0, 3] },
            Request::FetchTouchBar {},
            Request::PressTouchBarItem { process_identifier: 501, path: vec![0] },
            Request::FetchLauncher { cached_icons: vec!["/Applications/Safari.app".into()] },
            Request::OpenApp { path: "/Applications/Safari.app".into() },
            Request::ShowWindow { id: 42, process_identifier: 501 },
            Request::CloseWindow { id: 42, process_identifier: 501 },
            Request::Unlock { password: "hunter2".into() },
        ]
    }

    fn all_responses() -> Vec<Response> {
        let element = TouchBarElement {
            role: "AXButton".into(),
            title: Some("Play".into()),
            label: None,
            value: None,
            symbol: Some("play.fill".into()),
            is_pressable: true,
            is_enabled: true,
            is_selected: false,
            frame: rect(),
            children: vec![],
        };
        vec![
            Response::Hello {
                capabilities: HostCapabilities {
                    computer_name: "Studio".into(),
                    platform: Platform::Macos,
                    features: vec![Feature::Launcher, Feature::MenuBar, Feature::TouchBar, Feature::TextInput, Feature::Unlock, Feature::Audio],
                    controller: Some("iPad".into()),
                },
            },
            Response::PairingRequired {},
            Response::PasswordRequired { user: user() },
            Response::PasswordRejected {},
            Response::EnterCode {},
            Response::PasskeyCommit { round: 3, commitment: vec![3; 32] },
            Response::PasskeyReveal { round: 3, nonce: vec![4; 32] },
            Response::CodeRejected { reason: CodeRejection::Wrong },
            Response::CodeRejected { reason: CodeRejection::TooSoon },
            Response::AuthenticationFailed { reason: AuthenticationFailure::WrongPassword },
            Response::AuthenticationFailed { reason: AuthenticationFailure::Denied },
            Response::AuthenticationFailed { reason: AuthenticationFailure::TooManyAttempts },
            Response::AuthenticationFailed { reason: AuthenticationFailure::PairingClosed },
            Response::SessionReady {
                display: DisplayGeometry { pixel_width: 1180, pixel_height: 2556 },
                video_codec: VideoCodec::Hevc,
                audio_codec: AudioCodec::Opus,
            },
            Response::Controller { controller: Controller::You, shows_window: true },
            Response::Controller { controller: Controller::Nobody, shows_window: false },
            Response::Controller { controller: Controller::Other { name: "iPad".into() }, shows_window: false },
            Response::SessionFailed { message: "No codec in common".into() },
            Response::Display { display: DisplayGeometry { pixel_width: 100, pixel_height: 200 } },
            Response::Quality {
                quality: StreamQuality { bitrate: 1, frames_per_second: 60, full_chroma: false, scale: 0.75, high_dynamic_range: true },
            },
            Response::MenuBar { menu_bar: MenuBar { process_identifier: 501, app_name: None, titles: vec!["Apple".into(), "Finder".into()] } },
            Response::Menu {
                process_identifier: 501,
                index: 1,
                items: vec![MenuItem {
                    title: "View".into(),
                    is_enabled: true,
                    mark: Some("✓".into()),
                    shortcut: Some("⌥⌘N".into()),
                    submenu: Some(vec![MenuItem { title: String::new(), is_enabled: false, mark: None, shortcut: None, submenu: None }]),
                }],
            },
            Response::MenuFailed { message: "Gone".into() },
            Response::Launcher {
                contents: LauncherContents {
                    windows: vec![LauncherWindow {
                        id: 7,
                        process_identifier: 501,
                        title: "Doc".into(),
                        app_name: "Pages".into(),
                        app_path: Some("/Applications/Pages.app".into()),
                        width: 800.0,
                        height: 600.5,
                    }],
                    dock: vec![LauncherApp {
                        path: "/Applications/Mail.app".into(),
                        name: "Mail".into(),
                        file_name: "Mail".into(),
                        is_running: true,
                        badge: Some("3".into()),
                    }],
                    apps: vec![],
                    notice: None,
                },
            },
            Response::Launched {},
            Response::LaunchFailed { message: "No".into() },
            Response::AwaitingWindow { app_name: "Notes".into() },
            Response::NoWindowOpened {},
            Response::WindowClosed {},
            Response::CloseFailed { message: "No".into() },
            Response::TouchBar {
                process_identifier: 501,
                snapshot: TouchBarSnapshot {
                    bundle_identifier: Some("com.apple.Music".into()),
                    elements: vec![TouchBarElement { children: vec![element.clone()], ..element }],
                },
            },
            Response::TouchBarFailed { message: "No".into() },
            Response::TextInputFocus { state: Some(TextInputState { frame: rect(), caret: Some(rect()) }) },
            Response::TextInputFocus { state: None },
            Response::TextInputMoved { state: TextInputState { frame: rect(), caret: None } },
            Response::ScreenLocked { user: MacUser { picture: None, ..user() } },
            Response::ScreenUnlocked {},
            Response::UnlockFailed { reason: UnlockFailure::WrongPassword },
            Response::UnlockFailed { reason: UnlockFailure::StillLocked },
        ]
    }

    #[test]
    fn every_request_round_trips_as_one_member_object() {
        for request in all_requests() {
            let value = request_json(&request);
            assert_eq!(value.as_object().map(|object| object.len()), Some(1), "{value}");
            assert_eq!(Request::decode(&request.encode().unwrap()).unwrap(), request);
        }
    }

    #[test]
    fn every_response_round_trips_as_one_member_object() {
        for response in all_responses() {
            let value = response_json(&response);
            assert_eq!(value.as_object().map(|object| object.len()), Some(1), "{value}");
            assert_eq!(Response::decode(&response.encode().unwrap()).unwrap(), response);
        }
    }

    #[test]
    fn fieldless_messages_are_empty_objects() {
        assert_eq!(Request::TakeControl {}.encode().unwrap(), br#"{"takeControl":{}}"#);
        assert_eq!(Response::ScreenUnlocked {}.encode().unwrap(), br#"{"screenUnlocked":{}}"#);
        assert_eq!(Request::decode(br#"{"takeControl":{}}"#).unwrap(), Request::TakeControl {});
        assert!(Request::decode(br#""takeControl""#).is_err());
    }

    #[test]
    fn spec_examples() {
        assert_eq!(
            Request::decode(br#"{"resizeDisplay":{"pixelWidth":1180,"pixelHeight":2556}}"#).unwrap(),
            Request::ResizeDisplay { pixel_width: 1180, pixel_height: 2556 }
        );
        let hello = Response::decode(
            br#"{"hello":{"capabilities":{"computerName":"Studio","platform":"macos","features":["launcher","menuBar"]}}}"#,
        )
        .unwrap();
        assert_eq!(
            hello,
            Response::Hello {
                capabilities: HostCapabilities {
                    computer_name: "Studio".into(),
                    platform: Platform::Macos,
                    features: vec![Feature::Launcher, Feature::MenuBar],
                    controller: None,
                },
            }
        );
    }

    #[test]
    fn controller_cases() {
        let you = Response::Controller { controller: Controller::You, shows_window: true };
        assert_eq!(response_json(&you), json!({"controller": {"controller": "you", "showsWindow": true}}));
        let nobody = Response::Controller { controller: Controller::Nobody, shows_window: false };
        assert_eq!(response_json(&nobody), json!({"controller": {"controller": "nobody", "showsWindow": false}}));
        let other = Response::Controller { controller: Controller::Other { name: "iPad".into() }, shows_window: false };
        assert_eq!(response_json(&other), json!({"controller": {"controller": {"other": {"name": "iPad"}}, "showsWindow": false}}));
    }

    #[test]
    fn absent_fields_are_left_out() {
        let focus = Response::TextInputFocus { state: None };
        assert_eq!(focus.encode().unwrap(), br#"{"textInputFocus":{}}"#);
        let report = Request::ReceiverReport {
            report: ReceiverReport { received_bytes: 10, milliseconds: 250, queue_delay: 0, capacity: None },
        };
        assert_eq!(
            request_json(&report),
            json!({"receiverReport": {"report": {"receivedBytes": 10, "milliseconds": 250, "queueDelay": 0}}})
        );
        let locked = Response::ScreenLocked { user: MacUser { picture: None, ..user() } };
        assert_eq!(response_json(&locked), json!({"screenLocked": {"user": {"name": "Ada", "computerName": "Studio"}}}));
        let session = request_json(&Request::BeginSession { options: options(), role: SessionRole::Observe });
        assert!(session["beginSession"]["options"].get("maxFrameRate").is_none());
        assert_eq!(session["beginSession"]["role"], json!("observe"));
        assert_eq!(session["beginSession"]["options"]["audioCodecs"], json!(["aac-eld", "opus"]));
        assert_eq!(session["beginSession"]["options"]["videoCodecs"], json!(["hevc", "h264"]));
    }

    #[test]
    fn bytes_are_padded_base64() {
        let commit = Request::PasskeyCommit { round: 1, commitment: vec![0xFB, 0xFF] };
        assert_eq!(request_json(&commit), json!({"passkeyCommit": {"round": 1, "commitment": "+/8="}}));
        assert_eq!(response_json(&Response::PasswordRequired { user: user() })["passwordRequired"]["user"]["picture"], json!("/9j/"));
        assert!(Request::decode(br#"{"passkeyCommit":{"round":1,"commitment":"+/8"}}"#).is_err());
        assert!(Request::decode(br#"{"passkeyCommit":{"round":1,"commitment":"-_8="}}"#).is_err());
    }

    #[test]
    fn rect_shape() {
        let moved = Response::TextInputMoved { state: TextInputState { frame: rect(), caret: None } };
        assert_eq!(
            response_json(&moved),
            json!({"textInputMoved": {"state": {"frame": {"x": 1.0, "y": 2.5, "width": 30.0, "height": 40.0}}}})
        );
        let integral = br#"{"textInputMoved":{"state":{"frame":{"x":1,"y":2,"width":3,"height":4}}}}"#;
        assert!(Response::decode(integral).is_ok());
    }

    #[test]
    fn unknown_fields_and_messages_are_errors() {
        assert!(Request::decode(br#"{"takeControl":{"now":true}}"#).is_err());
        assert!(Request::decode(br#"{"resizeDisplay":{"pixelWidth":1,"pixelHeight":2,"scale":2}}"#).is_err());
        assert!(Request::decode(br#"{"selfDestruct":{}}"#).is_err());
        assert!(Response::decode(br#"{"controller":{"controller":{"other":{"name":"a","id":1}},"showsWindow":true}}"#).is_err());
        let extra = br#"{"hello":{"capabilities":{"computerName":"S","platform":"macos","features":[],"color":"red"}}}"#;
        assert!(Response::decode(extra).is_err());
        assert!(Response::decode(br#"{"codeRejected":{"reason":"late"}}"#).is_err());
    }

    #[test]
    fn exactly_one_member() {
        assert!(Request::decode(br#"{"takeControl":{},"fetchPreview":{}}"#).is_err());
        assert!(Request::decode(br#"{}"#).is_err());
        let value: Value = serde_json::from_str(r#"{"takeControl":{},"fetchPreview":{}}"#).unwrap();
        assert!(serde_json::from_value::<Request>(value).is_err());
    }

    #[test]
    fn missing_fields_and_wrong_types_are_errors() {
        assert!(Request::decode(br#"{"resizeDisplay":{"pixelWidth":1}}"#).is_err());
        assert!(Request::decode(br#"{"resizeDisplay":{"pixelWidth":1.5,"pixelHeight":2}}"#).is_err());
        assert!(Request::decode(br#"{"setFitsContent":{}}"#).is_err());
    }
}
