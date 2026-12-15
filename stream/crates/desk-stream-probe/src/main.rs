//! `desk-stream-probe`: pair with a host, query it, and stream to a file with stage timings.
//!
//! ```text
//! desk-stream-probe pair       --host H [--port P] --pin NNNN [--identity-dir D] [--name N] [--timeout S]
//! desk-stream-probe serverinfo --host H [--port P] [--identity-dir D]
//! desk-stream-probe stream     --host H [--port P] [--identity-dir D] --seconds N --out F
//!                              [--width W] [--height H] [--fps F] [--bitrate KBPS]
//!                              [--codec h264|hevc|av1] [--quit-app]
//! ```
//!
//! Results go to stdout as one JSON object; progress goes to stderr.
#![forbid(unsafe_code)]

use std::collections::HashMap;
use std::fmt::Write as _;
use std::fs;
use std::io::{BufWriter, Write};
use std::path::{Path, PathBuf};
use std::process::ExitCode;
use std::sync::{Arc, Condvar, Mutex};
use std::time::{Duration, Instant};

use desk_stream_proto::identity::ClientIdentity;
use desk_stream_proto::util::{hex_decode, hex_encode};
use desk_stream_proto::Error;
use desk_stream_session::host::{self, HostClient, DEFAULT_HTTP_PORT};
use desk_stream_session::{
    identity, Cancel, Codec, Handler, Session, SessionConfig, StageEvent, Stats, Termination, VideoFrame,
};

fn usage() -> ExitCode {
    eprintln!("{}", include_str!("usage.txt"));
    ExitCode::from(2)
}

struct Args(HashMap<String, String>);

impl Args {
    fn parse(it: impl Iterator<Item = String>) -> Result<Self, String> {
        let mut m = HashMap::new();
        let mut it = it.peekable();
        while let Some(k) = it.next() {
            let key = k.strip_prefix("--").ok_or_else(|| format!("unexpected argument {k}"))?.to_owned();
            let flag = matches!(key.as_str(), "quit-app" | "json");
            let v = if flag { "1".to_owned() } else { it.next().ok_or_else(|| format!("--{key} needs a value"))? };
            m.insert(key, v);
        }
        Ok(Self(m))
    }
    fn get(&self, k: &str) -> Option<&str> {
        self.0.get(k).map(String::as_str)
    }
    fn req(&self, k: &str) -> Result<&str, String> {
        self.get(k).ok_or_else(|| format!("--{k} is required"))
    }
    fn num<T: std::str::FromStr>(&self, k: &str, default: T) -> Result<T, String> {
        self.get(k).map_or(Ok(default), |v| v.parse().map_err(|_| format!("--{k}: bad number {v}")))
    }
}

fn json_str(s: &str) -> String {
    let mut o = String::with_capacity(s.len() + 2);
    o.push('"');
    for c in s.chars() {
        match c {
            '"' => o.push_str("\\\""),
            '\\' => o.push_str("\\\\"),
            c if (c as u32) < 0x20 => {
                let _ = write!(o, "\\u{:04x}", c as u32);
            }
            c => o.push(c),
        }
    }
    o.push('"');
    o
}

fn err_json(e: &Error) -> String {
    format!(
        "{{\"ok\":false,\"error\":{{\"code\":{},\"name\":{},\"message\":{}}}}}",
        e.code().as_i32(),
        json_str(e.code().name()),
        json_str(e.message())
    )
}

fn identity_dir(a: &Args) -> PathBuf {
    a.get("identity-dir").map_or_else(|| PathBuf::from(".desk-stream"), PathBuf::from)
}

fn host_file(dir: &Path, host: &str, port: u16) -> PathBuf {
    let safe: String =
        host.chars().map(|c| if c.is_ascii_alphanumeric() || c == '.' || c == '-' { c } else { '_' }).collect();
    dir.join(format!("host-{safe}-{port}.fingerprint"))
}

fn host_pem_file(dir: &Path, host: &str, port: u16) -> PathBuf {
    host_file(dir, host, port).with_extension("pem")
}

fn load_or_create_identity(dir: &Path) -> Result<ClientIdentity, Error> {
    let (c, k) = (dir.join("client-cert.pem"), dir.join("client-key.pem"));
    if let (Ok(cert), Ok(key)) = (fs::read_to_string(&c), fs::read_to_string(&k)) {
        return ClientIdentity::from_pem(&cert, &key);
    }
    fs::create_dir_all(dir)
        .map_err(|e| Error::new(desk_stream_proto::ErrorCode::Io, format!("{}: {e}", dir.display())))?;
    let id = identity::generate("DeskStream Probe")?;
    let write = |p: &Path, s: &str| {
        fs::write(p, s).map_err(|e| Error::new(desk_stream_proto::ErrorCode::Io, format!("{}: {e}", p.display())))
    };
    write(&c, id.cert_pem())?;
    write(&k, id.key_pem())?;
    restrict(&k);
    Ok(id)
}

