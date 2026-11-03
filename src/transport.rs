//! M1 transport primitives: connect, send bytes with optional file descriptors,
//! close, and owned file-descriptor handles.
//!
//! These functions are intentionally low-level.  The Emacs-facing process
//! semantics live in `unix-domain-process.el`.  See DESIGN.org, sections 4.2
//! and 5.
//!
//! Asynchronous receiving (the reader thread and `open_channel` wakeup) is M2;
//! this module only sends for now.

use std::ffi::CString;
use std::io;
use std::mem::{size_of, size_of_val, zeroed};
use std::os::unix::io::{AsRawFd, RawFd};
use std::os::unix::net::UnixStream;
use std::ptr;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::Mutex;

use emacs::{defun, Result, Value};

/// A connected `AF_UNIX` stream socket.
///
/// Exposed to Lisp as an opaque `user-ptr`.  The socket is closed when the
/// handle is garbage-collected, or explicitly by `up-close`.
pub struct Conn {
    stream: Mutex<Option<UnixStream>>,
    closed: AtomicBool,
}

impl Conn {
    fn close(&self) {
        if !self.closed.swap(true, Ordering::SeqCst) {
            let mut guard = self.stream.lock().unwrap();
            if let Some(stream) = guard.take() {
                unsafe {
                    libc::shutdown(stream.as_raw_fd(), libc::SHUT_RDWR);
                }
                // Dropping the stream closes the descriptor.
                drop(stream);
            }
        }
    }

    fn live(&self) -> bool {
        !self.closed.load(Ordering::SeqCst) && self.stream.lock().unwrap().is_some()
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

/// A file descriptor owned by Lisp.
///
/// The descriptor is closed when this handle is garbage-collected, or
/// explicitly by `up-close-fd`.  Never close it twice; the `closed` flag makes
/// that safe.
pub struct FdHandle {
    fd: RawFd,
    closed: AtomicBool,
}

impl FdHandle {
    fn close(&self) {
        if !self.closed.swap(true, Ordering::SeqCst) {
            unsafe {
                libc::close(self.fd);
            }
        }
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
    let mut buf = vec![0u8; len as usize + 1];
    let copied = data.copy_string_contents(&mut buf)?;
    Ok(copied.to_vec())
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
fn up_connect(path: String) -> Result<Conn> {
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
        closed: AtomicBool::new(false),
    })
}

/// Send DATA, with FDS attached as `SCM_RIGHTS` ancillary data.
///
/// FDS is a list of integers; the Lisp facade converts fd handles first.
/// The caller keeps ownership of the descriptors.
#[defun]
fn up_send(conn: &Conn, data: Value<'_>, fds: Value<'_>) -> Result<()> {
    if !conn.live() {
        return Err(io::Error::new(io::ErrorKind::NotConnected, "process is closed").into());
    }
    let bytes = lisp_string_bytes(data)?;
    let fds = lisp_fd_list(fds)?;
    conn.send(&bytes, &fds)?;
    Ok(())
}

/// Close the connection.  Idempotent and safe to call from any Lisp code.
#[defun]
fn up_close(conn: &Conn) -> Result<()> {
    conn.close();
    Ok(())
}

/// Return non-nil while the socket has not been closed.
#[defun]
fn up_live_p(conn: &Conn) -> Result<bool> {
    Ok(conn.live())
}

/// Open PATH and return an owned fd handle.
#[defun(user_ptr)]
fn up_open_file(path: String) -> Result<FdHandle> {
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

/// Return the raw descriptor number.  Intended for tests and debugging.
#[defun]
fn up_fd_number(handle: &FdHandle) -> Result<i64> {
    Ok(handle.number()? as i64)
}

/// Close an fd handle.  Idempotent.
#[defun]
fn up_close_fd(handle: &FdHandle) -> Result<()> {
    handle.close();
    Ok(())
}

/// Return non-nil if VALUE is any user-ptr.
///
/// The transport does not have a distinct runtime tag per user-ptr type in the
/// public module API, so this accepts any user-ptr.  The facade only passes
/// its own fd handles here.
#[defun]
fn up_fd_p(value: Value<'_>) -> Result<bool> {
    Ok(value.env.call("user-ptrp", (value,))?.is_not_nil())
}
