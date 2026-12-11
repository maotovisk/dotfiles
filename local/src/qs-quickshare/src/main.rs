//! qs-quickshare — Quick Share bridge for the Quickshell bar.
//!
//! Runs rqs_lib (receiver always on, discovery on demand) and speaks one JSON
//! object per line: commands on stdin, events on stdout. Logs go to stderr
//! (RUST_LOG, default "warn"). Exits when stdin closes, so the shell owning
//! the process is the only lifetime that matters.
//!
//! Events (stdout):
//!   {"ev":"ready","name","port","visibility","download"}
//!   {"ev":"visibility","value":"visible|hidden|temporary"}
//!   {"ev":"discovery","on":bool}
//!   {"ev":"device","id","name","kind","ip","port"}      kind: phone|tablet|laptop|unknown
//!   {"ev":"device_gone","id"}
//!   {"ev":"transfer","id","dir":"in|out","state","from","device","pin",
//!        "kind":"files|text|url|wifi","files":[..],"preview","text","ssid","password",
//!        "total","done", "paths":[..] (inbound files, once finished: where they were saved)}
//!     state: connecting|consent|waiting|receiving|sending|finished|rejected|cancelled|disconnected
//!   {"ev":"error","msg"}
//!
//! Commands (stdin):
//!   {"cmd":"accept","id"} {"cmd":"decline","id"} {"cmd":"cancel","id"}
//!   {"cmd":"discover","on":bool}
//!   {"cmd":"visibility","value":"visible|hidden|temporary"}
//!   {"cmd":"send","to":"ip:port","name","files":["/abs/path",..]}
//!   {"cmd":"send_text","to","name","text","url":bool}
//!   {"cmd":"download_dir","path":"/dir"|null}
//!   {"cmd":"quit"}

use std::collections::HashMap;
use std::io::Write;
use std::path::PathBuf;
use std::time::{Duration, Instant};

use anyhow::Context;
use rqs_lib::channel::{ChannelMessage, Message, MessageClient, TransferAction, TransferKind};
use rqs_lib::hdl::info::{TransferPayload, TransferPayloadKind};
use rqs_lib::{DeviceType, EndpointInfo, OutboundPayload, RQS, SendInfo, TextPayloadType, TransferState, Visibility};
use serde::Deserialize;
use serde_json::{Value, json};
use tokio::io::{AsyncBufReadExt, BufReader};
use tokio::sync::broadcast;
use tokio::task::JoinHandle;

/// Progress events are throttled to this rate per transfer; state changes always pass.
const PROGRESS_EVERY: Duration = Duration::from_millis(120);

#[derive(Deserialize)]
#[serde(tag = "cmd", rename_all = "snake_case")]
enum Cmd {
    Accept { id: String },
    Decline { id: String },
    Cancel { id: String },
    Discover { on: bool },
    Visibility { value: String },
    Send { to: String, name: String, files: Vec<String> },
    SendText { to: String, name: String, text: String, #[serde(default)] url: bool },
    DownloadDir { path: Option<String> },
    Quit,
}

fn emit(v: Value) {
    let mut out = std::io::stdout().lock();
    // a closed stdout means the shell is gone; stdin EOF will end us shortly
    let _ = writeln!(out, "{v}");
    let _ = out.flush();
}

fn error(msg: impl std::fmt::Display) {
    emit(json!({ "ev": "error", "msg": msg.to_string() }));
}

fn device_kind(t: &DeviceType) -> &'static str {
    match t {
        DeviceType::Phone => "phone",
        DeviceType::Tablet => "tablet",
        DeviceType::Laptop => "laptop",
        DeviceType::Unknown => "unknown",
    }
}

fn vis_name(v: Visibility) -> &'static str {
    match v {
        Visibility::Visible => "visible",
        Visibility::Invisible => "hidden",
        Visibility::Temporarily => "temporary",
    }
}

