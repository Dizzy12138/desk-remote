//! Copies the screen, with the pointer drawn in. Uses the Desktop Duplication API, and GDI where that is unavailable
//! (some virtual machines, rotated displays, sessions without a graphics driver).

use std::ffi::c_void;
use windows::Win32::Foundation::{HMODULE, POINT, RECT};
use windows::Win32::Graphics::Direct3D::{D3D_DRIVER_TYPE_UNKNOWN, D3D_FEATURE_LEVEL_11_0};
use windows::Win32::Graphics::Direct3D11::{
    D3D11_BIND_RENDER_TARGET, D3D11_CPU_ACCESS_READ, D3D11_CREATE_DEVICE_BGRA_SUPPORT,
    D3D11_CREATE_DEVICE_VIDEO_SUPPORT, D3D11_MAP_READ, D3D11_MAPPED_SUBRESOURCE,
    D3D11_RESOURCE_MISC_GDI_COMPATIBLE, D3D11_SDK_VERSION, D3D11_TEXTURE2D_DESC,
    D3D11_USAGE_DEFAULT, D3D11_USAGE_STAGING, D3D11CreateDevice, ID3D11Device, ID3D11DeviceContext,
    ID3D11Multithread, ID3D11Texture2D,
};
use windows::Win32::Graphics::Dxgi::Common::{
    DXGI_FORMAT_B8G8R8A8_UNORM, DXGI_MODE_ROTATION_IDENTITY, DXGI_MODE_ROTATION_UNSPECIFIED,
    DXGI_SAMPLE_DESC,
};
use windows::Win32::Graphics::Dxgi::{
    CreateDXGIFactory1, DXGI_ERROR_WAIT_TIMEOUT, DXGI_OUTDUPL_FRAME_INFO, IDXGIAdapter1,
    IDXGIFactory1, IDXGIOutput1, IDXGIOutputDuplication, IDXGIResource, IDXGISurface1,
};
use windows::Win32::Graphics::Gdi::{
    BI_RGB, BITMAPINFO, BITMAPINFOHEADER, BitBlt, CAPTUREBLT, CreateCompatibleDC, CreateDIBSection,
    DIB_RGB_COLORS, DeleteDC, DeleteObject, GetDC, GetMonitorInfoW, HBITMAP, HDC, HGDIOBJ,
    MONITOR_DEFAULTTOPRIMARY, MONITORINFO, MonitorFromPoint, ReleaseDC, SRCCOPY, SelectObject,
};
use windows::Win32::UI::WindowsAndMessaging::{
    CURSOR_SHOWING, CURSORINFO, DI_NORMAL, DrawIconEx, GetCursorInfo, GetIconInfo, HCURSOR,
    ICONINFO,
};
use windows::core::{Error, Interface, Result};

pub struct Gpu {
    pub device: ID3D11Device,
    pub context: ID3D11DeviceContext,
    pub adapter: IDXGIAdapter1,
}

pub enum Screen {
    Duplicate(Duplicate),
    Gdi(Gdi),
}

pub fn open(gdi_only: bool) -> Result<Screen> {
    if !gdi_only {
        match Duplicate::open() {
            Ok(screen) => return Ok(Screen::Duplicate(screen)),
            Err(error) => crate::log(format!("duplication_unavailable={:#x}", error.code().0)),
        }
    }
    Gdi::open().map(Screen::Gdi)
}

impl Screen {
    pub fn area(&self) -> RECT {
        match self {
            Self::Duplicate(s) => s.area,
            Self::Gdi(s) => s.area,
        }
    }

    pub fn size(&self) -> (u32, u32) {
        let a = self.area();
        ((a.right - a.left) as u32, (a.bottom - a.top) as u32)
    }

    /// Waits up to `milliseconds` for a change. Returns whether the picture is new.
    pub fn update(&mut self, milliseconds: u32) -> Result<bool> {
        match self {
            Self::Duplicate(s) => s.update(milliseconds),
            Self::Gdi(s) => s.update(milliseconds),
        }
    }