#[cfg(unix)]
fn restrict(p: &Path) {
    use std::os::unix::fs::PermissionsExt;
    let _ = fs::set_permissions(p, fs::Permissions::from_mode(0o600));
}
#[cfg(not(unix))]
fn restrict(_: &Path) {}

fn load_paired(a: &Args, host: &str, port: u16) -> Result<(ClientIdentity, [u8; 32]), Error> {
    let dir = identity_dir(a);
    let id = load_or_create_identity(&dir)?;
    let fp_text = fs::read_to_string(host_file(&dir, host, port)).map_err(|_| {
        Error::new(
            desk_stream_proto::ErrorCode::NotPaired,
            format!("no pairing for {host}:{port} in {}; run `pair` first", dir.display()),
        )
    })?;
    let fp: [u8; 32] = hex_decode(fp_text.trim(), 32)?
        .try_into()
        .map_err(|_| Error::malformed("stored fingerprint is not 32 bytes"))?;
    Ok((id, fp))
}

fn cmd_pair(a: &Args) -> Result<String, String> {
    let host = a.req("host")?;
    let port = a.num("port", DEFAULT_HTTP_PORT)?;
    let pin = a.req("pin")?;
    let name = a.get("name").unwrap_or("DeskStream Probe");
    let dir = identity_dir(a);
    let t0 = Instant::now();
    let id = load_or_create_identity(&dir).map_err(|e| err_json(&e))?;
    let t_id = t0.elapsed();
    // --timeout SECS cancels the pairing (including the 5-minute long poll) through the
    // cancellable API, the same path `ds_pair_cancel` takes.
    let timeout: f64 = a.num("timeout", 0.0)?;
    eprintln!("[probe] pairing with {host}:{port}; enter PIN {pin} on the host");
    let cancel = Cancel::new();
    if timeout > 0.0 {
        let c = cancel.clone();
        std::thread::spawn(move || {
            std::thread::sleep(Duration::from_secs_f64(timeout));
            c.cancel();
        });
    }
    let out = host::pair_cancellable(&id, host, port, pin, name, &cancel).map_err(|e| err_json(&e))?;
    let fp = hex_encode(&out.server_fingerprint);
    fs::write(host_file(&dir, host, port), format!("{fp}\n")).map_err(|e| format!("write fingerprint: {e}"))?;
    fs::write(host_pem_file(&dir, host, port), out.server_cert_pem()).map_err(|e| format!("write host PEM: {e}"))?;
    Ok(format!(
        "{{\"ok\":true,\"server_fingerprint\":{},\"https_port\":{},\"identity_ms\":{},\"pair_ms\":{},\"identity_dir\":{}}}",
        json_str(&fp),
        out.https_port,
        t_id.as_millis(),
        t0.elapsed().saturating_sub(t_id).as_millis(),
        json_str(&dir.display().to_string())
    ))
}

fn cmd_serverinfo(a: &Args) -> Result<String, String> {
    let host = a.req("host")?;
    let port = a.num("port", DEFAULT_HTTP_PORT)?;
    let (info, paired) = match load_paired(a, host, port) {
        Ok((id, fp)) => {
            let c = HostClient::new(&id, host, port, 0, fp).map_err(|e| err_json(&e))?;
            (c.serverinfo().map_err(|e| err_json(&e))?, true)
        }
        Err(_) => (host::serverinfo_http(host, port).map_err(|e| err_json(&e))?, false),
    };
    Ok(format!(
        "{{\"ok\":true,\"via\":{},\"hostname\":{},\"appversion\":{},\"gfe_version\":{},\"uniqueid\":{},\"https_port\":{},\"http_port\":{},\"codec_mode_support\":{},\"hevc\":{},\"pair_status\":{},\"current_game\":{},\"state\":{},\"sunshine\":{}}}",
        json_str(if paired { "https" } else { "http" }),
        json_str(&info.hostname),
        json_str(&info.app_version),
        json_str(&info.gfe_version),
        json_str(&info.unique_id),
        info.https_port,
        info.external_port,
        info.codec_mode_support,
        info.supports_hevc(),
        info.pair_status,
        info.current_game,
        json_str(&info.state),
        info.is_sunshine()
    ))
}

#[derive(Default)]
struct ProbeState {
    stages: Vec<StageEvent>,
    stats: Option<Stats>,
    terminated: Option<Termination>,
    aus: u64,
    idrs: u64,
    first_au_idr: Option<bool>,
    write_error: Option<String>,
    max_au: usize,
}

