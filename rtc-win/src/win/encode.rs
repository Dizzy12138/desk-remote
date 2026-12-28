//! H.264 through Media Foundation: the graphics card's encoder when there is one, Microsoft's software encoder otherwise.

use super::capture::{Gpu, texture};
use std::mem::ManuallyDrop;
use std::time::{Duration, Instant};
use windows::Win32::Foundation::{RECT, VARIANT_BOOL};
use windows::Win32::Graphics::Direct3D11::{
    D3D11_BIND_RENDER_TARGET, D3D11_BIND_VIDEO_ENCODER, D3D11_TEXTURE2D_DESC, D3D11_USAGE_DEFAULT,
    D3D11_VIDEO_FRAME_FORMAT_PROGRESSIVE, D3D11_VIDEO_PROCESSOR_COLOR_SPACE,
    D3D11_VIDEO_PROCESSOR_CONTENT_DESC, D3D11_VIDEO_PROCESSOR_INPUT_VIEW_DESC,
    D3D11_VIDEO_PROCESSOR_OUTPUT_VIEW_DESC, D3D11_VIDEO_PROCESSOR_STREAM,
    D3D11_VIDEO_USAGE_OPTIMAL_SPEED, D3D11_VPIV_DIMENSION_TEXTURE2D,
    D3D11_VPOV_DIMENSION_TEXTURE2D, ID3D11Texture2D, ID3D11VideoContext, ID3D11VideoDevice,
    ID3D11VideoProcessor, ID3D11VideoProcessorEnumerator, ID3D11VideoProcessorInputView,
};
use windows::Win32::Graphics::Dxgi::Common::{DXGI_FORMAT_NV12, DXGI_RATIONAL, DXGI_SAMPLE_DESC};
use windows::Win32::Media::MediaFoundation::*;
use windows::Win32::System::Com::CoTaskMemFree;
use windows::Win32::System::Variant::{VARIANT, VT_BOOL, VT_UI4};
use windows::core::{Error, GUID, Interface, Result};

/// One second at the units Media Foundation uses for time.
const SECOND: i64 = 10_000_000;
const RATE: u32 = 60;

pub struct Encoder {
    transform: IMFTransform,
    codec: ICodecAPI,
    /// Set for hardware encoders, which report progress through events.
    events: Option<IMFMediaEventGenerator>,
    /// Events received but not yet used: requests for input, and finished output.
    ready: (u32, u32),
    _manager: Option<IMFDXGIDeviceManager>,
    header: Vec<u8>,
    size: (u32, u32),
    bitrate: u32,
    count: i64,
}

