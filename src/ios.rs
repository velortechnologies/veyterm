//! Single-owner C bridge. Swift calls all entry points serially on the main actor.
use crate::shared::Cli;
use std::{
    ffi::{CStr, CString, c_char},
    io,
    sync::mpsc,
};
struct Client {
    commands: mpsc::Sender<serde_json::Value>,
    events: mpsc::Receiver<CString>,
}
unsafe fn string(p: *const c_char) -> String {
    unsafe { CStr::from_ptr(p) }.to_string_lossy().into_owned()
}
#[unsafe(no_mangle)]
unsafe extern "C" fn vt_start(
    host: *const c_char,
    secret: *const c_char,
    pin: *const c_char,
) -> *mut Client {
    let (endpoint, token, pin) = unsafe { (string(host), string(secret), string(pin)) };
    let (commands, rx) = mpsc::channel();
    let (tx, events) = mpsc::sync_channel(4);
    std::thread::spawn(move || {
        let cli = Cli {
            endpoint,
            tls_sha256: (!pin.is_empty()).then_some(pin),
            tls_insecure: false,
            verbose: false,
            log: None,
            user_avatar: None,
            agent_avatar: None,
            session: None,
        };
        let result = crate::gui::run(cli, token, rx, |s| {
            tx.send(CString::new(s).map_err(io::Error::other)?)
                .map_err(|_| io::ErrorKind::BrokenPipe.into())
        });
        if result.is_err() {
            let _ = tx.send(c"{\"type\":\"fatal\"}".to_owned());
        }
    });
    Box::into_raw(Box::new(Client { commands, events }))
}
#[unsafe(no_mangle)]
unsafe extern "C" fn vt_send(client: *mut Client, p: *const c_char) {
    if let Ok(v) = serde_json::from_slice(unsafe { CStr::from_ptr(p) }.to_bytes()) {
        let _ = unsafe { &*client }.commands.send(v);
    }
}
#[unsafe(no_mangle)]
unsafe extern "C" fn vt_next(client: *mut Client) -> *mut c_char {
    unsafe { &*client }
        .events
        .try_recv()
        .map(CString::into_raw)
        .unwrap_or_default()
}
#[unsafe(no_mangle)]
unsafe extern "C" fn vt_release(p: *mut c_char) {
    drop(unsafe { CString::from_raw(p) })
}
#[unsafe(no_mangle)]
unsafe extern "C" fn vt_stop(client: *mut Client) {
    drop(unsafe { Box::from_raw(client) })
}
