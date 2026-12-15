//! Smoke test of the C ABI through its exported functions (as a C caller would use them):
//! versioning rule, cancellable pairing, PEM/fingerprint pinning, stats, decode-failure
//! reporting and the clock. Needs no host: the "host" is a local socket that accepts and stays
//! silent, or a closed port.
#![allow(clippy::unwrap_used, clippy::expect_used)] // test code

use std::ffi::{c_char, c_void, CStr};
use std::mem::{offset_of, size_of};
use std::net::TcpListener;
use std::ptr::{null, null_mut};
use std::sync::atomic::{AtomicU32, Ordering};
use std::sync::{Condvar, Mutex};
use std::time::{Duration, Instant};

use desk_stream::*;

fn identity() -> *mut ds_identity {
    let mut id = null_mut();
    assert_eq!(unsafe { ds_identity_generate(c"ffi-smoke".as_ptr(), &raw mut id) }, ds_status::DS_OK);
    id
}

fn last_error() -> String {
    unsafe { CStr::from_ptr(ds_last_error_message()) }.to_string_lossy().into_owned()
}

fn pair_params(host: &CStr, port: u16, pin: &CStr) -> ds_pair_params {
    ds_pair_params {
        size: size_of::<ds_pair_params>() as u32,
        host: host.as_ptr(),
        http_port: port,
        pin: pin.as_ptr(),
        device_name: c"ffi-smoke".as_ptr(),
    }
}

fn empty_result() -> ds_pair_result {
    ds_pair_result {
        size: size_of::<ds_pair_result>() as u32,
        server_fingerprint: [0; 32],
        https_port: 0,
        server_cert_pem: ds_buffer { data: null_mut(), len: 0 },
    }
}

#[test]
fn version_and_clock() {
    assert_eq!(ds_abi_version(), 2);
    assert_eq!(DS_ABI_VERSION, 2);
    let a = ds_clock_now_ns();
    std::thread::sleep(Duration::from_millis(2));
    let b = ds_clock_now_ns();
    assert!(b >= a + 1_000_000, "{a} {b}");
}

#[test]
fn pairing_can_be_cancelled_during_a_silent_request() {
    // Accepts and never answers, like a host waiting for the operator's PIN.
    let l = TcpListener::bind("127.0.0.1:0").unwrap();
    let port = l.local_addr().unwrap().port();
    let _hold = std::thread::spawn(move || {
        let conns: Vec<_> = l.incoming().take(2).collect();
        std::thread::sleep(Duration::from_secs(5));
        drop(conns);
    });
    let id = identity();
    let params = pair_params(c"127.0.0.1", port, c"1234");
    let mut op = null_mut();
    assert_eq!(unsafe { ds_pair_begin(id, &raw const params, &raw mut op) }, ds_status::DS_OK);
    unsafe { ds_identity_free(id) }; // the operation keeps its own reference
    let mut out = empty_result();
    assert_eq!(unsafe { ds_pair_wait(op, 0, &raw mut out) }, ds_status::DS_ERR_PENDING);
    assert_eq!(unsafe { ds_pair_wait(op, 50, &raw mut out) }, ds_status::DS_ERR_PENDING);
    assert!(last_error().contains("in progress"));

    // A second thread blocks in wait-forever; cancel must wake it.
    let op_addr = op as usize;
    let waiter = std::thread::spawn(move || {
        let t0 = Instant::now();
        let st = unsafe { ds_pair_wait(op_addr as *mut ds_pair_op, DS_WAIT_FOREVER, null_mut()) };
        (st, t0.elapsed())
    });
    std::thread::sleep(Duration::from_millis(100));
    assert_eq!(unsafe { ds_pair_cancel(op) }, ds_status::DS_OK);
    let (st, waited) = waiter.join().unwrap();
    assert_eq!(st, ds_status::DS_ERR_CANCELLED);
    assert!(waited < Duration::from_secs(2), "{waited:?}");
    // The outcome is sticky and the result struct untouched.
    assert_eq!(unsafe { ds_pair_wait(op, 0, &raw mut out) }, ds_status::DS_ERR_CANCELLED);
    assert!(out.server_cert_pem.data.is_null());
    assert_eq!(unsafe { ds_pair_cancel(op) }, ds_status::DS_OK); // idempotent
    unsafe { ds_pair_free(op) };
}