fn parse_vis(s: &str) -> Option<Visibility> {
    match s {
        "visible" => Some(Visibility::Visible),
        "hidden" => Some(Visibility::Invisible),
        "temporary" => Some(Visibility::Temporarily),
        _ => None,
    }
}

fn state_name(s: &TransferState) -> &'static str {
    use TransferState::*;
    match s {
        WaitingForUserConsent => "consent",
        SentIntroduction => "waiting", // outbound: waiting for the other side to accept
        ReceivingFiles => "receiving",
        SendingFiles => "sending",
        Finished => "finished",
        Rejected => "rejected",
        Cancelled => "cancelled",
        Disconnected => "disconnected",
        _ => "connecting",
    }
}

fn transfer_json(id: &str, c: &MessageClient) -> Value {
    let state = c.state.as_ref().map(state_name).unwrap_or("connecting");
    let mut v = json!({
        "ev": "transfer",
        "id": id,
        "dir": if c.kind == TransferKind::Inbound { "in" } else { "out" },
        "state": state,
    });
    let Some(m) = &c.metadata else { return v };
    let o = v.as_object_mut().unwrap();

    if let Some(src) = &m.source {
        o.insert("from".into(), json!(src.name));
        o.insert("device".into(), json!(device_kind(&src.device_type)));
    }
    if let Some(pin) = &m.pin_code {
        o.insert("pin".into(), json!(pin));
    }
    o.insert("kind".into(), json!(match m.payload_kind {
        TransferPayloadKind::Files => "files",
        TransferPayloadKind::Text => "text",
        TransferPayloadKind::Url => "url",
        TransferPayloadKind::WiFi => "wifi",
    }));
    if let Some(p) = &m.payload_preview {
        o.insert("preview".into(), json!(p));
    }
    match &m.payload {
        Some(TransferPayload::Files(f)) => { o.insert("files".into(), json!(f)); }
        Some(TransferPayload::Text(t)) | Some(TransferPayload::Url(t)) => { o.insert("text".into(), json!(t)); }
        Some(TransferPayload::Wifi { ssid, password, .. }) => {
            o.insert("ssid".into(), json!(ssid));
            o.insert("password".into(), json!(password));
        }
        None => {}
    }
    o.insert("total".into(), json!(m.total_bytes));
    o.insert("done".into(), json!(m.ack_bytes));
    v
}

