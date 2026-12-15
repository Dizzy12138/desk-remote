//! nvhttp XML documents: `serverinfo`, `applist`, `launch`/`resume`/`cancel` ([01 §2, §6]).

use crate::error::{Error, ErrorCode, Result};
use crate::util::{build_query, hex_encode};

/// Largest XML document accepted.
pub const MAX_XML_LEN: usize = 1024 * 1024;
/// Largest app list accepted.
pub const MAX_APPS: usize = 4096;

/// A parsed `<root>` document: status attributes plus the child elements' text, in order.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct XmlRoot {
    /// `status_code` attribute (may be negative).
    pub status_code: i64,
    /// `status_message` attribute, if any.
    pub status_message: Option<String>,
    /// Direct children `(name, text)`.
    pub fields: Vec<(String, String)>,
    /// `App` children as field lists (applist only).
    pub apps: Vec<Vec<(String, String)>>,
}

impl XmlRoot {
    /// First child element's text by name.
    pub fn field(&self, name: &str) -> Option<&str> {
        self.fields.iter().find(|(k, _)| k == name).map(|(_, v)| v.as_str())
    }

    /// Turns a non-200 status into an error with a code that matches its meaning ([07 §5.1]).
    pub fn check_status(&self, what: &str) -> Result<()> {
        if self.status_code == 200 {
            return Ok(());
        }
        let msg = self.status_message.clone().unwrap_or_default();
        let code = match self.status_code {
            401 => ErrorCode::NotPaired,
            409 => ErrorCode::Busy,
            408 => ErrorCode::Timeout,
            _ => ErrorCode::HostError,
        };
        Err(Error::new(code, format!("{what}: host status {} {msg}", self.status_code)))
    }
}

fn child_text(node: roxmltree::Node<'_, '_>) -> String {
    node.children().filter(roxmltree::Node::is_text).filter_map(|t| t.text()).collect::<String>().trim().to_owned()
}

/// Parses an nvhttp XML body.
pub fn parse_root(body: &[u8]) -> Result<XmlRoot> {
    if body.len() > MAX_XML_LEN {
        return Err(Error::too_large("XML document too large"));
    }
    let text = std::str::from_utf8(body).map_err(|_| Error::malformed("XML is not UTF-8"))?;
    let opts = roxmltree::ParsingOptions { allow_dtd: false, nodes_limit: 200_000 };
    let doc = roxmltree::Document::parse_with_options(text, opts)
        .map_err(|e| Error::malformed(format!("XML parse error: {e}")))?;
    let root = doc.root_element();
    if root.tag_name().name() != "root" {
        return Err(Error::malformed("XML root element is not <root>"));
    }
    let status_code = root
        .attribute("status_code")
        .ok_or_else(|| Error::malformed("XML: missing status_code"))?
        .trim()
        .parse::<i64>()
        .map_err(|_| Error::malformed("XML: bad status_code"))?;
    let status_message = root.attribute("status_message").map(str::to_owned);
    let mut fields = Vec::new();
    let mut apps = Vec::new();
    for child in root.children().filter(roxmltree::Node::is_element) {
        let name = child.tag_name().name();
        if name == "App" {
            if apps.len() >= MAX_APPS {
                return Err(Error::too_large("too many apps"));
            }
            apps.push(
                child
                    .children()
                    .filter(roxmltree::Node::is_element)
                    .map(|n| (n.tag_name().name().to_owned(), child_text(n)))
                    .collect(),
            );
        } else {
            fields.push((name.to_owned(), child_text(child)));
        }
    }
    Ok(XmlRoot { status_code, status_message, fields, apps })
}

/// `serverinfo` ([01 §2.2]).
#[derive(Debug, Clone, PartialEq, Eq, Default)]
pub struct ServerInfo {
    /// `hostname`.
    pub hostname: String,
    /// `appversion` (e.g. `7.1.431.-1`).
    pub app_version: String,
    /// `GfeVersion`.
    pub gfe_version: String,
    /// Server UUID.
    pub unique_id: String,
    /// HTTPS port.
    pub https_port: u16,
    /// HTTP port.
    pub external_port: u16,
    /// `MaxLumaPixelsHEVC` (non-zero → HEVC available).
    pub max_luma_pixels_hevc: u64,
    /// `ServerCodecModeSupport` bit mask (see [`codec_mode`]).
    pub codec_mode_support: u32,
    /// `PairStatus` (meaningful over HTTPS only).
    pub pair_status: bool,
    /// `currentgame` (0 = none).
    pub current_game: u32,
    /// `state`.
    pub state: String,
    /// `mac` (placeholder over HTTP).
    pub mac: String,
    /// `LocalIP`.
    pub local_ip: String,
}

/// `ServerCodecModeSupport` bits, settled by observation (resolutions.md R-1).
pub mod codec_mode {
    /// H.264 (always set).
    pub const H264: u32 = 0x0000_0001;
    /// HEVC Main.
    pub const HEVC: u32 = 0x0000_0100;
    // HEVC Main10 / AV1 bits are not yet observed (resolutions.md R-1); deliberately absent.
    /// H.264 High 4:4:4.
    pub const H264_HIGH8_444: u32 = 0x0004_0000;
    /// HEVC RExt 8-bit 4:4:4.
    pub const HEVC_REXT8_444: u32 = 0x0008_0000;
}

