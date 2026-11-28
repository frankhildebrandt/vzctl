use super::*;

pub(super) fn terminal_winsize() -> (u16, u16) {
    let mut size = libc::winsize {
        ws_row: 0,
        ws_col: 0,
        ws_xpixel: 0,
        ws_ypixel: 0,
    };
    // SAFETY: TIOCGWINSZ writes one `winsize` into the exclusively borrowed `size`.
    let ok = unsafe { libc::ioctl(libc::STDOUT_FILENO, libc::TIOCGWINSZ, &mut size) } == 0;
    let cols = if ok && size.ws_col > 0 {
        size.ws_col
    } else {
        80
    };
    let rows = if ok && size.ws_row > 0 {
        size.ws_row
    } else {
        24
    };
    (cols, rows)
}

pub(super) const MUX_STDIN: u8 = 0x01;
pub(super) const MUX_STDOUT: u8 = 0x02;
pub(super) const MUX_RESIZE: u8 = 0x04;
pub(super) const MUX_EXIT: u8 = 0x05;
pub(super) const MUX_STDIN_EOF: u8 = 0x06;

const MUX_HEADER_LEN: usize = 5;
const MUX_MAX_PAYLOAD: usize = 1_048_576;

pub(super) fn write_mux_frame(
    stream: &mut UnixStream,
    frame_type: u8,
    payload: &[u8],
) -> Result<(), Failure> {
    if payload.len() > MUX_MAX_PAYLOAD {
        return Err(Failure::new(EXIT_OPERATION, "mux frame exceeds 1 MiB"));
    }
    let mut frame = Vec::with_capacity(MUX_HEADER_LEN + payload.len());
    frame.push(frame_type);
    frame.extend_from_slice(&(payload.len() as u32).to_le_bytes());
    frame.extend_from_slice(payload);
    write_all_polling(stream, &frame)
        .map_err(|error| Failure::new(EXIT_SUPERVISOR, format!("mux write: {error}")))
}

/// Interactive exec TTY over the helper's mux protocol; returns the guest
/// exit status (0 on Ctrl-P Ctrl-Q detach).
pub(super) fn mux_tty_session(stream: &mut UnixStream) -> Result<u8, Failure> {
    interactive_session(stream, Framing::Mux(FrameReader::default()))
}

/// Byte-transparent serial console session (ends on detach, stdin EOF or hangup).
pub(super) fn raw_console_session(stream: &mut UnixStream) -> Result<(), Failure> {
    interactive_session(stream, Framing::Raw).map(|_| ())
}

/// Incremental decoder for `[type u8][len u32 LE][payload]` frames. Bytes are
/// buffered across reads, so a frame split over several non-blocking reads is
/// never lost or desynchronized (#87 F53).
#[derive(Debug, Default)]
pub(super) struct FrameReader {
    buffer: Vec<u8>,
}

impl FrameReader {
    pub(super) fn push(&mut self, bytes: &[u8]) {
        self.buffer.extend_from_slice(bytes);
    }

    /// Next complete frame, `Ok(None)` if more bytes are needed.
    pub(super) fn next_frame(&mut self) -> Result<Option<(u8, Vec<u8>)>, Failure> {
        if self.buffer.len() < MUX_HEADER_LEN {
            return Ok(None);
        }
        let length = u32::from_le_bytes(self.buffer[1..5].try_into().unwrap()) as usize;
        if length > MUX_MAX_PAYLOAD {
            return Err(Failure::new(EXIT_SUPERVISOR, "mux frame exceeds 1 MiB"));
        }
        if self.buffer.len() < MUX_HEADER_LEN + length {
            return Ok(None);
        }
        let frame_type = self.buffer[0];
        let payload = self.buffer[MUX_HEADER_LEN..MUX_HEADER_LEN + length].to_vec();
        self.buffer.drain(..MUX_HEADER_LEN + length);
        Ok(Some((frame_type, payload)))
    }
}

