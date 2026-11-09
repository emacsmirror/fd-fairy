// SPDX-License-Identifier: GPL-3.0-or-later

//! Transport primitives for AF_UNIX stream processes with SCM_RIGHTS support.
//!
//! The public, process-like API lives in `fd-fairy.el`.  This module
//! owns the socket, the reader thread, the queue, and the wakeup channel
//! created with Emacs's `open_channel` (Emacs 28+).
//!
//! Design notes:
//!
//! - The reader thread never calls Lisp.  It pushes events onto a mutex-guarded
//!   queue and writes a single coalesced wakeup byte to the pipe process.  The
//!   pipe process's filter drains the queue on the main thread.
//! - Received descriptors are moved into `FdHandle` user-ptrs, which close them
//!   on GC or by `fd-fairy-up-close-fd`.
//! - A bounded queue provides backpressure: the reader waits when 4 MiB are
//!   queued, and is released by `fd-fairy-up-recv` or by close.

use std::cell::RefCell;
use std::collections::VecDeque;
use std::ffi::CString;
use std::io::{self, Write};
use std::mem::{size_of, size_of_val, zeroed};
use std::os::fd::{AsRawFd, FromRawFd, IntoRawFd, OwnedFd, RawFd};
use std::os::unix::net::UnixStream;
use std::ptr;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Condvar, Mutex};
use std::thread::{self, JoinHandle};

use emacs::{defun, Env, IntoLisp, Result, Value};

/// Maximum bytes buffered in the reader queue before the reader blocks.
const MAX_QUEUED_BYTES: usize = 4 * 1024 * 1024;

/// Size of one recvmsg read.
const READ_CHUNK: usize = 64 * 1024;

/// Maximum number of descriptors accepted in one recvmsg control buffer.
const MAX_FDS_PER_READ: usize = 256;

/// Wakeup writes are coalesced: one pending byte is enough for any number of
/// queued events.
const WAKEUP_BYTE: &[u8] = b"\0";

#[derive(Debug)]
enum Event {
    Data(Vec<u8>, Vec<OwnedFd>),
}

#[derive(Debug, Clone)]
enum Status {
    Open,
    /// Clean remote EOF (`None`) or an error message.
    Closed(Option<String>),
}

struct Queue {
    events: VecDeque<Event>,
    bytes: usize,
    status: Status,
}

/// State shared between the Lisp-facing handle and the reader thread.
struct Shared {
    queue: Mutex<Queue>,
    space: Condvar,
    wakeup: Mutex<Option<Box<dyn Write + Send + Sync>>>,
    wakeup_pending: AtomicBool,
}

impl Shared {
    fn new() -> Self {
        Self {
            queue: Mutex::new(Queue {
                events: VecDeque::new(),
                bytes: 0,
                status: Status::Open,
            }),
            space: Condvar::new(),
            wakeup: Mutex::new(None),
            wakeup_pending: AtomicBool::new(false),
        }
    }

    fn is_open(&self) -> bool {
        matches!(self.queue.lock().unwrap().status, Status::Open)
    }

    /// Write at most one wakeup byte until Lisp acknowledges the previous one.
    fn wake(&self) {
        if self.wakeup_pending.swap(true, Ordering::SeqCst) {
            return;
        }
        if let Some(writer) = self.wakeup.lock().unwrap().as_mut() {
            // EPIPE is expected during teardown.  Interrupted is retried by
            // write_all.  Never let a wakeup failure take down the reader.
            let _ = writer.write_all(WAKEUP_BYTE);
        }
    }

    /// Clear the wakeup latch.  Returns true if events are queued, so the caller
    /// can drain once more without waiting for another wakeup.
    fn clear_wakeup(&self) -> bool {
        let queue = self.queue.lock().unwrap();
        self.wakeup_pending.store(false, Ordering::SeqCst);
        !queue.events.is_empty()
    }