/// Forwards transfer updates from the lib's broadcast channel to stdout.
async fn pump_transfers(mut rx: broadcast::Receiver<ChannelMessage>) {
    // id → (last state sent, when)
    let mut last: HashMap<String, (&'static str, Instant)> = HashMap::new();
    loop {
        let msg = match rx.recv().await {
            Ok(m) => m,
            // progress spam can overrun the channel; the newest messages survive
            Err(broadcast::error::RecvError::Lagged(_)) => continue,
            Err(broadcast::error::RecvError::Closed) => break,
        };
        let Message::Client(c) = &msg.msg else { continue }; // our own Lib commands echo here
        let state = c.state.as_ref().map(state_name).unwrap_or("connecting");
        let now = Instant::now();
        let progress = matches!(state, "receiving" | "sending");
        if let Some((s, t)) = last.get(&msg.id) {
            if progress && *s == state && now.duration_since(*t) < PROGRESS_EVERY {
                continue;
            }
        }
        if matches!(state, "finished" | "rejected" | "cancelled" | "disconnected") {
            last.remove(&msg.id);
        } else {
            last.insert(msg.id.clone(), (state, now));
        }
        let mut v = transfer_json(&msg.id, c);
        if state == "finished" && c.kind == TransferKind::Inbound {
            if let Some(TransferPayload::Files(names)) = c.metadata.as_ref().and_then(|m| m.payload.as_ref()) {
                let dir = rqs_lib::utils::get_download_dir();
                let paths: Vec<String> = names.iter().map(|n| saved_path(&dir, n).to_string_lossy().into_owned()).collect();
                v["paths"] = json!(paths);
            }
        }
        emit(v);
    }
}

async fn pump_discovery(mut rx: broadcast::Receiver<EndpointInfo>) {
    loop {
        let ei = match rx.recv().await {
            Ok(e) => e,
            Err(broadcast::error::RecvError::Lagged(_)) => continue,
            Err(broadcast::error::RecvError::Closed) => break,
        };
        if ei.present.is_none() {
            emit(json!({ "ev": "device_gone", "id": ei.id }));
        } else {
            emit(json!({
                "ev": "device",
                "id": ei.id,
                "name": ei.name.unwrap_or_else(|| "Dispositivo".into()),
                "kind": ei.rtype.as_ref().map(device_kind).unwrap_or("unknown"),
                "ip": ei.ip,
                "port": ei.port,
            }));
        }
    }
}

/// Where rqs_lib actually wrote `name`. On a clash it saves "stem (n).ext"
/// with the first free n, and only reports the original name — so look at
/// the same candidates and take the most recently written one.
fn saved_path(dir: &std::path::Path, name: &str) -> PathBuf {
    let base = PathBuf::from(name);
    let stem = base.file_stem().and_then(|s| s.to_str()).unwrap_or(name).to_string();
    let ext = base.extension().and_then(|e| e.to_str()).map(|e| format!(".{e}")).unwrap_or_default();
    let mtime = |p: &PathBuf| std::fs::metadata(p).and_then(|m| m.modified()).ok();

    let mut best = dir.join(name);
    let mut best_t = mtime(&best);
    for n in 1..10_000 {
        let p = dir.join(format!("{stem} ({n}){ext}"));
        let Some(t) = mtime(&p) else { break };
        if best_t.is_none_or(|b| t > b) {
            best = p;
            best_t = Some(t);
        }
    }
    best
}

fn strip_uri(p: &str) -> String {
    p.strip_prefix("file://").unwrap_or(p).to_string()
}

struct Args {
    name: Option<String>,
    download: Option<PathBuf>,
    port: Option<u32>,
    visibility: Visibility,
}

fn parse_args() -> anyhow::Result<Args> {
    let mut a = Args { name: None, download: None, port: None, visibility: Visibility::Visible };
    let mut it = std::env::args().skip(1);
    while let Some(arg) = it.next() {
        let mut val = || it.next().with_context(|| format!("{arg} needs a value"));
        match arg.as_str() {
            "--name" => a.name = Some(val()?),
            "--download" => a.download = Some(PathBuf::from(val()?)),
            "--port" => a.port = Some(val()?.parse().context("--port")?),
            "--visibility" => {
                let v = val()?;
                a.visibility = parse_vis(&v).with_context(|| format!("bad visibility {v}"))?;
            }
            "-h" | "--help" => {
                eprintln!("qs-quickshare [--name N] [--download DIR] [--port P] [--visibility visible|hidden|temporary]");
                std::process::exit(0);
            }
            other => anyhow::bail!("unknown argument {other}"),
        }
    }
    Ok(a)
}

#[tokio::main]
async fn main() -> anyhow::Result<()> {
    tracing_subscriber::fmt()
        .with_writer(std::io::stderr)
        .with_env_filter(
            tracing_subscriber::EnvFilter::try_from_default_env()
                .unwrap_or_else(|_| "warn,mdns_sd=error,bluez_async=error,btleplug=error".into()),
        )
        .init();

    let args = parse_args()?;
    let vis = args.visibility;
    let mut rqs = RQS::new(vis, args.port, args.download, args.name);

    let transfers = tokio::spawn(pump_transfers(rqs.message_sender.subscribe()));
    let (send_tx, _ble) = rqs.run().await.context("starting Quick Share service")?;

    emit(json!({
        "ev": "ready",
        "name": rqs.get_device_name(),
        "port": rqs.port_number,
        "visibility": vis_name(vis),
        "download": rqs_lib::utils::get_download_dir(),
    }));

    let mut discovery: Option<JoinHandle<()>> = None;
    let mut lines = BufReader::new(tokio::io::stdin()).lines();
    let mut sigterm = tokio::signal::unix::signal(tokio::signal::unix::SignalKind::terminate())?;

    loop {
        let line = tokio::select! {
            l = lines.next_line() => match l {
                Ok(Some(l)) => l,
                _ => break, // stdin closed: the shell went away
            },
            _ = tokio::signal::ctrl_c() => break,
            _ = sigterm.recv() => break,
        };
        let line = line.trim();
        if line.is_empty() {
            continue;
        }
        let cmd: Cmd = match serde_json::from_str(line) {
            Ok(c) => c,
            Err(e) => {
                error(format!("bad command: {e}"));
                continue;
            }
        };

        let action = |id: String, action: TransferAction| {
            let _ = rqs.message_sender.send(ChannelMessage { id, msg: Message::Lib { action } });
        };

        match cmd {
            Cmd::Accept { id } => action(id, TransferAction::ConsentAccept),
            Cmd::Decline { id } => action(id, TransferAction::ConsentDecline),
            Cmd::Cancel { id } => action(id, TransferAction::TransferCancel),
            Cmd::Discover { on } => {
                if on && discovery.is_none() {
                    let (tx, rx) = broadcast::channel(32);
                    match rqs.discovery(tx) {
                        Ok(()) => {
                            discovery = Some(tokio::spawn(pump_discovery(rx)));
                            emit(json!({ "ev": "discovery", "on": true }));
                        }
                        Err(e) => error(format!("discovery: {e:#}")),
                    }
                } else if !on {
                    rqs.stop_discovery();
                    if let Some(h) = discovery.take() {
                        h.abort();
                    }
                    emit(json!({ "ev": "discovery", "on": false }));
                }
            }
            Cmd::Visibility { value } => match parse_vis(&value) {
                Some(v) => {
                    rqs.change_visibility(v);
                    emit(json!({ "ev": "visibility", "value": vis_name(v) }));
                }
                None => error(format!("bad visibility {value}")),
            },
            Cmd::Send { to, name, files } => {
                let files: Vec<String> = files.iter().map(|f| strip_uri(f)).collect();
                if let Some(bad) = files.iter().find(|f| !std::path::Path::new(f).is_file()) {
                    error(format!("not a file: {bad}"));
                    continue;
                }
                let si = SendInfo { id: to.clone(), name, addr: to, ob: OutboundPayload::Files(files) };
                if let Err(e) = send_tx.send(si).await {
                    error(format!("send: {e}"));
                }
            }
            Cmd::SendText { to, name, text, url } => {
                let text_type = if url { TextPayloadType::Url } else { TextPayloadType::Text };
                let si = SendInfo { id: to.clone(), name, addr: to, ob: OutboundPayload::Text { text, text_type } };
                if let Err(e) = send_tx.send(si).await {
                    error(format!("send: {e}"));
                }
            }
            Cmd::DownloadDir { path } => {
                rqs.set_download_path(path.map(PathBuf::from));
                emit(json!({ "ev": "download", "path": rqs_lib::utils::get_download_dir() }));
            }
            Cmd::Quit => break,
        }
    }

    if let Some(h) = discovery.take() {
        h.abort();
    }
    // stop() waits on the lib's tasks; don't let a stuck socket hold up exit
    let _ = tokio::time::timeout(Duration::from_secs(2), rqs.stop()).await;
    transfers.abort();
    // Exit outright: dropping the runtime would wait on tokio's blocking stdin
    // reader, which never returns while the pipe is open (SIGTERM case) — the
    // process would linger half-stopped, with no listener, looking alive.
    std::process::exit(0)
}
