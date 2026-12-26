use serde_json::{json, Value};
use std::io::{BufRead, BufReader, Read, Write};
use std::os::unix::net::{UnixListener, UnixStream};
use std::process::{Command, Output};
use std::thread;
use std::time::Duration;

const LOG: &[u8] = b"event: line\ndata: {\"text\":\"ready\"}\n\n";

fn follow(status: u16, mux: bool, bytes: Vec<u8>) -> Output {
    let state = tempfile::tempdir_in("/tmp").unwrap();
    let supervisor = UnixListener::bind(state.path().join("vz.sock")).unwrap();
    let path = state.path().join("log.sock");
    let helper = UnixListener::bind(&path).unwrap();
    let probe = path.clone();
    let server = thread::spawn(move || {
        let (mut stream, _) = supervisor.accept().unwrap();
        let mut line = String::new();
        BufReader::new(&stream).read_line(&mut line).unwrap();
        let request: Value = serde_json::from_str(&line).unwrap();
        assert_eq!(request["method"], "vm.agent.services.stream");
        assert_eq!(request["params"]["name"], "app");
        let mut result = json!({"status":status, "socket":path, "upgraded":true});
        if mux {
            assert_eq!(request["params"]["mux"], true);
            result["mux"] = json!(true);
        }
        let reply = json!({"jsonrpc":"2.0", "id":request["id"], "result":result});
        writeln!(stream, "{reply}").unwrap();
        drop(stream);
        let (mut reader, _) = helper.accept().unwrap();
        // An HTTP error must release the one-shot socket, even for an idle source.
        // Reject the wakeup connection sent by the test after the CLI has exited.
        if status == 404 {
            // macOS may reject setsockopt if the peer has already hung up.
            let _ = reader.set_read_timeout(Some(Duration::from_secs(5)));
            assert_eq!(reader.read(&mut [0]).unwrap(), 0);
        } else if status == 503 {
            // Even a well-formed SSE body of an error response is not a log.
            let _ = reader.write_all(LOG);
        } else {
            reader.write_all(&bytes).unwrap();
        }
    });
    let output = Command::new(env!("CARGO_BIN_EXE_vzctl"))
        .env("VZCTL_STATE_DIR", state.path())
        .args(["vm", "logs", "web", "--source", "app", "-f"])
        .output()
        .unwrap();
    if let Ok(mut wakeup) = UnixStream::connect(probe) {
        let _ = wakeup.write_all(b"x");
    }
    server.join().unwrap();
    output
}

fn frame(kind: u8, payload: &[u8]) -> Vec<u8> {
    let mut bytes = vec![kind];
    bytes.extend((payload.len() as u32).to_le_bytes());
    bytes.extend(payload);
    bytes
}

#[test]
fn follow_rejects_http_errors_and_releases_the_helper() {
    for (status, error) in [(503, "HTTP 503"), (404, "not found")] {
        let output = follow(status, false, vec![]);
        assert_eq!(output.status.code(), Some(18));
        assert!(output.stdout.is_empty());
        assert!(String::from_utf8_lossy(&output.stderr).contains(error));
    }
}

#[test]
fn follow_supports_legacy_raw_streams() {
    let output = follow(200, false, LOG.to_vec());
    assert!(output.status.success());
    assert_eq!(output.stdout, b"ready\n");
}

#[test]
fn follow_rejects_malformed_frames_without_printing_their_payload() {
    for bytes in [
        frame(1, LOG),
        vec![2, 1, 0, 16, 0],
        vec![2, 8, 0, 0, 0, b'x'],
    ] {
        let output = follow(200, true, bytes);
        assert_eq!(output.status.code(), Some(18));
        assert!(output.stdout.is_empty());
        assert!(!output.stderr.is_empty());
    }
}

#[test]
fn follow_needs_a_successful_exit_frame_when_mux_is_negotiated() {
    for (payload, success) in [
        (Some(&[0, 0, 0, 0][..]), true),
        (Some(&[1, 0, 0, 0][..]), false),
        (Some(b"0".as_slice()), true),
        (Some(b"1".as_slice()), false),
        (Some(b"?".as_slice()), false),
        (None, false),
    ] {
        let mut bytes = frame(2, &LOG[..10]);
        bytes.extend(frame(2, &LOG[10..]));
        if let Some(payload) = payload {
            bytes.extend(frame(5, payload));
        }
        let output = follow(200, true, bytes);
        assert_eq!(output.status.code(), Some(if success { 0 } else { 18 }));
        assert_eq!(output.stdout, b"ready\n");
        assert_eq!(output.stderr.is_empty(), success);
    }
}