    fn push_data(&self, data: &[u8], fds: Vec<OwnedFd>) {
        let mut queue = self.queue.lock().unwrap();
        while queue.bytes > 0
            && queue.bytes + data.len() > MAX_QUEUED_BYTES
            && matches!(queue.status, Status::Open)
        {
            queue = self.space.wait(queue).unwrap();
        }
        if !matches!(queue.status, Status::Open) {
            // Dropping `fds` closes them.
            return;
        }
        queue.bytes += data.len();
        queue.events.push_back(Event::Data(data.to_vec(), fds));
        drop(queue);
        self.wake();
    }

    /// The reader observed EOF or an error.
    fn finish(&self, error: Option<String>) {
        let mut queue = self.queue.lock().unwrap();
        if matches!(queue.status, Status::Open) {
            queue.status = Status::Closed(error);
        }
        drop(queue);
        self.space.notify_all();
        self.wake();
    }

    /// Local close: discard queued events (closing their fds) and mark closed.
    fn close(&self) {
        let mut queue = self.queue.lock().unwrap();
        if matches!(queue.status, Status::Open) {
            queue.status = Status::Closed(None);
        }
        queue.events.clear();
        queue.bytes = 0;
        drop(queue);
        self.space.notify_all();
        // Wake once during teardown so the pipe filter can notice that the
        // facade is gone (weak table) and delete the pipe process.
        self.wake();
    }

    fn status_value<'e>(&self, env: &'e Env) -> Result<Value<'e>> {
        let status = {
            let queue = self.queue.lock().unwrap();
            queue.status.clone()
        };
        match status {
            Status::Open => env.intern("open"),
            Status::Closed(None) => env.intern("closed"),
            Status::Closed(Some(message)) => {
                let symbol = env.intern("error")?;
                env.cons(symbol, message.as_str())
            }
        }
    }
}

/// A connected `AF_UNIX` stream socket.
///
/// Exposed to Lisp as an opaque `user-ptr` (wrapped in a `RefCell` by the
/// `#[defun(user_ptr)]` macro).  Dropping it shuts the socket down and joins
/// the reader thread.
pub struct Conn {
    stream: Mutex<Option<UnixStream>>,
    shared: Arc<Shared>,
    reader: Mutex<Option<JoinHandle<()>>>,
    closed: AtomicBool,
}

impl Conn {
    fn live(&self) -> bool {
        !self.closed.load(Ordering::SeqCst)
            && self.stream.lock().unwrap().is_some()
            && self.shared.is_open()
    }

    fn send(&self, data: &[u8], fds: &[RawFd]) -> io::Result<()> {
        if data.is_empty() {
            if fds.is_empty() {
                return Ok(());
            }
            return Err(io::Error::new(
                io::ErrorKind::InvalidInput,
                "cannot send file descriptors without any data",
            ));
        }

        let guard = self.stream.lock().unwrap();
        let stream = guard.as_ref().ok_or_else(|| {
            io::Error::new(io::ErrorKind::NotConnected, "process is closed")
        })?;
        let fd = stream.as_raw_fd();
        let mut offset = 0;
        let mut first = true;
        while offset < data.len() {
            let chunk = &data[offset..];
            let n = if first && !fds.is_empty() {
                sendmsg_with_fds(fd, chunk, fds)?
            } else {
                send_bytes(fd, chunk)?
            };
            if n == 0 {
                return Err(io::Error::new(
                    io::ErrorKind::WriteZero,
                    "send returned 0 bytes",
                ));
            }
            offset += n;
            first = false;
        }
        Ok(())
    }

    fn close(&self) {
        if self.closed.swap(true, Ordering::SeqCst) {
            return;
        }

        self.shared.close();

        // Drop the wakeup writer before joining.  The reader no longer needs
        // it, and closing our copy is part of teardown.
        *self.shared.wakeup.lock().unwrap() = None;

        let stream = self.stream.lock().unwrap().take();
        if let Some(stream) = stream {
            unsafe {
                libc::shutdown(stream.as_raw_fd(), libc::SHUT_RDWR);
            }
            // Dropping the stream closes the descriptor.
            drop(stream);
        }

        if let Some(reader) = self.reader.lock().unwrap().take() {
            let _ = reader.join();
        }
    }
}

impl Drop for Conn {
    fn drop(&mut self) {
        self.close();
    }
}

