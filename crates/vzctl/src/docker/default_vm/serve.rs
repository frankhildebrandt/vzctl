//! `vzctl docker default serve`: the Mac side of the default Docker VM. The
//! supervisor keeps it running; it ends when its stdin closes.
use super::relay::{self, Open};
use super::tunnel::Tunnel;
use super::{ensure_for_use, ports, PROJECT};
use crate::docker::transport::docker_vm_running;
use crate::exit::EXIT_OPERATION;
use crate::failure::Failure;
use std::path::{Path, PathBuf};
use std::sync::mpsc::{sync_channel, Receiver, SyncSender};
use std::sync::{Arc, Mutex, PoisonError};
use std::thread;
use std::time::Duration;

/// How soon a VM started without the socket gets its ports forwarded.
const VM_CHECK_INTERVAL: Duration = Duration::from_secs(5);

/// The Docker socket for programs on the Mac.
pub(super) fn socket_path(state_dir: &Path) -> PathBuf {
    state_dir.join("docker.sock")
}

/// Serves until accepting connections fails or stdin closes.
pub(super) fn run(state_dir: &Path) -> Failure {
    let failed = |message| Failure::new(EXIT_OPERATION, message);
    let socket = socket_path(state_dir);
    let listener = match relay::listen(&socket) {
        Ok(listener) => listener,
        Err(message) => return failed(message),
    };
    let tunnel = match Tunnel::new(state_dir) {
        Ok(tunnel) => Arc::new(tunnel),
        Err(message) => return failed(message),
    };
    let (connected, wake) = sync_channel(1);
    {
        let (tunnel, state_dir) = (tunnel.clone(), state_dir.to_path_buf());
        thread::spawn(move || forward_ports(&tunnel, &state_dir, &wake));
    }
    {
        let (tunnel, socket) = (tunnel.clone(), socket.clone());
        thread::spawn(move || exit_with_stdin(&tunnel, &socket));
    }
    println!("listening: {}", socket.display());
    let error = relay::serve(
        &listener,
        opener(tunnel, state_dir.to_path_buf(), connected),
    );
    failed(format!("{}: {error}", socket.display()))
}

/// Brings the VM up, one caller at a time: Docker clients open several
/// connections at once, and only the first may start it.
fn opener(tunnel: Arc<Tunnel>, state_dir: PathBuf, connected: SyncSender<()>) -> Arc<Open> {
    let starting = Mutex::new(());
    Arc::new(move || {
        let _starting = starting.lock().unwrap_or_else(PoisonError::into_inner);
        ensure_for_use(&state_dir).map_err(|failure| failure.message)?;
        tunnel.ensure()?;
        let _ = connected.try_send(());
        Ok(tunnel.engine().to_path_buf())
    })
}

/// Forwards ports whenever the VM runs; never starts it.
fn forward_ports(tunnel: &Tunnel, state_dir: &Path, wake: &Receiver<()>) {
    let mut reported = None;
    loop {
        if docker_vm_running(PROJECT, state_dir) == Some(true) {
            let problem = tunnel
                .ensure()
                .and_then(|()| ports::follow(tunnel, state_dir))
                .err();
            if problem != reported {
                if let Some(problem) = &problem {
                    eprintln!("default Docker ports: {problem}");
                }
                reported = problem;
            }
        }
        let _ = wake.recv_timeout(VM_CHECK_INTERVAL);
    }
}

/// The supervisor holds the other end of stdin, so this process never
/// outlives it.
fn exit_with_stdin(tunnel: &Tunnel, socket: &Path) {
    let _ = std::io::copy(&mut std::io::stdin(), &mut std::io::sink());
    tunnel.close();
    let _ = std::fs::remove_file(socket);
    std::process::exit(0);
}