    /// Reads the current picture as BGRA rows of `stride` bytes.
    pub fn read(&mut self, use_pixels: impl FnOnce(&[u8], usize)) -> Result<()> {
        match self {
            Self::Duplicate(s) => s.read(use_pixels),
            Self::Gdi(s) => {
                use_pixels(s.pixels(), s.stride());
                Ok(())
            }
        }
    }
}

pub struct Duplicate {
    pub gpu: Gpu,
    area: RECT,
    output: IDXGIOutputDuplication,
    /// The desktop without the pointer, so the pointer can move without a new desktop image.
    clean: ID3D11Texture2D,
    /// What the viewer sees.
    pub canvas: ID3D11Texture2D,
    staging: Option<ID3D11Texture2D>,
    cursor: Cursor,
    ready: bool,
}

pub fn texture(
    device: &ID3D11Device,
    description: &D3D11_TEXTURE2D_DESC,
) -> Result<ID3D11Texture2D> {
    let mut texture = None;
    unsafe { device.CreateTexture2D(description, None, Some(&mut texture))? };
    texture.ok_or_else(Error::empty)
}

impl Duplicate {
    fn open() -> Result<Self> {
        unsafe {
            let factory: IDXGIFactory1 = CreateDXGIFactory1()?;
            // The primary display always starts at the origin of the virtual desktop.
            let mut found = None;
            for a in 0.. {
                let Ok(adapter) = factory.EnumAdapters1(a) else {
                    break;
                };
                for o in 0.. {
                    let Ok(output) = adapter.EnumOutputs(o) else {
                        break;
                    };
                    let description = output.GetDesc()?;
                    let r = description.DesktopCoordinates;
                    if description.AttachedToDesktop.as_bool() && r.left == 0 && r.top == 0 {
                        found.get_or_insert((adapter.clone(), output, description));
                    }
                }
            }
            let (adapter, output, description) = found.ok_or_else(Error::empty)?;
            if ![DXGI_MODE_ROTATION_IDENTITY, DXGI_MODE_ROTATION_UNSPECIFIED]
                .contains(&description.Rotation)
            {
                return Err(Error::empty());
            }
            let create = |flags| {
                let (mut device, mut context) = (None, None);
                D3D11CreateDevice(
                    &adapter,
                    D3D_DRIVER_TYPE_UNKNOWN,
                    HMODULE::default(),
                    flags,
                    Some(&[D3D_FEATURE_LEVEL_11_0]),
                    D3D11_SDK_VERSION,
                    Some(&mut device),
                    None,
                    Some(&mut context),
                )?;
                Ok::<_, Error>((
                    device.ok_or_else(Error::empty)?,
                    context.ok_or_else(Error::empty)?,
                ))
            };
            // Drivers without video support can still copy the screen.
            let (device, context) =
                create(D3D11_CREATE_DEVICE_BGRA_SUPPORT | D3D11_CREATE_DEVICE_VIDEO_SUPPORT)
                    .or_else(|_| create(D3D11_CREATE_DEVICE_BGRA_SUPPORT))?;
            // The encoder uses the device from its own threads.
            let _ = context
                .cast::<ID3D11Multithread>()?
                .SetMultithreadProtected(true);
            let area = description.DesktopCoordinates;
            let duplication = output.cast::<IDXGIOutput1>()?.DuplicateOutput(&device)?;
            let mut wanted = D3D11_TEXTURE2D_DESC {
                Width: (area.right - area.left) as u32,
                Height: (area.bottom - area.top) as u32,
                MipLevels: 1,
                ArraySize: 1,
                Format: DXGI_FORMAT_B8G8R8A8_UNORM,
                SampleDesc: DXGI_SAMPLE_DESC {
                    Count: 1,
                    Quality: 0,
                },
                Usage: D3D11_USAGE_DEFAULT,
                BindFlags: D3D11_BIND_RENDER_TARGET.0 as u32,
                CPUAccessFlags: 0,
                MiscFlags: 0,
            };
            let clean = texture(&device, &wanted)?;
            wanted.MiscFlags = D3D11_RESOURCE_MISC_GDI_COMPATIBLE.0 as u32;
            let canvas = texture(&device, &wanted)?;
            Ok(Self {
                gpu: Gpu {
                    device,
                    context,
                    adapter,
                },
                area,
                output: duplication,
                clean,
                canvas,
                staging: None,
                cursor: Cursor::default(),
                ready: false,
            })
        }
    }