/// Wire format of an interactive session.
pub(super) enum Framing {
    /// Serial console: plain bytes both ways.
    Raw,
    /// Exec TTY: framed stdout/exit from the helper, framed stdin to it.
    Mux(FrameReader),
}

impl Framing {
    /// Handle socket bytes; `Some(code)` ends the session.
    pub(super) fn on_output(
        &mut self,
        bytes: &[u8],
        stdout: &mut dyn std::io::Write,
    ) -> Result<Option<u8>, Failure> {
        let write = |stdout: &mut dyn std::io::Write, bytes: &[u8]| {
            stdout
                .write_all(bytes)
                .and_then(|_| stdout.flush())
                .map_err(|error| Failure::new(EXIT_OPERATION, error.to_string()))
        };
        match self {
            Framing::Raw => write(stdout, bytes).map(|_| None),
            Framing::Mux(reader) => {
                reader.push(bytes);
                while let Some((frame_type, payload)) = reader.next_frame()? {
                    match frame_type {
                        MUX_STDOUT => write(stdout, &payload)?,
                        MUX_EXIT => {
                            let status = payload
                                .get(0..4)
                                .map(|bytes| i32::from_le_bytes(bytes.try_into().unwrap()))
                                .unwrap_or(0);
                            return Ok(Some(status.clamp(0, 255) as u8));
                        }
                        _ => return Err(Failure::new(EXIT_SUPERVISOR, "unexpected mux frame")),
                    }
                }
                Ok(None)
            }
        }
    }

    /// The peer closed the socket.
    pub(super) fn on_hangup(&self) -> Result<u8, Failure> {
        match self {
            Framing::Raw => Ok(0),
            Framing::Mux(_) => Err(Failure::new(
                EXIT_SUPERVISOR,
                "mux connection closed before exit status",
            )),
        }
    }

    fn send_input(&self, stream: &mut UnixStream, bytes: &[u8]) -> Result<(), Failure> {
        if bytes.is_empty() {
            return Ok(());
        }
        match self {
            Framing::Raw => write_all_polling(stream, bytes)
                .map_err(|error| Failure::new(EXIT_SUPERVISOR, format!("console write: {error}"))),
            Framing::Mux(_) => write_mux_frame(stream, MUX_STDIN, bytes),
        }
    }

    /// Local stdin reached EOF; `Some(code)` ends the session.
    fn on_stdin_eof(&self, stream: &mut UnixStream) -> Result<Option<u8>, Failure> {
        match self {
            Framing::Raw => Ok(Some(0)),
            Framing::Mux(_) => write_mux_frame(stream, MUX_STDIN_EOF, &[]).map(|_| None),
        }
    }
}

/// `write_all` that also works on a non-blocking socket (waits for POLLOUT).
fn write_all_polling(stream: &mut UnixStream, mut bytes: &[u8]) -> std::io::Result<()> {
    use std::io::Write as IoWrite;
    use std::os::fd::AsRawFd;
    while !bytes.is_empty() {
        match stream.write(bytes) {
            Ok(0) => return Err(std::io::ErrorKind::WriteZero.into()),
            Ok(count) => bytes = &bytes[count..],
            Err(error) if error.kind() == std::io::ErrorKind::Interrupted => {}
            Err(error) if error.kind() == std::io::ErrorKind::WouldBlock => {
                let mut pollfd = libc::pollfd {
                    fd: stream.as_raw_fd(),
                    events: libc::POLLOUT,
                    revents: 0,
                };
                // SAFETY: `pollfd` is a valid, exclusively borrowed array of
                // length 1 for the duration of the call.
                unsafe { libc::poll(&mut pollfd, 1, -1) };
            }
            Err(error) => return Err(error),
        }
    }
    Ok(())
}