fn num<T: std::str::FromStr + Default>(root: &XmlRoot, name: &str) -> T {
    root.field(name).and_then(|v| v.trim().parse().ok()).unwrap_or_default()
}

impl ServerInfo {
    /// Parses a `serverinfo` body.
    pub fn parse(body: &[u8]) -> Result<Self> {
        let root = parse_root(body)?;
        root.check_status("serverinfo")?;
        let s = |n: &str| root.field(n).unwrap_or_default().to_owned();
        Ok(Self {
            hostname: s("hostname"),
            app_version: s("appversion"),
            gfe_version: s("GfeVersion"),
            unique_id: s("uniqueid"),
            https_port: num(&root, "HttpsPort"),
            external_port: num(&root, "ExternalPort"),
            max_luma_pixels_hevc: num(&root, "MaxLumaPixelsHEVC"),
            codec_mode_support: num(&root, "ServerCodecModeSupport"),
            pair_status: root.field("PairStatus") == Some("1"),
            current_game: num(&root, "currentgame"),
            state: s("state"),
            mac: s("mac"),
            local_ip: s("LocalIP"),
        })
    }

    /// Whether the host advertises HEVC.
    pub fn supports_hevc(&self) -> bool {
        self.max_luma_pixels_hevc > 0 || self.codec_mode_support & codec_mode::HEVC != 0
    }

    /// Whether the host reports itself as Sunshine (negative 4th version component).
    pub fn is_sunshine(&self) -> bool {
        self.app_version.rsplit('.').next().is_some_and(|c| c.starts_with('-'))
    }
}

/// One `applist` entry.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct App {
    /// Opaque id.
    pub id: u32,
    /// Title.
    pub title: String,
    /// HDR-capable host.
    pub hdr_supported: bool,
}

/// Parses `applist`.
pub fn parse_applist(body: &[u8]) -> Result<Vec<App>> {
    let root = parse_root(body)?;
    root.check_status("applist")?;
    root.apps
        .iter()
        .map(|fields| {
            let get = |n: &str| fields.iter().find(|(k, _)| k == n).map(|(_, v)| v.as_str());
            Ok(App {
                id: get("ID").and_then(|v| v.parse().ok()).ok_or_else(|| Error::malformed("applist: bad ID"))?,
                title: get("AppTitle").unwrap_or_default().to_owned(),
                hdr_supported: get("IsHdrSupported") == Some("1"),
            })
        })
        .collect()
}

/// Parameters for `/launch` and `/resume` ([01 §6.3]).
#[derive(Debug, Clone)]
pub struct LaunchParams {
    /// App id (ignored by `/resume`).
    pub app_id: u32,
    /// Fresh random session key.
    pub ri_key: [u8; 16],
    /// Random key id.
    pub ri_key_id: i32,
    /// Display mode width, height, fps.
    pub mode: (u32, u32, u32),
    /// Play audio on the host too.
    pub local_audio: bool,
    /// Allow the host to change its display mode.
    pub sops: bool,
    /// Request host HDR.
    pub hdr: bool,
    /// Low 16 bits channel count, high 16 bits channel mask.
    pub surround_audio_info: u32,
    /// Client unique id.
    pub unique_id: String,
}

impl LaunchParams {
    /// Builds the query for `/launch` (`resume = false`) or `/resume`.
    pub fn query(&self, resume: bool) -> String {
        let app_id = self.app_id.to_string();
        let ri_key = hex_encode(&self.ri_key);
        let ri_key_id = self.ri_key_id.to_string();
        let mode = format!("{}x{}x{}", self.mode.0, self.mode.1, self.mode.2);
        let surround = self.surround_audio_info.to_string();
        let mut params: Vec<(&str, &str)> = vec![("uniqueid", &self.unique_id)];
        if !resume {
            params.push(("appid", &app_id));
        }
        params.extend_from_slice(&[
            ("mode", mode.as_str()),
            ("additionalStates", "1"),
            ("sops", if self.sops { "1" } else { "0" }),
            ("rikey", &ri_key),
            ("rikeyid", &ri_key_id),
            ("localAudioPlayMode", if self.local_audio { "1" } else { "0" }),
            ("surroundAudioInfo", &surround),
            ("hdrMode", if self.hdr { "1" } else { "0" }),
            ("corever", "1"),
        ]);
        build_query(if resume { "/resume" } else { "/launch" }, &params)
    }
}

/// Result of `/launch` or `/resume`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct LaunchResult {
    /// `sessionUrl0`, e.g. `rtspenc://127.0.0.1:48010`.
    pub session_url: String,
}

/// Parsed RTSP URL from `sessionUrl0`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct RtspUrl {
    /// `true` for `rtspenc://`.
    pub encrypted: bool,
    /// Host part (brackets stripped for IPv6).
    pub host: String,
    /// Port.
    pub port: u16,
}