fn send_bytes(fd: RawFd, data: &[u8]) -> io::Result<usize> {
    loop {
        let n = unsafe {
            libc::send(
                fd,
                data.as_ptr() as *const libc::c_void,
                data.len(),
                libc::MSG_NOSIGNAL,
            )
        };
        if n >= 0 {
            return Ok(n as usize);
        }
        let err = io::Error::last_os_error();
        if err.kind() == io::ErrorKind::Interrupted {
            continue;
        }
        return Err(err);
    }
}

fn sendmsg_with_fds(fd: RawFd, data: &[u8], fds: &[RawFd]) -> io::Result<usize> {
    let fd_bytes = size_of_val(fds);
    let space = unsafe { libc::CMSG_SPACE(fd_bytes as libc::c_uint) } as usize;
    // `Vec<u64>` guarantees alignment suitable for `struct cmsghdr`.
    let words = space.div_ceil(size_of::<u64>());
    let mut control = vec![0u64; words];

    let mut iov = libc::iovec {
        iov_base: data.as_ptr() as *mut libc::c_void,
        iov_len: data.len(),
    };
    let mut msg: libc::msghdr = unsafe { zeroed() };
    msg.msg_iov = &mut iov;
    msg.msg_iovlen = 1;
    msg.msg_control = control.as_mut_ptr() as *mut libc::c_void;
    msg.msg_controllen = space as _;

    unsafe {
        let cmsg = libc::CMSG_FIRSTHDR(&msg);
        if cmsg.is_null() {
            return Err(io::Error::new(
                io::ErrorKind::InvalidInput,
                "control message buffer is too small",
            ));
        }
        (*cmsg).cmsg_level = libc::SOL_SOCKET;
        (*cmsg).cmsg_type = libc::SCM_RIGHTS;
        (*cmsg).cmsg_len = libc::CMSG_LEN(fd_bytes as libc::c_uint) as _;
        ptr::copy_nonoverlapping(
            fds.as_ptr() as *const u8,
            libc::CMSG_DATA(cmsg),
            fd_bytes,
        );
    }

    loop {
        let n = unsafe { libc::sendmsg(fd, &msg, libc::MSG_NOSIGNAL) };
        if n >= 0 {
            return Ok(n as usize);
        }
        let err = io::Error::last_os_error();
        if err.kind() == io::ErrorKind::Interrupted {
            continue;
        }
        return Err(err);
    }
}

fn recvmsg(fd: RawFd, buffer: &mut [u8]) -> io::Result<(usize, Vec<OwnedFd>)> {
    let fd_bytes = MAX_FDS_PER_READ * size_of::<RawFd>();
    let space = unsafe { libc::CMSG_SPACE(fd_bytes as libc::c_uint) } as usize;
    let words = space.div_ceil(size_of::<u64>());
    let mut control = vec![0u64; words];

    let mut iov = libc::iovec {
        iov_base: buffer.as_mut_ptr() as *mut libc::c_void,
        iov_len: buffer.len(),
    };
    let mut msg: libc::msghdr = unsafe { zeroed() };
    msg.msg_iov = &mut iov;
    msg.msg_iovlen = 1;
    msg.msg_control = control.as_mut_ptr() as *mut libc::c_void;
    msg.msg_controllen = control.len() * size_of::<u64>();

    let n = loop {
        let n = unsafe { libc::recvmsg(fd, &mut msg, libc::MSG_CMSG_CLOEXEC) };
        if n >= 0 {
            break n as usize;
        }
        let err = io::Error::last_os_error();
        if err.kind() == io::ErrorKind::Interrupted {
            continue;
        }
        return Err(err);
    };

    if msg.msg_flags & libc::MSG_CTRUNC != 0 {
        // Parse and close whatever we did receive; never leak descriptors.
        let _ = take_fds(&msg);
        return Err(io::Error::new(
            io::ErrorKind::InvalidData,
            "ancillary data was truncated",
        ));
    }

    let fds = take_fds(&msg)?;
    Ok((n, fds))
}

