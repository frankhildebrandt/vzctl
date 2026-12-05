//! Access tokens, scopes and endpoint defaults for the vzctl MCP HTTP server.
//!
//! The token store is shared by the `vzctl mcp token` CLI (writer) and the
//! `vzctl-mcp http` server (reader). Only SHA-256 digests are persisted; the
//! secret is shown once at creation time.

mod endpoint;
mod scope;
mod secret;
mod store;

pub use endpoint::{endpoint_url, listen_address, DEFAULT_LISTEN, PROTOCOL_VERSION, SERVICE_LABEL};
pub use scope::Scope;
pub use store::{IssuedToken, StoreError, TokenRecord, TokenStore};