/// Put stdin into raw mode if it is a TTY; restored when the guard drops.
fn enter_raw_mode() -> Result<TerminalRestore, Failure> {
    let stdin_fd = libc::STDIN_FILENO;
    let mut original = std::mem::MaybeUninit::<libc::termios>::uninit();
    // SAFETY: tcgetattr writes a full termios into the provided buffer on
    // success (return 0); it is only read via assume_init in that case.
    let had_tty = unsafe { libc::tcgetattr(stdin_fd, original.as_mut_ptr()) } == 0;
    // SAFETY: initialized by the successful tcgetattr above.
    let original = had_tty.then(|| unsafe { original.assume_init() });
    if let Some(mut raw) = original {
        // SAFETY: `raw` is a valid, initialized termios owned by this frame.
        unsafe { libc::cfmakeraw(&mut raw) };
        // SAFETY: `raw` outlives the call; tcsetattr only reads it.
        if unsafe { libc::tcsetattr(stdin_fd, libc::TCSANOW, &raw) } != 0 {
            return Err(Failure::new(EXIT_OPERATION, "cannot set raw terminal mode"));
        }
    }
    Ok(TerminalRestore(original))
}

/// One poll loop for console and exec TTY sessions: blocks on socket and
/// (while open) stdin, drains the socket, forwards stdin with Ctrl-P Ctrl-Q
/// detach. Stdin EOF is handled once and stdin is then no longer polled, so
/// a closed stdin cannot spin the loop (#87 F53).
fn interactive_session(stream: &mut UnixStream, mut framing: Framing) -> Result<u8, Failure> {
    use std::io::Read;
    use std::os::fd::{AsRawFd, FromRawFd};

    let _restore = enter_raw_mode()?;
    stream
        .set_nonblocking(true)
        .map_err(|error| Failure::new(EXIT_SUPERVISOR, error.to_string()))?;
    // Read fd 0 unbuffered: std's buffered Stdin could hold bytes poll(2)
    // no longer reports, delaying input until the next keypress.
    // SAFETY: fd 0 stays open for the whole process; ManuallyDrop ensures this
    // borrowed File never closes it.
    let mut stdin =
        std::mem::ManuallyDrop::new(unsafe { std::fs::File::from_raw_fd(libc::STDIN_FILENO) });
    let mut stdout = std::io::stdout();
    let mut detach = ConsoleDetachState::default();
    let mut stdin_open = true;
    let mut buffer = [0_u8; 8192];
    loop {
        let mut fds = [
            libc::pollfd {
                fd: stream.as_raw_fd(),
                events: libc::POLLIN,
                revents: 0,
            },
            libc::pollfd {
                fd: libc::STDIN_FILENO,
                events: libc::POLLIN,
                revents: 0,
            },
        ];
        let nfds: libc::nfds_t = if stdin_open { 2 } else { 1 };
        // SAFETY: `fds` is a valid array with at least `nfds` entries that is
        // exclusively borrowed for the duration of the call.
        let ready = unsafe { libc::poll(fds.as_mut_ptr(), nfds, -1) };
        if ready < 0 {
            let error = std::io::Error::last_os_error();
            if error.kind() == std::io::ErrorKind::Interrupted {
                continue;
            }
            return Err(Failure::new(EXIT_OPERATION, format!("poll: {error}")));
        }

        if fds[0].revents & (libc::POLLIN | libc::POLLHUP | libc::POLLERR) != 0 {
            loop {
                match stream.read(&mut buffer) {
                    Ok(0) => return framing.on_hangup(),
                    Ok(count) => {
                        if let Some(code) = framing.on_output(&buffer[..count], &mut stdout)? {
                            return Ok(code);
                        }
                    }
                    Err(error) if error.kind() == std::io::ErrorKind::WouldBlock => break,
                    Err(error) if error.kind() == std::io::ErrorKind::Interrupted => {}
                    Err(error) => {
                        return Err(Failure::new(
                            EXIT_SUPERVISOR,
                            format!("session read: {error}"),
                        ));
                    }
                }
            }
        }
        if fds[0].revents & libc::POLLNVAL != 0 {
            return Err(Failure::new(EXIT_SUPERVISOR, "session socket closed"));
        }

        if !stdin_open {
            continue;
        }
        let stdin_events = fds[1].revents;
        let stdin_eof = if stdin_events & libc::POLLNVAL != 0 {
            true
        } else if stdin_events & (libc::POLLIN | libc::POLLHUP | libc::POLLERR) != 0 {
            match stdin.read(&mut buffer) {
                Ok(0) => true,
                Ok(count) => {
                    let mut forward = Vec::new();
                    let detached =
                        consume_console_stdin(&mut detach, &buffer[..count], &mut forward);
                    framing.send_input(stream, &forward)?;
                    if detached {
                        return Ok(0);
                    }
                    false
                }
                Err(error)
                    if matches!(
                        error.kind(),
                        std::io::ErrorKind::WouldBlock | std::io::ErrorKind::Interrupted
                    ) =>
                {
                    false
                }
                Err(error) => {
                    return Err(Failure::new(EXIT_OPERATION, format!("stdin read: {error}")));
                }
            }
        } else {
            false
        };
        if stdin_eof {
            stdin_open = false;
            if let Some(code) = framing.on_stdin_eof(stream)? {
                return Ok(code);
            }
        }
    }
}

