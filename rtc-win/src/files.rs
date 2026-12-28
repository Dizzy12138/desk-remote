//! Receives files on the `desk.files.v1` channel (rtc-mac/Sources/DeskRTC/Files.swift is the other end).
//!
//! The sender's name is only a suggestion: it is cleaned, placed in the folder this computer chose, and never replaces
//! an existing file. Data goes to a temporary file that is published only after its SHA-256 matches.

use base64::Engine;
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use std::fs::{self, File, OpenOptions};
use std::io::Write;
use std::path::{Path, PathBuf};
use std::time::{Duration, Instant};

#[derive(Debug, Serialize, Deserialize)]
pub struct Message {
    pub kind: String,
    pub id: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub name: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub size: Option<u64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub digest: Option<String>,
}

struct Incoming {
    id: String,
    name: String,
    size: u64,
    count: u64,
    file: File,
    staging: PathBuf,
    checksum: Sha256,
    last: Instant,
}

pub struct Files {
    folder: PathBuf,
    limit: u64,
    current: Option<Incoming>,
}

const CHUNK: usize = 16384;

impl Files {
    pub fn new(folder: PathBuf, limit: u64) -> Self {
        Self {
            folder,
            limit,
            current: None,
        }
    }

    /// Handles one channel message and returns the reply, if any.
    pub fn receive(&mut self, binary: bool, data: &[u8]) -> Option<Message> {
        if binary {
            return self.append(data);
        }
        let message: Message = serde_json::from_slice(data)
            .ok()
            .filter(|_| data.len() <= 2048)?;
        if message.kind == "offer" {
            return Some(match self.accept(&message) {
                Some(incoming) => {
                    self.current = Some(incoming);
                    reply("accept", &message.id)
                }
                None => reply("cancel", &message.id),
            });
        }
        if self.current.as_ref()?.id != message.id {
            return None;
        }
        match message.kind.as_str() {
            "end" => {
                let incoming = self.current.take()?;
                Some(reply(
                    if incoming.publish(&self.folder, message.digest.as_deref()) {
                        "done"
                    } else {
                        "cancel"
                    },
                    &message.id,
                ))
            }
            "cancel" => {
                self.stop();
                None
            }
            _ => self.abort(),
        }
    }

    /// Gives up on a sender that went quiet.
    pub fn expire(&mut self) -> Option<Message> {
        let quiet = self.current.as_ref()?.last.elapsed() > Duration::from_secs(90);
        if quiet { self.abort() } else { None }
    }

    pub fn stop(&mut self) {
        if let Some(incoming) = self.current.take() {
            incoming.discard();
        }
    }

    fn abort(&mut self) -> Option<Message> {
        let id = self.current.as_ref()?.id.clone();
        self.stop();
        Some(reply("cancel", &id))
    }

    fn accept(&self, offer: &Message) -> Option<Incoming> {
        let size = offer.size.filter(|s| *s <= self.limit)?;
        // The id becomes part of a file name.
        let plain = offer.id.len() <= 64
            && offer
                .id
                .bytes()
                .all(|b| b.is_ascii_alphanumeric() || b == b'-');
        if self.current.is_some() || !plain || offer.id.is_empty() {
            return None;
        }
        let name = safe_name(offer.name.as_deref()?)?;
        let staging = self.folder.join(format!(".desk-{}.part", offer.id));
        let file = OpenOptions::new()
            .write(true)
            .create_new(true)
            .open(&staging)
            .ok()?;
        Some(Incoming {
            id: offer.id.clone(),
            name,
            size,
            count: 0,
            file,
            staging,
            checksum: Sha256::new(),
            last: Instant::now(),
        })
    }

    fn append(&mut self, data: &[u8]) -> Option<Message> {
        let incoming = self.current.as_mut()?;
        let fits = !data.is_empty()
            && data.len() <= CHUNK
            && data.len() as u64 <= incoming.size - incoming.count;
        if !fits || incoming.file.write_all(data).is_err() {
            return self.abort();
        }
        incoming.checksum.update(data);
        incoming.count += data.len() as u64;
        incoming.last = Instant::now();
        None
    }
}

impl Drop for Files {
    fn drop(&mut self) {
        self.stop();
    }
}

impl Incoming {
    fn discard(self) {
        drop(self.file);
        let _ = fs::remove_file(self.staging);
    }

    fn publish(self, folder: &Path, digest: Option<&str>) -> bool {
        let expected =
            base64::engine::general_purpose::STANDARD.encode(self.checksum.clone().finalize());
        if self.count != self.size
            || digest != Some(expected.as_str())
            || self.file.sync_all().is_err()
        {
            self.discard();
            return false;
        }
        for copy in 0..1000 {
            // hard_link fails when the target exists, unlike rename. Fall back for file systems without links.
            let target = folder.join(numbered(&self.name, copy));
            if target.exists() {
                continue;
            }
            let published = match fs::hard_link(&self.staging, &target) {
                Ok(()) => true,
                Err(e) if e.kind() == std::io::ErrorKind::AlreadyExists => continue,
                Err(_) => {
                    OpenOptions::new()
                        .write(true)
                        .create_new(true)
                        .open(&target)
                        .is_ok()
                        && fs::copy(&self.staging, &target).is_ok_and(|n| n == self.size)
                }
            };
            self.discard();
            return published;
        }
        self.discard();
        false
    }
}