/// Parses a `/launch` or `/resume` response.
pub fn parse_launch(body: &[u8]) -> Result<LaunchResult> {
    let root = parse_root(body)?;
    if root.status_code == 400 && root.status_message.as_deref().is_some_and(|m| m.contains("already running")) {
        return Err(Error::new(ErrorCode::Busy, "an app is already running on this host"));
    }
    root.check_status("launch")?;
    let url = root.field("sessionUrl0").ok_or_else(|| Error::malformed("launch: no sessionUrl0"))?;
    Ok(LaunchResult { session_url: url.to_owned() })
}

/// Parses `rtsp://host:port` or `rtspenc://[v6]:port`.
pub fn parse_rtsp_url(url: &str) -> Result<RtspUrl> {
    let (encrypted, rest) = if let Some(r) = url.strip_prefix("rtspenc://") {
        (true, r)
    } else if let Some(r) = url.strip_prefix("rtsp://") {
        (false, r)
    } else {
        return Err(Error::malformed("unknown RTSP URL scheme"));
    };
    let authority = rest.split('/').next().unwrap_or_default();
    let (host, port) = if let Some(v6) = authority.strip_prefix('[') {
        let (h, p) = v6.split_once(']').ok_or_else(|| Error::malformed("bad IPv6 RTSP URL"))?;
        (h, p.strip_prefix(':').unwrap_or("48010"))
    } else {
        match authority.rsplit_once(':') {
            Some((h, p)) => (h, p),
            None => (authority, "48010"),
        }
    };
    let port = port.parse().map_err(|_| Error::malformed("bad RTSP port"))?;
    if host.is_empty() {
        return Err(Error::malformed("empty RTSP host"));
    }
    Ok(RtspUrl { encrypted, host: host.to_owned(), port })
}

/// Parses a `/cancel` response.
pub fn parse_cancel(body: &[u8]) -> Result<bool> {
    let root = parse_root(body)?;
    root.check_status("cancel")?;
    Ok(root.field("cancel") == Some("1"))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn serverinfo() {
        let xml = br#"<?xml version="1.0" encoding="utf-8"?>
<root status_code="200"><hostname>h</hostname><appversion>7.1.431.-1</appversion><HttpsPort>47984</HttpsPort>
<MaxLumaPixelsHEVC>0</MaxLumaPixelsHEVC><ServerCodecModeSupport>262145</ServerCodecModeSupport><PairStatus>0</PairStatus>
<currentgame>0</currentgame><state>SUNSHINE_SERVER_FREE</state></root>"#;
        let s = ServerInfo::parse(xml).unwrap();
        assert_eq!(s.https_port, 47984);
        assert!(s.is_sunshine());
        assert!(!s.supports_hevc());
        assert_eq!(s.codec_mode_support, 262_145);
    }

    #[test]
    fn status_errors() {
        let e = ServerInfo::parse(br#"<root status_code="401" status_message="no"/>"#).unwrap_err();
        assert_eq!(e.code(), ErrorCode::NotPaired);
        assert!(parse_root(b"<x/>").is_err());
        assert!(parse_root(b"<root/>").is_err());
        assert!(parse_root(b"<!DOCTYPE x [<!ENTITY a 'b'>]><root status_code='1'/>").is_err());
    }

    #[test]
    fn applist_and_launch() {
        let apps = parse_applist(
            b"<root status_code=\"200\"><App><IsHdrSupported>0</IsHdrSupported><AppTitle>Desktop</AppTitle><ID>881448767</ID></App></root>",
        )
        .unwrap();
        assert_eq!(apps, vec![App { id: 881_448_767, title: "Desktop".into(), hdr_supported: false }]);
        let l = parse_launch(b"<root status_code=\"200\"><sessionUrl0>rtspenc://127.0.0.1:48010</sessionUrl0><gamesession>1</gamesession></root>").unwrap();
        let u = parse_rtsp_url(&l.session_url).unwrap();
        assert_eq!(u, RtspUrl { encrypted: true, host: "127.0.0.1".into(), port: 48010 });
        let u6 = parse_rtsp_url("rtsp://[::1]:1234").unwrap();
        assert_eq!((u6.host.as_str(), u6.port, u6.encrypted), ("::1", 1234, false));
        assert!(parse_rtsp_url("http://x").is_err());
        let busy =
            parse_launch(b"<root status_code=\"400\" status_message=\"An app is already running on this host\"/>")
                .unwrap_err();
        assert_eq!(busy.code(), ErrorCode::Busy);
    }

    #[test]
    fn launch_query() {
        let p = LaunchParams {
            app_id: 5,
            ri_key: [0xab; 16],
            ri_key_id: -3,
            mode: (1280, 720, 60),
            local_audio: false,
            sops: false,
            hdr: false,
            surround_audio_info: 0x0003_0002,
            unique_id: "id".into(),
        };
        let q = p.query(false);
        assert!(q.starts_with("/launch?uniqueid=id&appid=5&mode=1280x720x60"));
        assert!(q.contains("rikeyid=-3") && q.contains("corever=1"));
        assert!(p.query(true).starts_with("/resume?uniqueid=id&mode="));
    }
}