pub(super) fn attach_vm(id: &str) -> Result<Value, Failure> {
    validate_vm_id(id)?;
    let path = console_socket_path(id);
    let mut stream = UnixStream::connect(&path).map_err(|error| {
        Failure::new(
            EXIT_SUPERVISOR,
            format!(
                "console socket {}: {error} (is the VM running?)",
                path.display()
            ),
        )
    })?;
    eprintln!("attached to {id} serial console (Ctrl-P Ctrl-Q to detach)");
    raw_console_session(&mut stream)?;
    Ok(json!({
        "apiVersion": API_VERSION,
        "command": "vm.attach",
        "status": "ok",
        "exit_code": 0,
        "summary": {
            "message": format!("detached from {id}"),
            "vm_id": id,
        },
    }))
}

pub(super) fn console_socket_path(id: &str) -> PathBuf {
    crate::state_dir()
        .join("helpers")
        .join(format!("{}.console.sock", socket_file_component(id)))
}

pub(super) fn state_file_component(value: &str) -> String {
    let prefix: String = value
        .chars()
        .map(|ch| {
            if ch.is_ascii_alphanumeric() || matches!(ch, '.' | '_' | '-') {
                ch
            } else {
                '_'
            }
        })
        .take(64)
        .collect();
    format!("{prefix}-{}", socket_file_component(value))
}

pub(super) fn socket_file_component(value: &str) -> String {
    let hash = value
        .as_bytes()
        .iter()
        .fold(0xcbf29ce484222325_u64, |hash, byte| {
            (hash ^ u64::from(*byte)).wrapping_mul(0x100000001b3)
        });
    format!("{hash:x}")
}

#[derive(Clone, Copy, Debug, Default, Eq, PartialEq)]
pub(super) struct ConsoleDetachState {
    pub(super) saw_ctrl_p: bool,
}

/// Returns `true` when the Docker-style detach sequence was completed.
pub(super) fn consume_console_stdin(
    state: &mut ConsoleDetachState,
    input: &[u8],
    forward: &mut Vec<u8>,
) -> bool {
    for &byte in input {
        if state.saw_ctrl_p {
            state.saw_ctrl_p = false;
            if byte == CONSOLE_CTRL_Q {
                return true;
            }
            forward.push(CONSOLE_CTRL_P);
            if byte != CONSOLE_CTRL_P {
                forward.push(byte);
            }
            continue;
        }
        if byte == CONSOLE_CTRL_P {
            state.saw_ctrl_p = true;
            continue;
        }
        forward.push(byte);
    }
    false
}

pub(super) struct TerminalRestore(pub(super) Option<libc::termios>);

impl Drop for TerminalRestore {
    fn drop(&mut self) {
        if let Some(termios) = self.0 {
            // SAFETY: restores the termios captured by tcgetattr; only read.
            unsafe {
                libc::tcsetattr(libc::STDIN_FILENO, libc::TCSANOW, &termios);
            }
        }
    }
}