#[test]
fn pairing_failures_and_argument_checks() {
    let id = identity();
    let mut op = null_mut();
    // Bad PIN: rejected before any I/O.
    let p = pair_params(c"127.0.0.1", 1, c"12a4");
    assert_eq!(unsafe { ds_pair_begin(id, &raw const p, &raw mut op) }, ds_status::DS_ERR_INVALID_ARGUMENT);
    assert!(op.is_null());
    // size smaller than v1.
    let mut small = pair_params(c"127.0.0.1", 1, c"1234");
    small.size = 4;
    assert_eq!(unsafe { ds_pair_begin(id, &raw const small, &raw mut op) }, ds_status::DS_ERR_INVALID_ARGUMENT);
    assert!(last_error().contains("size"));
    assert_eq!(unsafe { ds_pair_begin(id, null(), &raw mut op) }, ds_status::DS_ERR_INVALID_ARGUMENT);
    assert_eq!(unsafe { ds_pair_wait(null_mut(), 0, null_mut()) }, ds_status::DS_ERR_INVALID_ARGUMENT);

    // Closed port: the operation finishes on its own with an I/O error.
    let closed = {
        let l = TcpListener::bind("127.0.0.1:0").unwrap();
        l.local_addr().unwrap().port()
    };
    let p = pair_params(c"127.0.0.1", closed, c"1234");
    assert_eq!(unsafe { ds_pair_begin(id, &raw const p, &raw mut op) }, ds_status::DS_OK);
    let mut out = empty_result();
    assert_eq!(unsafe { ds_pair_wait(op, 10_000, &raw mut out) }, ds_status::DS_ERR_IO);
    assert_eq!(unsafe { ds_pair_cancel(op) }, ds_status::DS_OK); // no effect after completion
    assert_eq!(unsafe { ds_pair_wait(op, 0, &raw mut out) }, ds_status::DS_ERR_IO);
    unsafe { ds_pair_free(op) };

    // Freeing a running operation cancels it without blocking.
    let l = TcpListener::bind("127.0.0.1:0").unwrap();
    let p = pair_params(c"127.0.0.1", l.local_addr().unwrap().port(), c"1234");
    assert_eq!(unsafe { ds_pair_begin(id, &raw const p, &raw mut op) }, ds_status::DS_OK);
    let t0 = Instant::now();
    unsafe { ds_pair_free(op) };
    assert!(t0.elapsed() < Duration::from_millis(500));
    unsafe { ds_identity_free(id) };
}

#[derive(Default)]
struct Events {
    terminated: Mutex<Option<(ds_termination, ds_status, String)>>,
    done: Condvar,
    stages: AtomicU32,
}

unsafe extern "C" fn on_stage(user: *mut c_void, _e: *const ds_stage_event) {
    let ev = unsafe { &*(user as *const Events) };
    ev.stages.fetch_add(1, Ordering::SeqCst);
}

unsafe extern "C" fn on_terminated(
    user: *mut c_void,
    reason: ds_termination,
    status: ds_status,
    _host: u32,
    msg: *const c_char,
) {
    let ev = unsafe { &*(user as *const Events) };
    let m = unsafe { CStr::from_ptr(msg) }.to_string_lossy().into_owned();
    *ev.terminated.lock().unwrap() = Some((reason, status, m));
    ev.done.notify_all();
}

fn config(host: &CStr, port: u16) -> ds_session_config {
    ds_session_config {
        size: size_of::<ds_session_config>() as u32,
        host: host.as_ptr(),
        http_port: port,
        https_port: port,
        server_fingerprint: [0; 32],
        app_id: 0,
        width: 1280,
        height: 720,
        fps: 60,
        bitrate_kbps: 10_000,
        codecs: [ds_codec::DS_CODEC_H264 as u8, 0, 0, 0],
        packet_size: 0,
        flags: 0,
        server_cert_pem: null(),
        server_cert_pem_len: 0,
    }
}