pub enum Picture<'a> {
    Texture(&'a ID3D11Texture2D),
    Nv12(&'a [u8]),
}

fn variant(kind: windows::Win32::System::Variant::VARENUM, value: u32) -> VARIANT {
    let mut v = VARIANT::default();
    unsafe {
        let inner = &mut *v.Anonymous.Anonymous;
        inner.vt = kind;
        if kind == VT_BOOL {
            inner.Anonymous.boolVal = VARIANT_BOOL(if value == 0 { 0 } else { -1 });
        } else {
            inner.Anonymous.ulVal = value;
        }
    }
    v
}

impl Encoder {
    pub fn hardware(gpu: &Gpu, size: (u32, u32), bitrate: u32) -> Result<Self> {
        unsafe {
            let mut attributes = None;
            MFCreateAttributes(&mut attributes, 1)?;
            let attributes = attributes.ok_or_else(Error::empty)?;
            // The encoder must be on the card that shows this display, because it reads the picture from its memory.
            let luid = gpu.adapter.GetDesc1()?.AdapterLuid;
            let bytes =
                std::slice::from_raw_parts((&raw const luid).cast::<u8>(), size_of_val(&luid));
            attributes.SetBlob(&MFT_ENUM_ADAPTER_LUID, bytes)?;
            let input = MFT_REGISTER_TYPE_INFO {
                guidMajorType: MFMediaType_Video,
                guidSubtype: MFVideoFormat_NV12,
            };
            let output = MFT_REGISTER_TYPE_INFO {
                guidMajorType: MFMediaType_Video,
                guidSubtype: MFVideoFormat_H264,
            };
            let (mut list, mut count) = (std::ptr::null_mut::<Option<IMFActivate>>(), 0u32);
            MFTEnum2(
                MFT_CATEGORY_VIDEO_ENCODER,
                MFT_ENUM_FLAG(MFT_ENUM_FLAG_HARDWARE.0 | MFT_ENUM_FLAG_SORTANDFILTER.0),
                Some(&input),
                Some(&output),
                &attributes,
                &mut list,
                &mut count,
            )?;
            let mut found = Vec::new();
            for i in 0..count as usize {
                found.extend((*list.add(i)).take());
            }
            CoTaskMemFree(Some(list.cast_const().cast()));
            let mut token = 0;
            let mut manager = None;
            MFCreateDXGIDeviceManager(&mut token, &mut manager)?;
            let manager = manager.ok_or_else(Error::empty)?;
            manager.ResetDevice(&gpu.device, token)?;
            let mut last = Error::empty();
            for activate in found {
                let attempt = (|| {
                    let transform: IMFTransform = activate.ActivateObject()?;
                    transform
                        .GetAttributes()?
                        .SetUINT32(&MF_TRANSFORM_ASYNC_UNLOCK, 1)?;
                    transform
                        .ProcessMessage(MFT_MESSAGE_SET_D3D_MANAGER, manager.as_raw() as usize)?;
                    let events = transform.cast()?;
                    Self::configure(
                        transform,
                        Some(events),
                        Some(manager.clone()),
                        size,
                        bitrate,
                    )
                })();
                match attempt {
                    Ok(encoder) => return Ok(encoder),
                    Err(error) => last = error,
                }
            }
            Err(last)
        }
    }

    pub fn software(size: (u32, u32), bitrate: u32) -> Result<Self> {
        use windows::Win32::System::Com::{CLSCTX_INPROC_SERVER, CoCreateInstance};
        let transform: IMFTransform =
            unsafe { CoCreateInstance(&CLSID_MSH264EncoderMFT, None, CLSCTX_INPROC_SERVER)? };
        Self::configure(transform, None, None, size, bitrate)
    }

    fn configure(
        transform: IMFTransform,
        events: Option<IMFMediaEventGenerator>,
        manager: Option<IMFDXGIDeviceManager>,
        size: (u32, u32),
        bitrate: u32,
    ) -> Result<Self> {
        unsafe {
            let codec: ICodecAPI = transform.cast()?;
            // Encoders ignore what they do not support, except constant bitrate and low latency, checked by use.
            let set = |key: &GUID, value: VARIANT| codec.SetValue(key, &value);
            let _ = set(
                &CODECAPI_AVEncCommonRateControlMode,
                variant(VT_UI4, eAVEncCommonRateControlMode_CBR.0 as u32),
            );
            let _ = set(&CODECAPI_AVEncCommonMeanBitRate, variant(VT_UI4, bitrate));
            let _ = set(&CODECAPI_AVLowLatencyMode, variant(VT_BOOL, 1));
            let _ = set(&CODECAPI_AVEncMPVDefaultBPictureCount, variant(VT_UI4, 0));
            // Key frames only on request: a regular one would cost a visible bitrate spike.
            let _ = set(&CODECAPI_AVEncMPVGOPSize, variant(VT_UI4, 0x7fff_ffff));
            let _ = set(&CODECAPI_AVEncCommonQualityVsSpeed, variant(VT_UI4, 33));

            let frame = |kind: &IMFMediaType| -> Result<()> {
                kind.SetGUID(&MF_MT_MAJOR_TYPE, &MFMediaType_Video)?;
                kind.SetUINT64(
                    &MF_MT_FRAME_SIZE,
                    u64::from(size.0) << 32 | u64::from(size.1),
                )?;
                kind.SetUINT64(&MF_MT_FRAME_RATE, u64::from(RATE) << 32 | 1)?;
                kind.SetUINT64(&MF_MT_PIXEL_ASPECT_RATIO, 1 << 32 | 1)?;
                kind.SetUINT32(&MF_MT_INTERLACE_MODE, MFVideoInterlace_Progressive.0 as u32)?;
                kind.SetUINT32(&MF_MT_YUV_MATRIX, MFVideoTransferMatrix_BT709.0 as u32)?;
                kind.SetUINT32(&MF_MT_VIDEO_PRIMARIES, MFVideoPrimaries_BT709.0 as u32)?;
                kind.SetUINT32(&MF_MT_TRANSFER_FUNCTION, MFVideoTransFunc_709.0 as u32)?;
                kind.SetUINT32(&MF_MT_VIDEO_NOMINAL_RANGE, MFNominalRange_16_235.0 as u32)
            };
            let output = MFCreateMediaType()?;
            frame(&output)?;
            output.SetGUID(&MF_MT_SUBTYPE, &MFVideoFormat_H264)?;
            output.SetUINT32(&MF_MT_AVG_BITRATE, bitrate)?;
            // Browsers are offered constrained baseline; without B pictures and with one slice group this is the same.
            output.SetUINT32(
                &MF_MT_MPEG2_PROFILE,
                eAVEncH264VProfile_ConstrainedBase.0 as u32,
            )?;
            if transform.SetOutputType(0, &output, 0).is_err() {
                output.SetUINT32(&MF_MT_MPEG2_PROFILE, eAVEncH264VProfile_Base.0 as u32)?;
                transform.SetOutputType(0, &output, 0)?;
            }
            let input = MFCreateMediaType()?;
            frame(&input)?;
            input.SetGUID(&MF_MT_SUBTYPE, &MFVideoFormat_NV12)?;
            transform.SetInputType(0, &input, 0)?;
            transform.ProcessMessage(MFT_MESSAGE_NOTIFY_BEGIN_STREAMING, 0)?;
            transform.ProcessMessage(MFT_MESSAGE_NOTIFY_START_OF_STREAM, 0)?;
            let mut encoder = Self {
                transform,
                codec,
                events,
                ready: (0, 0),
                _manager: manager,
                header: Vec::new(),
                size,
                bitrate,
                count: 0,
            };
            encoder.read_header();
            Ok(encoder)
        }
    }

    pub fn is_hardware(&self) -> bool {
        self.events.is_some()
    }

    pub fn size(&self) -> (u32, u32) {
        self.size
    }

    pub fn set_bitrate(&mut self, bitrate: u32) {
        // Small corrections are not worth disturbing the encoder's rate control.
        if self.bitrate.abs_diff(bitrate) > self.bitrate / 16 {
            self.bitrate = bitrate;
            let _ = unsafe {
                self.codec
                    .SetValue(&CODECAPI_AVEncCommonMeanBitRate, &variant(VT_UI4, bitrate))
            };
        }
    }

    /// Some encoders give the parameter sets only here and not in the stream.
    fn read_header(&mut self) {
        unsafe {
            let Ok(kind) = self.transform.GetOutputCurrentType(0) else {
                return;
            };
            let Ok(length) = kind.GetBlobSize(&MF_MT_MPEG_SEQUENCE_HEADER) else {
                return;
            };
            let mut header = vec![0; length as usize];
            if kind
                .GetBlob(&MF_MT_MPEG_SEQUENCE_HEADER, &mut header, None)
                .is_ok()
            {
                self.header = header;
            }
        }
    }

    /// Encodes one picture. With low latency every picture gives its output at once.
    pub fn encode(&mut self, picture: Picture, key: bool) -> Result<Vec<u8>> {
        unsafe {
            let sample = self.sample(picture)?;
            if key {
                self.codec
                    .SetValue(&CODECAPI_AVEncVideoForceKeyFrame, &variant(VT_UI4, 1))?;
            }
            let mut data = Vec::new();
            if self.events.is_some() {
                self.wait(METransformNeedInput)?;
                self.transform.ProcessInput(0, &sample, 0)?;
                self.wait(METransformHaveOutput)?;
                self.output(&mut data)?;
            } else {
                self.transform.ProcessInput(0, &sample, 0)?;
                while self.output(&mut data)? {}
            }
            let has = |kind: u8| {
                data.windows(4)
                    .any(|w| w[..3] == [0, 0, 1] && w[3] & 31 == kind)
            };
            if has(5) && !has(7) {
                if self.header.is_empty() {
                    self.read_header();
                }
                data.splice(0..0, self.header.iter().copied());
            }
            Ok(data)
        }
    }

    unsafe fn sample(&mut self, picture: Picture) -> Result<IMFSample> {
        unsafe {
            let buffer = match picture {
                Picture::Texture(texture) => {
                    let buffer =
                        MFCreateDXGISurfaceBuffer(&ID3D11Texture2D::IID, texture, 0, false)?;
                    let length = buffer.cast::<IMF2DBuffer>()?.GetContiguousLength()?;
                    buffer.SetCurrentLength(length)?;
                    buffer
                }
                Picture::Nv12(bytes) => {
                    let buffer = MFCreateMemoryBuffer(bytes.len() as u32)?;
                    let mut target = std::ptr::null_mut();
                    buffer.Lock(&mut target, None, None)?;
                    std::ptr::copy_nonoverlapping(bytes.as_ptr(), target, bytes.len());
                    buffer.Unlock()?;
                    buffer.SetCurrentLength(bytes.len() as u32)?;
                    buffer
                }
            };
            let sample = MFCreateSample()?;
            sample.AddBuffer(&buffer)?;
            sample.SetSampleTime(self.count * SECOND / i64::from(RATE))?;
            sample.SetSampleDuration(SECOND / i64::from(RATE))?;
            self.count += 1;
            Ok(sample)
        }
    }

    /// Waits for one hardware encoder event. A stuck driver is an error, and the caller falls back to software.
    unsafe fn wait(&mut self, wanted: MF_EVENT_TYPE) -> Result<()> {
        let events = self.events.clone().expect("hardware encoder");
        let deadline = Instant::now() + Duration::from_millis(500);
        loop {
            let ready = if wanted == METransformNeedInput {
                &mut self.ready.0
            } else {
                &mut self.ready.1
            };
            if *ready > 0 {
                *ready -= 1;
                return Ok(());
            }
            match unsafe { events.GetEvent(MF_EVENT_FLAG_NO_WAIT) } {
                Ok(event) => unsafe {
                    event.GetStatus()?.ok()?;
                    // Encoders ask for the next picture before finishing this one, so keep what is not wanted yet.
                    let kind = event.GetType()?;
                    if kind == METransformNeedInput.0 as u32 {
                        self.ready.0 += 1;
                    } else if kind == METransformHaveOutput.0 as u32 {
                        self.ready.1 += 1;
                    }
                },
                Err(e) if e.code() == MF_E_NO_EVENTS_AVAILABLE => {
                    if Instant::now() > deadline {
                        return Err(e);
                    }
                    std::thread::sleep(Duration::from_micros(300));
                }
                Err(e) => return Err(e),
            }
        }
    }

    unsafe fn output(&mut self, data: &mut Vec<u8>) -> Result<bool> {
        unsafe {
            let info = self.transform.GetOutputStreamInfo(0)?;
            let own = (MFT_OUTPUT_STREAM_PROVIDES_SAMPLES.0
                | MFT_OUTPUT_STREAM_CAN_PROVIDE_SAMPLES.0) as u32;
            let sample = if info.dwFlags & own == 0 {
                let sample = MFCreateSample()?;
                sample.AddBuffer(&MFCreateMemoryBuffer(
                    info.cbSize.max(self.size.0 * self.size.1 * 3 / 2),
                )?)?;
                Some(sample)
            } else {
                None
            };
            let mut buffers = [MFT_OUTPUT_DATA_BUFFER {
                pSample: ManuallyDrop::new(sample),
                ..Default::default()
            }];
            let mut status = 0;
            let result = self.transform.ProcessOutput(0, &mut buffers, &mut status);
            let sample = ManuallyDrop::take(&mut buffers[0].pSample);
            drop(ManuallyDrop::take(&mut buffers[0].pEvents));
            match result {
                Ok(()) => {}
                Err(e) if e.code() == MF_E_TRANSFORM_NEED_MORE_INPUT => return Ok(false),
                Err(e) if e.code() == MF_E_TRANSFORM_STREAM_CHANGE => {
                    self.transform.SetOutputType(
                        0,
                        &self.transform.GetOutputAvailableType(0, 0)?,
                        0,
                    )?;
                    self.read_header();
                    return Ok(true);
                }
                Err(e) => return Err(e),
            }
            let buffer = sample
                .ok_or_else(Error::empty)?
                .ConvertToContiguousBuffer()?;
            let (mut start, mut length) = (std::ptr::null_mut(), 0);
            buffer.Lock(&mut start, None, Some(&mut length))?;
            data.extend_from_slice(std::slice::from_raw_parts(start, length as usize));
            buffer.Unlock()?;
            Ok(true)
        }
    }
}

impl Drop for Encoder {
    fn drop(&mut self) {
        unsafe {
            let _ = self.transform.ProcessMessage(MFT_MESSAGE_COMMAND_FLUSH, 0);
            let _ = self
                .transform
                .ProcessMessage(MFT_MESSAGE_NOTIFY_END_STREAMING, 0);
            if self.events.is_some()
                && let Ok(shutdown) = self.transform.cast::<IMFShutdown>()
            {
                let _ = shutdown.Shutdown();
            }
        }
    }
}

/// Scales and converts the canvas to NV12 on the graphics card.
pub struct Converter {
    context: ID3D11VideoContext,
    device: ID3D11VideoDevice,
    enumerator: ID3D11VideoProcessorEnumerator,
    processor: ID3D11VideoProcessor,
    input: ID3D11VideoProcessorInputView,
    /// The encoder may still read the previous picture.
    targets: Vec<ID3D11Texture2D>,
    next: usize,
}

impl Converter {
    pub fn new(
        gpu: &Gpu,
        canvas: &ID3D11Texture2D,
        from: (u32, u32),
        to: (u32, u32),
    ) -> Result<Self> {
        unsafe {
            let device: ID3D11VideoDevice = gpu.device.cast()?;
            let context: ID3D11VideoContext = gpu.context.cast()?;
            let rate = DXGI_RATIONAL {
                Numerator: RATE,
                Denominator: 1,
            };
            let content = D3D11_VIDEO_PROCESSOR_CONTENT_DESC {
                InputFrameFormat: D3D11_VIDEO_FRAME_FORMAT_PROGRESSIVE,
                InputFrameRate: rate,
                InputWidth: from.0,
                InputHeight: from.1,
                OutputFrameRate: rate,
                OutputWidth: to.0,
                OutputHeight: to.1,
                Usage: D3D11_VIDEO_USAGE_OPTIMAL_SPEED,
            };
            let enumerator = device.CreateVideoProcessorEnumerator(&content)?;
            let processor = device.CreateVideoProcessor(&enumerator, 0)?;
            let mut description = D3D11_VIDEO_PROCESSOR_INPUT_VIEW_DESC {
                ViewDimension: D3D11_VPIV_DIMENSION_TEXTURE2D,
                ..Default::default()
            };
            description.Anonymous.Texture2D.ArraySlice = 0;
            let mut input = None;
            device.CreateVideoProcessorInputView(
                canvas,
                &enumerator,
                &description,
                Some(&mut input),
            )?;
            context.VideoProcessorSetStreamFrameFormat(
                &processor,
                0,
                D3D11_VIDEO_FRAME_FORMAT_PROGRESSIVE,
            );
            // Drivers may otherwise "improve" the picture and add delay.
            context.VideoProcessorSetStreamAutoProcessingMode(&processor, 0, false);
            let whole = |size: (u32, u32)| RECT {
                left: 0,
                top: 0,
                right: size.0 as i32,
                bottom: size.1 as i32,
            };
            context.VideoProcessorSetStreamSourceRect(&processor, 0, true, Some(&whole(from)));
            context.VideoProcessorSetStreamDestRect(&processor, 0, true, Some(&whole(to)));
            context.VideoProcessorSetOutputTargetRect(&processor, true, Some(&whole(to)));
            // Bit 2: BT.709 matrix. Bits 4-5 = 1: 16-235. Input is full range RGB, which is all zero.
            let output = D3D11_VIDEO_PROCESSOR_COLOR_SPACE {
                _bitfield: 1 << 2 | 1 << 4,
            };
            context.VideoProcessorSetOutputColorSpace(&processor, &output);
            context.VideoProcessorSetStreamColorSpace(
                &processor,
                0,
                &D3D11_VIDEO_PROCESSOR_COLOR_SPACE::default(),
            );
            let mut wanted = D3D11_TEXTURE2D_DESC {
                Width: to.0,
                Height: to.1,
                MipLevels: 1,
                ArraySize: 1,
                Format: DXGI_FORMAT_NV12,
                SampleDesc: DXGI_SAMPLE_DESC {
                    Count: 1,
                    Quality: 0,
                },
                Usage: D3D11_USAGE_DEFAULT,
                BindFlags: (D3D11_BIND_RENDER_TARGET.0 | D3D11_BIND_VIDEO_ENCODER.0) as u32,
                CPUAccessFlags: 0,
                MiscFlags: 0,
            };
            if texture(&gpu.device, &wanted).is_err() {
                wanted.BindFlags = D3D11_BIND_RENDER_TARGET.0 as u32;
            }
            let targets = (0..4)
                .map(|_| texture(&gpu.device, &wanted))
                .collect::<Result<_>>()?;
            Ok(Self {
                context,
                device,
                enumerator,
                processor,
                input: input.ok_or_else(Error::empty)?,
                targets,
                next: 0,
            })
        }
    }

    pub fn convert(&mut self) -> Result<&ID3D11Texture2D> {
        unsafe {
            self.next = (self.next + 1) % self.targets.len();
            let target = &self.targets[self.next];
            let description = D3D11_VIDEO_PROCESSOR_OUTPUT_VIEW_DESC {
                ViewDimension: D3D11_VPOV_DIMENSION_TEXTURE2D,
                ..Default::default()
            };
            let mut view = None;
            self.device.CreateVideoProcessorOutputView(
                target,
                &self.enumerator,
                &description,
                Some(&mut view),
            )?;
            let mut stream = D3D11_VIDEO_PROCESSOR_STREAM {
                Enable: true.into(),
                pInputSurface: ManuallyDrop::new(Some(self.input.clone())),
                ..Default::default()
            };
            let view = view.ok_or_else(Error::empty)?;
            let result = self.context.VideoProcessorBlt(
                &self.processor,
                &view,
                0,
                std::slice::from_ref(&stream),
            );
            ManuallyDrop::drop(&mut stream.pInputSurface);
            result.map(|()| target)
        }
    }
}