fn take_fds(msg: &libc::msghdr) -> io::Result<Vec<OwnedFd>> {
    let mut fds = Vec::new();
    unsafe {
        let mut cmsg = libc::CMSG_FIRSTHDR(msg);
        while !cmsg.is_null() {
            if (*cmsg).cmsg_level == libc::SOL_SOCKET
                && (*cmsg).cmsg_type == libc::SCM_RIGHTS
            {
                let header_len = libc::CMSG_LEN(0) as usize;
                let total_len = (*cmsg).cmsg_len as usize;
                if total_len < header_len {
                    return Err(io::Error::new(
                        io::ErrorKind::InvalidData,
                        "invalid SCM_RIGHTS control message",
                    ));
                }
                let data_len = total_len - header_len;
                let count = data_len / size_of::<RawFd>();
                let data = libc::CMSG_DATA(cmsg) as *const RawFd;
                for index in 0..count {
                    let raw = *data.add(index);
                    fds.push(OwnedFd::from_raw_fd(raw));
                }
            }
            cmsg = libc::CMSG_NXTHDR(msg, cmsg);
        }
    }
    Ok(fds)
}

fn read_loop(shared: Arc<Shared>, stream: UnixStream) {
    let fd = stream.as_raw_fd();
    let mut buffer = vec![0u8; READ_CHUNK];
    loop {
        match recvmsg(fd, &mut buffer) {
            Ok((0, _)) => {
                shared.finish(None);
                break;
            }
            Ok((n, fds)) => shared.push_data(&buffer[..n], fds),
            Err(error) if error.kind() == io::ErrorKind::Interrupted => continue,
            Err(error) => {
                shared.finish(Some(error.to_string()));
                break;
            }
        }
    }
}

/// A file descriptor owned by Lisp.
///
/// The descriptor is closed when this handle is garbage-collected, or
/// explicitly by `fd-fairy-up-close-fd`.
pub struct FdHandle {
    fd: RawFd,
    closed: AtomicBool,
}

impl FdHandle {
    fn from_owned(fd: OwnedFd) -> Self {
        Self {
            fd: fd.into_raw_fd(),
            closed: AtomicBool::new(false),
        }
    }

    fn close(&self) {
        if !self.closed.swap(true, Ordering::SeqCst) {
            unsafe {
                libc::close(self.fd);
            }
        }
    }

    fn write_at(&self, data: &[u8], offset: i64) -> io::Result<usize> {
        if offset < 0 {
            return Err(io::Error::new(io::ErrorKind::InvalidInput, "negative file offset"));
        }
        let fd = self.number()?;
        let mut written = 0usize;
        while written < data.len() {
            let remaining = &data[written..];
            let ret = unsafe {
                libc::pwrite(
                    fd,
                    remaining.as_ptr() as *const libc::c_void,
                    remaining.len(),
                    offset + written as i64,
                )
            };
            if ret < 0 {
                let error = io::Error::last_os_error();
                if error.kind() == io::ErrorKind::Interrupted {
                    continue;
                }
                return Err(error);
            }
            if ret == 0 {
                return Err(io::Error::new(io::ErrorKind::WriteZero, "pwrite wrote zero bytes"));
            }
            written += ret as usize;
        }
        Ok(written)
    }

    fn number(&self) -> io::Result<RawFd> {
        if self.closed.load(Ordering::SeqCst) {
            Err(io::Error::new(
                io::ErrorKind::NotConnected,
                "file descriptor is closed",
            ))
        } else {
            Ok(self.fd)
        }
    }
}

impl Drop for FdHandle {
    fn drop(&mut self) {
        if !self.closed.swap(true, Ordering::SeqCst) {
            unsafe {
                libc::close(self.fd);
            }
        }
    }
}

/// Copy a Lisp string's raw bytes.
///
/// Binary protocols need unibyte strings.  Emacs's `copy_string_contents`
/// preserves unibyte bytes including NUL, which is why this does not go through
/// `String`.
fn lisp_string_bytes(data: Value<'_>) -> Result<Vec<u8>> {
    let env = data.env;
    if env.call("multibyte-string-p", (data,))?.is_not_nil() {
        return Err(io::Error::new(
            io::ErrorKind::InvalidInput,
            "expected a unibyte string; binary protocols must use unibyte data",
        )
        .into());
    }
    let len: i64 = env.call("string-bytes", (data,))?.into_rust()?;
    if len < 0 {
        return Err(io::Error::new(io::ErrorKind::InvalidInput, "negative string length").into());
    }
    let mut buffer = vec![0u8; len as usize + 1];
    let copied = data.copy_string_contents(&mut buffer)?;
    Ok(copied.to_vec())
}