#[test]
fn session_pinning_stats_and_decode_failure() {
    let id = identity();
    let (mut cert, mut key) = (ds_buffer { data: null_mut(), len: 0 }, ds_buffer { data: null_mut(), len: 0 });
    assert_eq!(unsafe { ds_identity_export_pem(id, &raw mut cert, &raw mut key) }, ds_status::DS_OK);
    // Any certificate serves as "the host's" here: pinning is checked before any I/O.
    let pem = unsafe { std::slice::from_raw_parts(cert.data, cert.len) }.to_vec();
    let closed = {
        let l = TcpListener::bind("127.0.0.1:0").unwrap();
        l.local_addr().unwrap().port()
    };
    let events = Box::new(Events::default());
    let cbs = ds_callbacks {
        size: size_of::<ds_callbacks>() as u32,
        user_data: (&raw const *events).cast_mut().cast(),
        on_video_au: None,
        on_stage: Some(on_stage),
        on_stats: None,
        on_terminated: Some(on_terminated),
    };
    let mut s = null_mut();

    // Neither fingerprint nor PEM.
    let cfg = config(c"127.0.0.1", closed);
    assert_eq!(
        unsafe { ds_session_start(id, &raw const cfg, &raw const cbs, &raw mut s) },
        ds_status::DS_ERR_INVALID_ARGUMENT
    );
    // Garbage PEM.
    let mut cfg = config(c"127.0.0.1", closed);
    cfg.server_cert_pem = b"junk".as_ptr();
    cfg.server_cert_pem_len = 4;
    assert_eq!(
        unsafe { ds_session_start(id, &raw const cfg, &raw const cbs, &raw mut s) },
        ds_status::DS_ERR_MALFORMED
    );
    // PEM and a different fingerprint.
    let mut cfg = config(c"127.0.0.1", closed);
    cfg.server_cert_pem = pem.as_ptr();
    cfg.server_cert_pem_len = pem.len();
    cfg.server_fingerprint = [7; 32];
    assert_eq!(
        unsafe { ds_session_start(id, &raw const cfg, &raw const cbs, &raw mut s) },
        ds_status::DS_ERR_INVALID_ARGUMENT
    );
    assert!(last_error().contains("does not match"));
    // size below v1.
    let mut cfg = config(c"127.0.0.1", closed);
    cfg.size = 16;
    assert_eq!(
        unsafe { ds_session_start(id, &raw const cfg, &raw const cbs, &raw mut s) },
        ds_status::DS_ERR_INVALID_ARGUMENT
    );
    // A v1 caller: size = v1 layout, fingerprint pinning; the v2 PEM fields are not read even
    // if the memory after the v1 prefix holds garbage.
    let mut cfg = config(c"127.0.0.1", closed);
    cfg.size = offset_of!(ds_session_config, server_cert_pem) as u32;
    cfg.server_fingerprint = [7; 32];
    cfg.server_cert_pem = 1 as *const u8; // must be ignored
    cfg.server_cert_pem_len = 99;
    assert_eq!(unsafe { ds_session_start(id, &raw const cfg, &raw const cbs, &raw mut s) }, ds_status::DS_OK);
    unsafe { ds_session_free(s) };
    *events.terminated.lock().unwrap() = None;

    // v2 caller pinning by PEM only. The host port is closed, so the session fails with an I/O
    // error after start returns.
    let mut cfg = config(c"127.0.0.1", closed);
    cfg.server_cert_pem = pem.as_ptr();
    cfg.server_cert_pem_len = pem.len();
    let before = ds_clock_now_ns();
    assert_eq!(unsafe { ds_session_start(id, &raw const cfg, &raw const cbs, &raw mut s) }, ds_status::DS_OK);
    // Decode failures can be reported at any time while the session exists.
    assert_eq!(unsafe { ds_session_report_decode_failure(s, 0) }, ds_status::DS_OK);
    {
        let g = events.terminated.lock().unwrap();
        let (g, _) = events.done.wait_timeout_while(g, Duration::from_secs(15), |t| t.is_none()).unwrap();
        let (reason, status, msg) = g.clone().expect("on_terminated");
        assert_eq!(reason, ds_termination::DS_TERM_FAILED);
        assert_eq!(status, ds_status::DS_ERR_IO, "{msg}");
    }

    // Stats: full v2 struct.
    let mut st = ds_stats { size: size_of::<ds_stats>() as u32, ..Default::default() };
    assert_eq!(unsafe { ds_session_get_stats(s, &raw mut st) }, ds_status::DS_OK);
    assert_eq!(st.size as usize, size_of::<ds_stats>());
    assert!(st.start_ns >= before && st.start_ns <= ds_clock_now_ns());
    assert_eq!(st.decode_failures, 1);
    assert_eq!(st.frames_delivered, 0);
    // A v1 caller: the library fills only the v1 prefix and says so in `size`.
    let v1 = offset_of!(ds_stats, start_ns);
    let mut st = ds_stats { size: v1 as u32, start_ns: 0xAAAA, decode_failures: 0xBBBB, ..Default::default() };
    assert_eq!(unsafe { ds_session_get_stats(s, &raw mut st) }, ds_status::DS_OK);
    assert_eq!(st.size as usize, v1);
    assert_eq!((st.start_ns, st.decode_failures), (0xAAAA, 0xBBBB));
    assert!(st.elapsed_us > 0);
    // Too small.
    let mut st = ds_stats { size: 8, ..Default::default() };
    assert_eq!(unsafe { ds_session_get_stats(s, &raw mut st) }, ds_status::DS_ERR_INVALID_ARGUMENT);

    // After stop: IDR / decode-failure report → TERMINATED; stats still readable.
    assert_eq!(unsafe { ds_session_stop(s, 0) }, ds_status::DS_OK);
    assert_eq!(unsafe { ds_session_stop(s, 0) }, ds_status::DS_OK);
    assert_eq!(unsafe { ds_session_report_decode_failure(s, 1) }, ds_status::DS_ERR_TERMINATED);
    assert_eq!(unsafe { ds_session_request_idr(s) }, ds_status::DS_ERR_TERMINATED);
    let mut st = ds_stats { size: size_of::<ds_stats>() as u32, ..Default::default() };
    assert_eq!(unsafe { ds_session_get_stats(s, &raw mut st) }, ds_status::DS_OK);
    unsafe { ds_session_free(s) };

    unsafe {
        ds_buffer_free(&raw mut cert);
        ds_buffer_free(&raw mut key);
        ds_identity_free(id);
    }
    drop(events);
}