struct ProbeHandler {
    out: Mutex<Option<BufWriter<fs::File>>>,
    state: Mutex<ProbeState>,
    done: Condvar,
}

impl Handler for ProbeHandler {
    fn on_video_au(&self, f: &VideoFrame<'_>) {
        if let Ok(mut s) = self.state.lock() {
            s.aus += 1;
            s.idrs += u64::from(f.is_idr);
            s.first_au_idr.get_or_insert(f.is_idr);
            s.max_au = s.max_au.max(f.data.len());
        }
        if let Ok(mut o) = self.out.lock() {
            if let Some(w) = o.as_mut() {
                if let Err(e) = w.write_all(f.data) {
                    if let Ok(mut s) = self.state.lock() {
                        s.write_error = Some(e.to_string());
                    }
                }
            }
        }
    }
    fn on_stage(&self, e: StageEvent) {
        eprintln!("[probe] stage {:<13} {:>8.1} ms", e.stage.name(), e.elapsed.as_secs_f64() * 1000.0);
        if let Ok(mut s) = self.state.lock() {
            s.stages.push(e);
        }
    }
    fn on_stats(&self, st: &Stats) {
        eprintln!(
            "[probe] t={:>5.1}s fps={:>5.1} {:>7.0} kbit/s pkts={} recovered={} lost_pkts={} frames={} lost_frames={}",
            st.elapsed.as_secs_f64(),
            st.fps,
            st.bitrate_kbps,
            st.packets_received,
            st.packets_recovered,
            st.packets_lost,
            st.frames_delivered,
            st.frames_lost
        );
        if let Ok(mut s) = self.state.lock() {
            s.stats = Some(*st);
        }
    }
    fn on_terminated(&self, r: &Termination) {
        eprintln!("[probe] terminated: {r:?}");
        if let Ok(mut s) = self.state.lock() {
            s.terminated = Some(r.clone());
        }
        self.done.notify_all();
    }
}

fn codec_from(name: &str) -> Result<Codec, String> {
    match name {
        "h264" => Ok(Codec::H264),
        "hevc" | "h265" => Ok(Codec::Hevc),
        "av1" => Ok(Codec::Av1),
        _ => Err(format!("unknown codec {name}")),
    }
}