fn reply(kind: &str, id: &str) -> Message {
    Message {
        kind: kind.into(),
        id: id.into(),
        name: None,
        size: None,
        digest: None,
    }
}

fn numbered(name: &str, copy: u32) -> String {
    match (copy, name.rsplit_once('.')) {
        (0, _) => name.into(),
        (n, Some((stem, extension))) if !stem.is_empty() => format!("{stem} ({n}).{extension}"),
        (n, _) => format!("{name} ({n})"),
    }
}

/// A plain Windows file name, or None when nothing sensible is left.
fn safe_name(name: &str) -> Option<String> {
    if name.is_empty()
        || name.len() > 255
        || name.contains(['/', '\\', ':'])
        || name.starts_with('.')
    {
        return None;
    }
    let cleaned: String = name
        .chars()
        .map(|c| {
            if c.is_control() || "<>\"|?*".contains(c) {
                '_'
            } else {
                c
            }
        })
        .collect();
    let cleaned = cleaned.trim_end_matches([' ', '.']).to_owned();
    let stem = cleaned.split('.').next()?.trim_end().to_ascii_uppercase();
    let device = matches!(
        stem.as_str(),
        "CON" | "PRN" | "AUX" | "NUL" | "CONIN$" | "CONOUT$"
    ) || (stem.chars().count() == 4
        && (stem.starts_with("COM") || stem.starts_with("LPT"))
        && stem
            .chars()
            .last()
            .is_some_and(|c| c.is_ascii_digit() || "¹²³".contains(c)));
    if cleaned.is_empty() {
        None
    } else {
        Some(if device {
            format!("_{cleaned}")
        } else {
            cleaned
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn folder(name: &str) -> PathBuf {
        let path = std::env::temp_dir().join(format!("desk-files-{}-{name}", std::process::id()));
        let _ = fs::remove_dir_all(&path);
        fs::create_dir_all(&path).unwrap();
        path
    }

    fn send(
        files: &mut Files,
        id: &str,
        name: &str,
        data: &[u8],
        digest: Option<String>,
    ) -> String {
        let offer = format!(
            r#"{{"kind":"offer","id":"{id}","name":"{name}","size":{}}}"#,
            data.len()
        );
        let answer = files.receive(false, offer.as_bytes()).unwrap().kind;
        if answer != "accept" {
            return answer;
        }
        for chunk in data.chunks(CHUNK) {
            assert!(files.receive(true, chunk).is_none());
        }
        let digest = digest.unwrap_or_else(|| {
            base64::engine::general_purpose::STANDARD.encode(Sha256::digest(data))
        });
        files
            .receive(
                false,
                format!(r#"{{"kind":"end","id":"{id}","digest":"{digest}"}}"#).as_bytes(),
            )
            .unwrap()
            .kind
    }

    #[test]
    fn publishes_only_complete_files_and_never_overwrites() {
        let path = folder("publish");
        let mut files = Files::new(path.clone(), 1 << 20);
        let data = vec![7u8; 40_000];
        assert_eq!(send(&mut files, "A-1", "报告.txt", &data, None), "done");
        assert_eq!(send(&mut files, "A-2", "报告.txt", b"other", None), "done");
        assert_eq!(fs::read(path.join("报告.txt")).unwrap(), data);
        assert_eq!(fs::read(path.join("报告 (1).txt")).unwrap(), b"other");
        assert_eq!(
            send(&mut files, "A-3", "bad.txt", b"x", Some("AAAA".into())),
            "cancel"
        );
        assert_eq!(send(&mut files, "A-4", "empty", b"", None), "done");
        assert_eq!(
            fs::read_dir(&path).unwrap().count(),
            3,
            "no partial file remains"
        );
        fs::remove_dir_all(path).unwrap();
    }

    #[test]
    fn refuses_paths_and_excess_data() {
        let path = folder("refuse");
        let mut files = Files::new(path.clone(), 100);
        for name in ["../x", r"a\\b", "c:x", ".hidden", ""] {
            assert_eq!(
                send(&mut files, "B-1", name, b"x", None),
                "cancel",
                "{name}"
            );
        }
        assert_eq!(send(&mut files, "../../x", "x", b"x", None), "cancel");
        assert_eq!(send(&mut files, "B-2", "big", &[0; 101], None), "cancel");
        files
            .receive(false, br#"{"kind":"offer","id":"B-3","name":"n","size":2}"#)
            .unwrap();
        assert_eq!(files.receive(true, b"abc").unwrap().kind, "cancel");
        files
            .receive(false, br#"{"kind":"offer","id":"B-4","name":"n","size":2}"#)
            .unwrap();
        drop(files);
        assert_eq!(fs::read_dir(&path).unwrap().count(), 0);
        fs::remove_dir_all(path).unwrap();
        assert_eq!(safe_name("con.txt").unwrap(), "_con.txt");
        assert_eq!(safe_name("a<b>. ").unwrap(), "a_b_");
    }
}