    fn update(&mut self, milliseconds: u32) -> Result<bool> {
        unsafe {
            let mut info = DXGI_OUTDUPL_FRAME_INFO::default();
            let mut resource: Option<IDXGIResource> = None;
            match self
                .output
                .AcquireNextFrame(milliseconds, &mut info, &mut resource)
            {
                Ok(()) => {}
                Err(e) if e.code() == DXGI_ERROR_WAIT_TIMEOUT => return Ok(false),
                Err(e) => return Err(e),
            }
            let copied: Result<()> = (|| {
                if info.LastPresentTime != 0 || !self.ready {
                    let image: ID3D11Texture2D =
                        resource.as_ref().ok_or_else(Error::empty)?.cast()?;
                    self.gpu.context.CopyResource(&self.clean, &image);
                    self.ready = true;
                }
                Ok(())
            })();
            self.output.ReleaseFrame()?;
            copied?;
            self.gpu.context.CopyResource(&self.canvas, &self.clean);
            let surface: IDXGISurface1 = self.canvas.cast()?;
            if let Ok(dc) = surface.GetDC(false) {
                self.cursor.draw(dc, &self.area);
                let _ = surface.ReleaseDC(None);
            }
            Ok(true)
        }
    }

    fn read(&mut self, use_pixels: impl FnOnce(&[u8], usize)) -> Result<()> {
        unsafe {
            if self.staging.is_none() {
                let mut wanted = D3D11_TEXTURE2D_DESC::default();
                self.canvas.GetDesc(&mut wanted);
                wanted.Usage = D3D11_USAGE_STAGING;
                wanted.BindFlags = 0;
                wanted.MiscFlags = 0;
                wanted.CPUAccessFlags = D3D11_CPU_ACCESS_READ.0 as u32;
                self.staging = Some(texture(&self.gpu.device, &wanted)?);
            }
            let staging = self.staging.as_ref().expect("created above");
            self.gpu.context.CopyResource(staging, &self.canvas);
            let mut mapped = D3D11_MAPPED_SUBRESOURCE::default();
            self.gpu
                .context
                .Map(staging, 0, D3D11_MAP_READ, 0, Some(&mut mapped))?;
            let stride = mapped.RowPitch as usize;
            let (width, height) = (
                (self.area.right - self.area.left) as usize,
                (self.area.bottom - self.area.top) as usize,
            );
            // The last row may be shorter than the pitch.
            let length = stride * (height - 1) + width * 4;
            use_pixels(
                std::slice::from_raw_parts(mapped.pData.cast(), length),
                stride,
            );
            self.gpu.context.Unmap(staging, 0);
            Ok(())
        }
    }
}

pub struct Gdi {
    area: RECT,
    screen: HDC,
    memory: HDC,
    bitmap: HBITMAP,
    previous: HGDIOBJ,
    bits: *mut c_void,
    last: Vec<u8>,
    cursor: Cursor,
}

