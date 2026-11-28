//! `vzctl` binary: process setup only; commands live in the library.
use std::process::ExitCode;

fn main() -> ExitCode {
    // Piped stdout (UI/supervisor) must not abort the process on EPIPE.
    vzctl::ignore_sigpipe();
    vzctl::run(std::env::args().skip(1))
}