fn cmd_stream(a: &Args) -> Result<String, String> {
    let host = a.req("host")?;
    let port = a.num("port", DEFAULT_HTTP_PORT)?;
    let seconds: f64 = a.num("seconds", 10.0)?;
    let out_path = a.req("out")?;
    let codec = match a.get("codec") {
        Some(c) => codec_from(c)?,
        None if has_ext(out_path, &["hevc", "h265"]) => Codec::Hevc,
        None if has_ext(out_path, &["av1", "obu"]) => Codec::Av1,
        None => Codec::H264,
    };
    let (id, fp) = load_paired(a, host, port).map_err(|e| err_json(&e))?;
    let mut cfg = SessionConfig::new(host, id, fp);
    cfg.http_port = port;
    cfg.width = a.num("width", 1280)?;
    cfg.height = a.num("height", 720)?;
    cfg.fps = a.num("fps", 60)?;
    cfg.bitrate_kbps = a.num("bitrate", 10_000)?;
    cfg.codecs = vec![codec];
    if let Some(app) = a.get("app-id") {
        cfg.app_id = Some(app.parse().map_err(|_| "--app-id: bad number".to_owned())?);
    }
    let file = fs::File::create(out_path).map_err(|e| format!("create {out_path}: {e}"))?;
    let handler = Arc::new(ProbeHandler {
        out: Mutex::new(Some(BufWriter::with_capacity(1 << 20, file))),
        state: Mutex::default(),
        done: Condvar::new(),
    });
    let mut session = Session::start(cfg, Arc::clone(&handler) as Arc<dyn Handler>).map_err(|e| err_json(&e))?;
    // Stream for `seconds` after the first AU (or until the session ends on its own).
    let deadline_from =
        |s: &ProbeState| s.stages.iter().find(|e| e.stage == desk_stream_session::Stage::FirstAu).map(|e| e.elapsed);
    let wall = Instant::now();
    loop {
        let st = handler.state.lock().map_err(|_| "poisoned")?;
        if st.terminated.is_some() {
            break;
        }
        let first = deadline_from(&st);
        let end = first.map_or(Duration::from_secs_f64(seconds + 15.0), |f| f + Duration::from_secs_f64(seconds));
        if wall.elapsed() >= end {
            break;
        }
        let _ = handler.done.wait_timeout(st, Duration::from_millis(50));
    }
    session.stop(a.get("quit-app").is_some());
    if let Ok(mut o) = handler.out.lock() {
        if let Some(mut w) = o.take() {
            w.flush().map_err(|e| format!("flush: {e}"))?;
        }
    }
    let st = handler.state.lock().map_err(|_| "poisoned")?;
    let mut stages = String::new();
    for (i, e) in st.stages.iter().enumerate() {
        let _ = write!(
            stages,
            "{}{}:{:.1}",
            if i > 0 { "," } else { "" },
            json_str(e.stage.name()),
            e.elapsed.as_secs_f64() * 1000.0
        );
    }
    let s = st.stats.unwrap_or_default();
    let (ok, term) = match &st.terminated {
        Some(Termination::Stopped) => (st.aus > 0, "{\"reason\":\"stopped\"}".to_owned()),
        Some(Termination::HostEnded { reason }) => {
            (st.aus > 0, format!("{{\"reason\":\"host_ended\",\"code\":{reason}}}"))
        }
        Some(Termination::ConnectionLost) => (false, "{\"reason\":\"connection_lost\"}".to_owned()),
        Some(Termination::VideoTimeout) => (false, "{\"reason\":\"video_timeout\"}".to_owned()),
        Some(Termination::Failed(e)) => (false, format!("{{\"reason\":\"failed\",\"error\":{}}}", err_json(e))),
        None => (false, "null".to_owned()),
    };
    let ok = ok && st.write_error.is_none();
    let json = format!(
        "{{\"ok\":{ok},\"codec\":{},\"out\":{},\"stages_ms\":{{{stages}}},\"aus\":{},\"idr_frames\":{},\"first_au_idr\":{},\"max_au_bytes\":{},\
\"stats\":{{\"elapsed_s\":{:.3},\"packets_received\":{},\"packets_invalid\":{},\"packets_recovered\":{},\"packets_lost\":{},\"frames_delivered\":{},\"frames_lost\":{},\"frames_dropped\":{},\"idr_requests\":{},\"rfi_requests\":{},\"au_bytes\":{},\"video_bytes\":{},\"audio_packets\":{},\"avg_fps\":{:.2},\"avg_bitrate_kbps\":{:.0},\"rtt_ms\":{}}},\"termination\":{term}}}",
        json_str(codec.name()),
        json_str(out_path),
        st.aus,
        st.idrs,
        st.first_au_idr.map_or("null".into(), |b| b.to_string()),
        st.max_au,
        s.elapsed.as_secs_f64(),
        s.packets_received,
        s.packets_invalid,
        s.packets_recovered,
        s.packets_lost,
        s.frames_delivered,
        s.frames_lost,
        s.frames_dropped,
        s.idr_requests,
        s.rfi_requests,
        s.au_bytes,
        s.video_bytes,
        s.audio_packets,
        streaming_avg(&st, s.frames_delivered as f64),
        streaming_avg(&st, s.video_bytes as f64 * 8.0 / 1000.0),
        s.rtt_ms,
    );
    if ok {
        Ok(json)
    } else {
        Err(json)
    }
}

fn has_ext(path: &str, exts: &[&str]) -> bool {
    Path::new(path).extension().and_then(|e| e.to_str()).is_some_and(|e| exts.iter().any(|x| e.eq_ignore_ascii_case(x)))
}

/// Average rate over the time from the first AU to the last stats sample.
fn streaming_avg(st: &ProbeState, total: f64) -> f64 {
    let first = st.stages.iter().find(|e| e.stage == desk_stream_session::Stage::FirstAu).map(|e| e.elapsed);
    match (first, st.stats) {
        (Some(f), Some(s)) if s.elapsed > f => total / s.elapsed.saturating_sub(f).as_secs_f64(),
        _ => 0.0,
    }
}

fn main() -> ExitCode {
    let mut argv = std::env::args().skip(1);
    let Some(cmd) = argv.next() else { return usage() };
    let args = match Args::parse(argv) {
        Ok(a) => a,
        Err(e) => {
            eprintln!("error: {e}");
            return usage();
        }
    };
    let r = match cmd.as_str() {
        "pair" => cmd_pair(&args),
        "serverinfo" => cmd_serverinfo(&args),
        "stream" => cmd_stream(&args),
        "-h" | "--help" | "help" => return usage(),
        _ => {
            eprintln!("error: unknown command {cmd}");
            return usage();
        }
    };
    match r {
        Ok(json) => {
            println!("{json}");
            ExitCode::SUCCESS
        }
        Err(msg) => {
            if msg.starts_with('{') {
                println!("{msg}");
            } else {
                eprintln!("error: {msg}");
            }
            ExitCode::FAILURE
        }
    }
}