impl Gdi {
    fn open() -> Result<Self> {
        unsafe {
            let mut info = MONITORINFO {
                cbSize: size_of::<MONITORINFO>() as u32,
                ..Default::default()
            };
            GetMonitorInfoW(
                MonitorFromPoint(POINT::default(), MONITOR_DEFAULTTOPRIMARY),
                &mut info,
            )
            .ok()?;
            let area = info.rcMonitor;
            let (width, height) = (area.right - area.left, area.bottom - area.top);
            if width <= 0 || height <= 0 {
                return Err(Error::empty());
            }
            let screen = GetDC(None);
            let memory = CreateCompatibleDC(Some(screen));
            let header = BITMAPINFOHEADER {
                biSize: size_of::<BITMAPINFOHEADER>() as u32,
                biWidth: width,
                biHeight: -height, // top row first
                biPlanes: 1,
                biBitCount: 32,
                biCompression: BI_RGB.0,
                ..Default::default()
            };
            let mut bits = std::ptr::null_mut();
            let info = BITMAPINFO {
                bmiHeader: header,
                ..Default::default()
            };
            let bitmap =
                match CreateDIBSection(Some(screen), &info, DIB_RGB_COLORS, &mut bits, None, 0) {
                    Ok(bitmap) => bitmap,
                    Err(error) => {
                        let _ = DeleteDC(memory);
                        ReleaseDC(None, screen);
                        return Err(error);
                    }
                };
            let previous = SelectObject(memory, bitmap.into());
            Ok(Self {
                area,
                screen,
                memory,
                bitmap,
                previous,
                bits,
                last: Vec::new(),
                cursor: Cursor::default(),
            })
        }
    }

    fn stride(&self) -> usize {
        (self.area.right - self.area.left) as usize * 4
    }

    fn pixels(&self) -> &[u8] {
        let length = self.stride() * (self.area.bottom - self.area.top) as usize;
        // The section lives as long as the bitmap.
        unsafe { std::slice::from_raw_parts(self.bits.cast(), length) }
    }

    fn update(&mut self, milliseconds: u32) -> Result<bool> {
        unsafe {
            let (width, height) = (
                self.area.right - self.area.left,
                self.area.bottom - self.area.top,
            );
            // GDI has no change notification, so look about 30 times a second.
            std::thread::sleep(std::time::Duration::from_millis(u64::from(
                milliseconds.max(16),
            )));
            BitBlt(
                self.memory,
                0,
                0,
                width,
                height,
                Some(self.screen),
                self.area.left,
                self.area.top,
                SRCCOPY | CAPTUREBLT,
            )?;
            self.cursor.draw(self.memory, &self.area);
            if self.last == self.pixels() {
                return Ok(false);
            }
            let mut last = std::mem::take(&mut self.last);
            last.clear();
            last.extend_from_slice(self.pixels());
            self.last = last;
            Ok(true)
        }
    }
}

impl Drop for Gdi {
    fn drop(&mut self) {
        unsafe {
            SelectObject(self.memory, self.previous);
            let _ = DeleteObject(self.bitmap.into());
            let _ = DeleteDC(self.memory);
            ReleaseDC(None, self.screen);
        }
    }
}

/// Remembers the hot spot of the current shape, because asking for it creates two bitmaps.
#[derive(Default)]
struct Cursor {
    shape: isize,
    hotspot: (i32, i32),
}

impl Cursor {
    fn draw(&mut self, dc: HDC, area: &RECT) {
        unsafe {
            let mut info = CURSORINFO {
                cbSize: size_of::<CURSORINFO>() as u32,
                ..Default::default()
            };
            if GetCursorInfo(&mut info).is_err()
                || info.flags != CURSOR_SHOWING
                || info.hCursor.is_invalid()
            {
                return;
            }
            if self.shape != info.hCursor.0 as isize {
                self.shape = info.hCursor.0 as isize;
                self.hotspot = hotspot(info.hCursor);
            }
            let (x, y) = (
                info.ptScreenPos.x - area.left - self.hotspot.0,
                info.ptScreenPos.y - area.top - self.hotspot.1,
            );
            let _ = DrawIconEx(dc, x, y, info.hCursor.into(), 0, 0, 0, None, DI_NORMAL);
        }
    }
}

fn hotspot(cursor: HCURSOR) -> (i32, i32) {
    unsafe {
        let mut icon = ICONINFO::default();
        if GetIconInfo(cursor.into(), &mut icon).is_err() {
            return (0, 0);
        }
        for bitmap in [icon.hbmMask, icon.hbmColor] {
            if !bitmap.is_invalid() {
                let _ = DeleteObject(bitmap.into());
            }
        }
        (icon.xHotspot as i32, icon.yHotspot as i32)
    }
}