/// Create a unibyte Lisp string, preserving arbitrary bytes.
fn make_unibyte<'e>(env: &'e Env, bytes: &[u8]) -> Result<Value<'e>> {
    let raw_env = env.raw();
    let function = unsafe { (*raw_env).make_unibyte_string }.ok_or_else(|| {
        io::Error::new(
            io::ErrorKind::Unsupported,
            "make_unibyte_string is unavailable",
        )
    })?;
    let pointer = if bytes.is_empty() {
        std::ptr::NonNull::<u8>::dangling().as_ptr()
    } else {
        bytes.as_ptr()
    };
    let raw = unsafe {
        function(
            raw_env,
            pointer as *const libc::c_char,
            bytes.len() as isize,
        )
    };
    Ok(unsafe { Value::new(raw, env) })
}

fn lisp_fd_list(fds: Value<'_>) -> Result<Vec<RawFd>> {
    let mut result = Vec::new();
    let mut rest = fds;
    while rest.is_not_nil() {
        let fd: i64 = rest.car()?;
        if fd < 0 || fd > i32::MAX as i64 {
            return Err(io::Error::new(
                io::ErrorKind::InvalidInput,
                format!("invalid file descriptor: {fd}"),
            )
            .into());
        }
        result.push(fd as RawFd);
        rest = rest.cdr()?;
    }
    Ok(result)
}

/// Connect to an `AF_UNIX` stream socket at PATH.
#[defun(user_ptr)]
fn fd_fairy_up_connect(path: String) -> Result<Conn> {
    let stream = UnixStream::connect(&path)?;

    // A wedged peer must not block Emacs forever in a synchronous send.
    // Best effort: some platforms may reject this, and that is fine.
    let tv = libc::timeval {
        tv_sec: 2,
        tv_usec: 0,
    };
    unsafe {
        libc::setsockopt(
            stream.as_raw_fd(),
            libc::SOL_SOCKET,
            libc::SO_SNDTIMEO,
            &tv as *const _ as *const libc::c_void,
            size_of::<libc::timeval>() as libc::socklen_t,
        );
    }

    Ok(Conn {
        stream: Mutex::new(Some(stream)),
        shared: Arc::new(Shared::new()),
        reader: Mutex::new(None),
        closed: AtomicBool::new(false),
    })
}

/// Start the reader thread, using PIPE-PROCESS for wakeups.
#[defun]
fn fd_fairy_up_start(env: &Env, conn: &Conn, pipe_process: Value<'_>) -> Result<()> {
    let mut reader_slot = conn.reader.lock().unwrap();
    if reader_slot.is_some() {
        return Err(io::Error::new(
            io::ErrorKind::AlreadyExists,
            "reader thread is already running",
        )
        .into());
    }
    if !conn.live() {
        return Err(io::Error::new(io::ErrorKind::NotConnected, "process is closed").into());
    }

    let stream = conn
        .stream
        .lock()
        .unwrap()
        .as_ref()
        .ok_or_else(|| io::Error::new(io::ErrorKind::NotConnected, "process is closed"))?
        .try_clone()?;

    let writer = env.open_channel(pipe_process)?;
    *conn.shared.wakeup.lock().unwrap() = Some(Box::new(writer));

    let shared = Arc::clone(&conn.shared);
    let reader = thread::Builder::new()
        .name("fd-fairy-reader".to_owned())
        .spawn(move || read_loop(shared, stream))?;
    *reader_slot = Some(reader);
    Ok(())
}

