//! The one CLI failure type: a stable exit code (see [`crate::exit`]) plus a
//! human-readable message. Command modules return it from parse/run paths
//! and render it into their JSON envelope or stderr.

#[derive(Clone, Debug, Eq, PartialEq)]
pub(crate) struct Failure {
    pub(crate) code: u8,
    pub(crate) message: String,
}

impl Failure {
    pub(crate) fn new(code: u8, message: impl Into<String>) -> Self {
        Self {
            code,
            message: message.into(),
        }
    }
}
