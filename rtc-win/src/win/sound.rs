//! Records what the default output device plays, as 48 kHz 16-bit stereo.

use crate::{Event, Shared};
use std::sync::Arc;
use std::sync::atomic::Ordering::Relaxed;
use std::sync::mpsc::Sender;
use std::time::{Duration, Instant};
use windows::Win32::Media::Audio::{
    AUDCLNT_BUFFERFLAGS_SILENT, AUDCLNT_SHAREMODE_SHARED, AUDCLNT_STREAMFLAGS_AUTOCONVERTPCM,
    AUDCLNT_STREAMFLAGS_LOOPBACK, AUDCLNT_STREAMFLAGS_SRC_DEFAULT_QUALITY, IAudioCaptureClient,
    IAudioClient, IMMDevice, IMMDeviceEnumerator, MMDeviceEnumerator, WAVE_FORMAT_PCM,
    WAVEFORMATEX, eConsole, eRender,
};
use windows::Win32::System::Com::{
    CLSCTX_ALL, COINIT_MULTITHREADED, CoCreateInstance, CoInitializeEx, CoTaskMemFree,
};
use windows::core::Result;

/// 5 ms of stereo.
const PACKET: usize = 480;

pub fn start(events: Sender<Event>, shared: Arc<Shared>) {
    std::thread::spawn(move || {
        unsafe {
            let _ = CoInitializeEx(None, COINIT_MULTITHREADED);
        }
        while !shared.stop.load(Relaxed) {
            // No output device, or it was unplugged or replaced: look again shortly.
            let _ = record(&events, &shared);
            std::thread::sleep(Duration::from_secs(1));
        }
    });
}

fn device(enumerator: &IMMDeviceEnumerator) -> Result<(IMMDevice, String)> {
    unsafe {
        let device = enumerator.GetDefaultAudioEndpoint(eRender, eConsole)?;
        let id = device.GetId()?;
        let text = id.to_string().unwrap_or_default();
        CoTaskMemFree(Some(id.0.cast()));
        Ok((device, text))
    }
}

fn record(events: &Sender<Event>, shared: &Shared) -> Result<()> {
    unsafe {
        let enumerator: IMMDeviceEnumerator =
            CoCreateInstance(&MMDeviceEnumerator, None, CLSCTX_ALL)?;
        let (endpoint, id) = device(&enumerator)?;
        let client: IAudioClient = endpoint.Activate(CLSCTX_ALL, None)?;
        let format = WAVEFORMATEX {
            wFormatTag: WAVE_FORMAT_PCM as u16,
            nChannels: 2,
            nSamplesPerSec: 48_000,
            nAvgBytesPerSec: 192_000,
            nBlockAlign: 4,
            wBitsPerSample: 16,
            cbSize: 0,
        };
        client.Initialize(
            AUDCLNT_SHAREMODE_SHARED,
            AUDCLNT_STREAMFLAGS_LOOPBACK
                | AUDCLNT_STREAMFLAGS_AUTOCONVERTPCM
                | AUDCLNT_STREAMFLAGS_SRC_DEFAULT_QUALITY,
            1_000_000, // 100 ms in 100 ns units
            0,
            &format,
            None,
        )?;
        let capture: IAudioCaptureClient = client.GetService()?;
        client.Start()?;
        let mut pending: Vec<i16> = Vec::new();
        let mut checked = Instant::now();
        while !shared.stop.load(Relaxed) {
            std::thread::sleep(Duration::from_millis(4));
            while capture.GetNextPacketSize()? > 0 {
                let (mut data, mut frames, mut flags) = (std::ptr::null_mut(), 0u32, 0u32);
                capture.GetBuffer(&mut data, &mut frames, &mut flags, None, None)?;
                let silent = flags & AUDCLNT_BUFFERFLAGS_SILENT.0 as u32 != 0;
                if !silent && frames > 0 {
                    pending.extend_from_slice(std::slice::from_raw_parts(
                        data.cast::<i16>(),
                        frames as usize * 2,
                    ));
                }
                capture.ReleaseBuffer(frames)?;
            }
            for packet in pending.chunks(PACKET) {
                // Silence needs no bandwidth; the viewer plays nothing while no packets arrive.
                if packet.iter().any(|s| *s != 0)
                    && events.send(Event::Sound(packet.to_vec())).is_err()
                {
                    return Ok(());
                }
            }
            pending.clear();
            if checked.elapsed() > Duration::from_secs(2) {
                checked = Instant::now();
                if device(&enumerator)?.1 != id {
                    return Ok(());
                }
            }
        }
        Ok(())
    }
}