/// Send DATA, with FDS attached as `SCM_RIGHTS` ancillary data.
///
/// FDS is a list of integers; the Lisp facade converts fd handles first.
/// The caller keeps ownership of the descriptors.
#[defun]
fn fd_fairy_up_send(conn: &Conn, data: Value<'_>, fds: Value<'_>) -> Result<()> {
    if !conn.live() {
        return Err(io::Error::new(io::ErrorKind::NotConnected, "process is closed").into());
    }
    let bytes = lisp_string_bytes(data)?;
    let fds = lisp_fd_list(fds)?;
    conn.send(&bytes, &fds)?;
    Ok(())
}

/// Pop one received event.
///
/// Returns `(data BYTES FDS)` where FDS is a list of owned fd handles, or nil
/// when the queue is empty.
#[defun]
fn fd_fairy_up_recv<'e>(env: &'e Env, conn: &Conn) -> Result<Value<'e>> {
    let event = {
        let mut queue = conn.shared.queue.lock().unwrap();
        let event = queue.events.pop_front();
        if let Some(Event::Data(bytes, _)) = &event {
            queue.bytes -= bytes.len();
        }
        event
    };
    conn.shared.space.notify_all();

    match event {
        None => Ok(false.into_lisp(env)?),
        Some(Event::Data(bytes, fds)) => {
            let data = make_unibyte(env, &bytes)?;
            let mut fd_values = Vec::with_capacity(fds.len());
            for fd in fds {
                fd_values.push(RefCell::new(FdHandle::from_owned(fd)).into_lisp(env)?);
            }
            let fds_list = env.list(&fd_values[..])?;
            let symbol = env.intern("data")?;
            env.list([symbol, data, fds_list])
        }
    }
}

/// Clear the coalesced wakeup latch.  Returns true if more events are queued.
#[defun]
fn fd_fairy_up_clear_wakeup(conn: &Conn) -> Result<bool> {
    Ok(conn.shared.clear_wakeup())
}

/// Return `open`, `closed`, or `(error . MESSAGE)`.
#[defun]
fn fd_fairy_up_status<'e>(env: &'e Env, conn: &Conn) -> Result<Value<'e>> {
    conn.shared.status_value(env)
}

/// Close the connection.  Idempotent and safe to call from any Lisp code.
#[defun]
fn fd_fairy_up_close(conn: &Conn) -> Result<()> {
    conn.close();
    Ok(())
}

/// Return non-nil while the socket has not been closed.
#[defun]
fn fd_fairy_up_live_p(conn: &Conn) -> Result<bool> {
    Ok(conn.live())
}

/// Open PATH and return an owned fd handle.
#[defun(user_ptr)]
fn fd_fairy_up_open_file(path: String) -> Result<FdHandle> {
    let c_path = CString::new(path).map_err(|_| {
        io::Error::new(io::ErrorKind::InvalidInput, "path contains a NUL byte")
    })?;
    let fd = unsafe { libc::open(c_path.as_ptr(), libc::O_RDWR | libc::O_CLOEXEC) };
    if fd < 0 {
        return Err(io::Error::last_os_error().into());
    }
    Ok(FdHandle {
        fd,
        closed: AtomicBool::new(false),
    })
}

/// Write DATA to the descriptor at OFFSET using pwrite.
#[defun]
fn fd_fairy_up_write_fd(handle: &FdHandle, data: Value<'_>, offset: i64) -> Result<i64> {
    let bytes = lisp_string_bytes(data)?;
    Ok(handle.write_at(&bytes, offset)? as i64)
}

/// Return the raw descriptor number.  Intended for tests and debugging.
#[defun]
fn fd_fairy_up_fd_number(handle: &FdHandle) -> Result<i64> {
    Ok(handle.number()? as i64)
}

/// Close an fd handle.  Idempotent.
#[defun]
fn fd_fairy_up_close_fd(handle: &FdHandle) -> Result<()> {
    handle.close();
    Ok(())
}

/// Return non-nil if VALUE is any user-ptr.
///
/// The transport does not have a distinct runtime tag per user-ptr type in the
/// public module API, so this accepts any user-ptr.  The facade only passes
/// its own fd handles here.
#[defun]
fn fd_fairy_up_fd_p(value: Value<'_>) -> Result<bool> {
    Ok(value.env.call("user-ptrp", (value,))?.is_not_nil())
}
