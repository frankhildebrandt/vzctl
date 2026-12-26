//! `docker.sock` on the Mac: brings the default Docker VM up for every
//! connection and joins it with the Docker socket in the guest.
use serde_json::json;
use std::fs;
use std::io::{self, Read, Write};
use std::net::Shutdown;
use std::os::unix::fs::PermissionsExt;
use std::os::unix::net::{UnixListener, UnixStream};
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::thread;

/// Yields the engine socket of the running VM, or why there is none.
pub(super) type Open = dyn Fn() -> Result<PathBuf, String> + Send + Sync;

/// Binds `path` for this user only; replaces the socket of a dead process.
pub(super) fn listen(path: &Path) -> Result<UnixListener, String> {
    if UnixStream::connect(path).is_ok() {
        return Err(format!("{} is already served", path.display()));
    }
    let _ = fs::remove_file(path);
    UnixListener::bind(path)
        .and_then(|listener| {
            fs::set_permissions(path, fs::Permissions::from_mode(0o600))?;
            Ok(listener)
        })
        .map_err(|error| format!("cannot listen on {}: {error}", path.display()))
}

/// Serves every connection in its own thread until accepting fails.
pub(super) fn serve(listener: &UnixListener, open: Arc<Open>) -> io::Error {
    loop {
        match listener.accept() {
            Ok((client, _)) => {
                let open = open.clone();
                thread::spawn(move || handle(&client, &*open));
            }
            Err(error) if error.kind() == io::ErrorKind::Interrupted => {}
            Err(error) => return error,
        }
    }
}

fn handle(client: &UnixStream, open: &Open) {
    let engine = open().and_then(|path| {
        UnixStream::connect(path).map_err(|error| format!("Docker does not answer: {error}"))
    });
    match engine {
        Ok(engine) => join(client, &engine),
        Err(message) => refuse(client, &message),
    }
}

/// Copies both directions; each end of stream is passed on separately, as
/// `docker run -i` closes its input before the output ends.
fn join(client: &UnixStream, engine: &UnixStream) {
    thread::scope(|scope| {
        scope.spawn(|| pump(engine, client));
        pump(client, engine);
    });
}

fn pump(mut from: &UnixStream, mut to: &UnixStream) {
    let _ = io::copy(&mut from, &mut to);
    let _ = to.shutdown(Shutdown::Write);
}

/// Answers the first request with the reason, as Docker clients show it.
fn refuse(mut client: &UnixStream, message: &str) {
    let body = json!({ "message": format!("vzctl: {message}") }).to_string();
    let _ = client.read(&mut [0; 8192]);
    let _ = write!(
        client,
        "HTTP/1.1 503 Service Unavailable\r\nContent-Type: application/json\r\n\
         Content-Length: {}\r\nConnection: close\r\n\r\n{body}",
        body.len()
    );
}

#[cfg(test)]
mod tests {
    use super::*;

    /// Serves `docker.sock` in a fresh directory and connects to it.
    fn connect(open: impl Fn(&Path) -> Result<PathBuf, String> + Send + Sync + 'static) -> Socket {
        let root = tempfile::tempdir_in("/tmp").unwrap();
        let path = root.path().join("docker.sock");
        let listener = listen(&path).unwrap();
        let dir = root.path().to_path_buf();
        thread::spawn(move || serve(&listener, Arc::new(move || open(&dir))));
        let client = UnixStream::connect(&path).unwrap();
        Socket { root, client }
    }

    struct Socket {
        root: tempfile::TempDir,
        client: UnixStream,
    }

    #[test]
    fn passes_data_after_the_client_closed_its_input() {
        let mut socket = connect(|dir| {
            let path = dir.join("engine");
            let engine = UnixListener::bind(&path).unwrap();
            thread::spawn(move || {
                let (mut stream, _) = engine.accept().unwrap();
                let mut request = String::new();
                stream.read_to_string(&mut request).unwrap();
                write!(stream, "got {request}").unwrap();
            });
            Ok(path)
        });
        socket.client.write_all(b"input").unwrap();
        socket.client.shutdown(Shutdown::Write).unwrap();
        let mut answer = String::new();
        socket.client.read_to_string(&mut answer).unwrap();
        assert_eq!(answer, "got input");
    }

    #[test]
    fn a_failed_start_is_a_docker_error_with_the_reason() {
        let mut socket = connect(|_| Err("the VM is \"disabled\"".into()));
        socket
            .client
            .write_all(b"GET /_ping HTTP/1.1\r\n\r\n")
            .unwrap();
        let mut answer = String::new();
        socket.client.read_to_string(&mut answer).unwrap();
        assert!(answer.starts_with("HTTP/1.1 503 "), "{answer}");
        assert!(
            answer.ends_with(r#"{"message":"vzctl: the VM is \"disabled\""}"#),
            "{answer}"
        );
    }

    /// Leaves a socket file nobody serves. A process that another test starts
    /// right now holds the listener a moment longer.
    fn dead_socket(path: &Path) {
        drop(UnixListener::bind(path).unwrap());
        while UnixStream::connect(path).is_ok() {
            thread::yield_now();
        }
    }

    #[test]
    fn only_a_dead_socket_is_replaced() {
        let socket = connect(|_| Err("unused".into()));
        let path = socket.root.path().join("docker.sock");
        assert!(listen(&path).unwrap_err().contains("already served"));
        let dead = socket.root.path().join("dead.sock");
        dead_socket(&dead);
        assert_eq!(
            listen(&dead).map(|_| fs::metadata(&dead).unwrap().permissions().mode() & 0o777),
            Ok(0o600)
        );
    }
}
