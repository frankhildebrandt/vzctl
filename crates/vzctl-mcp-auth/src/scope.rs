//! Ordered access scopes: `read` < `control` < `admin`.

use serde::{Deserialize, Serialize};
use std::fmt;
use std::str::FromStr;

/// Permission level of an MCP access token. Higher scopes include lower ones.
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum Scope {
    /// Status, inspect, logs and read-only queries.
    Read,
    /// Lifecycle, apply, guest exec and unit control.
    Control,
    /// Host services, deletion, purge and the generic `vzctl` passthrough.
    Admin,
}

impl Scope {
    /// All scopes in ascending order.
    pub const ALL: [Scope; 3] = [Scope::Read, Scope::Control, Scope::Admin];

    /// Returns true when a token with this scope may use a tool requiring `required`.
    pub fn allows(self, required: Scope) -> bool {
        self >= required
    }

    /// Stable lowercase name used on the wire and in the token store.
    pub fn as_str(self) -> &'static str {
        match self {
            Scope::Read => "read",
            Scope::Control => "control",
            Scope::Admin => "admin",
        }
    }
}

impl fmt::Display for Scope {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(self.as_str())
    }
}

impl FromStr for Scope {
    type Err = String;

    fn from_str(value: &str) -> Result<Self, Self::Err> {
        Scope::ALL
            .into_iter()
            .find(|scope| scope.as_str() == value)
            .ok_or_else(|| format!("unknown scope: {value} (expected read, control or admin)"))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn higher_scopes_include_lower_ones() {
        assert!(Scope::Admin.allows(Scope::Read));
        assert!(Scope::Control.allows(Scope::Control));
        assert!(!Scope::Read.allows(Scope::Control));
        assert!(!Scope::Control.allows(Scope::Admin));
    }

    #[test]
    fn parses_wire_names() {
        assert_eq!("control".parse::<Scope>(), Ok(Scope::Control));
        assert!("root".parse::<Scope>().is_err());
    }
}
