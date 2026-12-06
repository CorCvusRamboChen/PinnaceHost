//! One session's video: the stage's pictures as they change, encoded and handed to the session's sender, on a thread of
//! its own. Like the Mac's `ScreenStreamer`, it sends nothing while the screen stands still, re-sends the last picture
//! as a keyframe when asked, and holds pictures back while the network is behind rather than queueing them.

use std::sync::atomic::{AtomicBool, AtomicI64, AtomicUsize, Ordering};
use std::sync::{Arc, LazyLock};
use std::thread::JoinHandle;
use std::time::{Duration, Instant};

use pinnace_core::wire::Channel;
use pinnace_ffi::codec::{
    DisplaySize, Integer, ReceiverReport, StreamQuality, VideoCodec, VideoHeader, encode_video_header,
};
use pinnace_ffi::{Connection, Frame};
use tokio::sync::mpsc;

use crate::capture::{Duplicator, Next, Picture, Stage};
use crate::encode::{VideoEncoder, Wanted};

/// The clock a video packet's `sentAt` is on (section 7): microseconds since the host started.
static EPOCH: LazyLock<Instant> = LazyLock::new(Instant::now);

pub struct Config {
    pub stage: Stage,
    /// What the session named in `sessionReady`.
    pub codec: VideoCodec,
    pub max_bitrate: i64,
    pub max_fps: i64,
    pub video: mpsc::Sender<Frame>,
    pub pending_video: Arc<AtomicUsize>,
    pub connection: Arc<Connection>,
    pub on_quality: Box<dyn Fn(StreamQuality) + Send>,
    pub on_failure: Box<dyn FnOnce(String) + Send>,
}

struct Shared {
    stopped: AtomicBool,
    keyframe: AtomicBool,
    max_bitrate: AtomicI64,
}

pub struct Streamer {
    shared: Arc<Shared>,
    thread: Option<JoinHandle<()>>,
}

impl Drop for Streamer {
    fn drop(&mut self) {
        self.shared.stopped.store(true, Ordering::Relaxed);
    }
}

pub fn start(config: Config) -> Streamer {
    let shared = Arc::new(Shared {
        stopped: AtomicBool::new(false),
        keyframe: AtomicBool::new(true),
        max_bitrate: AtomicI64::new(config.max_bitrate),
    });
    let thread = std::thread::Builder::new()
        .name("pinnace-stream".into())
        .spawn({
            let shared = Arc::clone(&shared);
            move || run(config, &shared)
        })
        .expect("a thread for the stream");
    Streamer { shared, thread: Some(thread) }
}

impl Streamer {
    pub fn request_keyframe(&self) {
        self.shared.keyframe.store(true, Ordering::Relaxed);
    }

    /// Follows the most the phone now allows.
    pub fn set_max_bitrate(&self, bitrate: i64) {
        self.shared.max_bitrate.store(bitrate, Ordering::Relaxed);
    }

    /// The phone's report of how video arrived. The bitrate keeps to `SessionOptions.maxBitrate` for now; following
    /// the link, as the Mac's streamer does, is still to come: the GPU's encoder can change its bitrate without a
    /// keyframe, so it needs only the policy.
    pub fn report(&self, report: &ReceiverReport) {
        log::trace!(
            "Report: {} bytes in {} ms, queue {} ms, capacity {:?}",
            report.bytes.0,
            report.milliseconds.0,
            report.queue_delay.0,
            report.capacity.map(|capacity| capacity.0)
        );
    }

    /// Tells the thread to end, without waiting for it: it may be waiting for room in the video queue, which ends once
    /// the session lets go of it.
    pub fn stop(mut self) {
        self.shared.stopped.store(true, Ordering::Relaxed);
        drop(self.thread.take());
    }
}

fn run(config: Config, shared: &Shared) {
    let stage = config.stage;
    let mut max_bitrate = shared.max_bitrate.load(Ordering::Relaxed);
    let wanted = Wanted {
        codec: config.codec,
        monitor: (stage.width, stage.height),
        fps: config.max_fps,
        max_bitrate,
    };
    let mut encoder = match VideoEncoder::open(&wanted) {
        Ok(encoder) => encoder,
        Err(error) => return (config.on_failure)(format!("the {:?} encoder won't start: {error}", config.codec)),
    };
    let (width, height) = encoder.size();
    let fps = i64::from(encoder.fps());
    let interval = Duration::from_secs_f64(1.0 / fps as f64);
    let quality = |bitrate: u32| StreamQuality {
        bitrate: Integer(i64::from(bitrate)),
        fps: Integer(fps),
        full_chroma: false,
        scale: 1.0,
        hdr: false,
        size: DisplaySize { width: Integer(width as i64), height: Integer(height as i64) },
    };
    log::info!(
        "Streaming {}x{} at {}x{}, {} fps, {} kbps, {}",
        stage.width,
        stage.height,
        width,
        height,
        fps,
        encoder.bitrate() / 1000,
        encoder.describe()
    );
    (config.on_quality)(quality(encoder.bitrate()));

    let mut picture = encoder.picture();
    let mut has_picture = false;
    // A new picture came that hasn't been encoded yet.
    let mut dirty = false;
    let mut duplicator: Option<Duplicator> = None;
    let mut unavailable_since: Option<Instant> = None;
    let mut next_due = Instant::now();
    let mut sequence: u32 = 0;
    let mut sent = (Instant::now(), 0usize, 0u32);

    while !shared.stopped.load(Ordering::Relaxed) {
        let Some(screen) = duplicator.as_mut() else {
            match Duplicator::new(stage) {
                Ok(new) => {
                    duplicator = Some(new);
                    unavailable_since = None;
                    // A duplication gives nothing until the screen changes, so the opening picture is a screenshot,
                    // taken after the duplication began so that no change falls between the two. The phone gets it as
                    // a keyframe.
                    if let Some(bgra) = crate::preview::grab(stage, width as u32, height as u32) {
                        picture.fill(&Picture { bgra: &bgra, pitch: width * 4, width, height });
                        has_picture = true;
                        dirty = true;
                    }
                    shared.keyframe.store(true, Ordering::Relaxed);
                }
                Err(error) => {
                    // The secure desktop (UAC, the lock screen) can't be captured; it ends, and the picture comes back.
                    if unavailable_since.is_none() {
                        log::info!("The screen can't be captured for now: {error}");
                        unavailable_since = Some(Instant::now());
                    }
                    std::thread::sleep(Duration::from_millis(250));
                }
            }
            continue;
        };

        let now = Instant::now();
        let wait = if dirty { next_due.saturating_duration_since(now) } else { interval.max(Duration::from_millis(50)) };
        match screen.next(wait.as_millis().clamp(1, 100) as u32, |next| match next {
            Next::Picture(captured) => {
                picture.fill(&captured);
                true
            }
            Next::Unchanged => false,
        }) {
            Ok(true) => {
                has_picture = true;
                dirty = true;
            }
            Ok(false) => {}
            Err(error) => {
                log::info!("Screen capture restarts: {error}");
                duplicator = None;
                continue;
            }
        }

        let latest_max = shared.max_bitrate.load(Ordering::Relaxed);
        if latest_max != max_bitrate {
            max_bitrate = latest_max;
            let before = encoder.bitrate();
            match encoder.set_max_bitrate(max_bitrate) {
                Ok(keyframe) => {
                    if keyframe {
                        shared.keyframe.store(true, Ordering::Relaxed);
                    }
                    if encoder.bitrate() != before {
                        log::info!("Bitrate {} kbps, as the phone allows {max_bitrate} bps", encoder.bitrate() / 1000);
                        (config.on_quality)(quality(encoder.bitrate()));
                    }
                }
                Err(error) => log::error!("The encoder won't follow {max_bitrate} bps: {error}"),
            }
        }

        let wants_keyframe = shared.keyframe.load(Ordering::Relaxed);
        if !has_picture || !(dirty || wants_keyframe) || Instant::now() < next_due {
            continue;
        }
        // The network is behind: hold this picture back, and send the newest once it catches up.
        let backlog = config.pending_video.load(Ordering::Relaxed) + config.connection.video_backlog() as usize;
        if backlog >= (256usize << 10).max(encoder.bitrate() as usize / 32) {
            std::thread::sleep(Duration::from_millis(4));
            continue;
        }

        let keyframe = shared.keyframe.swap(false, Ordering::Relaxed);
        dirty = false;
        next_due = Instant::now() + interval;
        let encoded = match encoder.encode(&picture, keyframe) {
            Ok(Some(encoded)) => encoded,
            Ok(None) => {
                if keyframe {
                    shared.keyframe.store(true, Ordering::Relaxed);
                }
                continue;
            }
            Err(error) => return (config.on_failure)(format!("encoding failed: {error}")),
        };
        // Each app checks a packet's units itself (section 7), this one too before it sends its own.
        if crate::encode::units(&encoded.units).is_none() {
            return (config.on_failure)("the encoder wrote units that don't parse".into());
        }
        let header = VideoHeader {
            keyframe: encoded.keyframe,
            sequence,
            sent_at: EPOCH.elapsed().as_micros() as u64,
        };
        sequence = sequence.wrapping_add(1);
        let mut payload = encode_video_header(header);
        payload.extend_from_slice(&encoded.units);
        let length = payload.len();
        config.pending_video.fetch_add(length, Ordering::Relaxed);
        if config.video.blocking_send(Frame { channel: Channel::Video, payload, took_us: 0 }).is_err() {
            // The session is gone.
            return;
        }
        sent.1 += length;
        sent.2 += 1;
        if sent.0.elapsed() >= Duration::from_secs(10) {
            let seconds = sent.0.elapsed().as_secs_f64();
            log::info!(
                "Sent {:.0} kbps in {:.1} fps",
                sent.1 as f64 * 8.0 / seconds / 1000.0,
                f64::from(sent.2) / seconds
            );
            sent = (Instant::now(), 0, 0);
        }
    }
}
