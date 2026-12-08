//! Validation of Git sources (`spec.sources`). A missing checkout is runtime
//! state (`missing` in `stack sources status`), not a config error.
use super::*;
use crate::config::{SourceConfig, AUTO_BRANCH};
use std::time::Duration;

const MIN_POLL: Duration = Duration::from_secs(30);
const MAX_POLL: Duration = Duration::from_secs(24 * 3600);
const MAX_HOOKS: usize = 16;

pub(super) fn validate_sources(environment: &Environment, issues: &mut Vec<ValidationIssue>) {
    for (name, source) in &environment.spec.sources {
        let base = json_path_key("$.spec.sources", name);
        if !valid_source_name(name) {
            issues.push(ValidationIssue::new(
                &base,
                "source name must be 1-32 characters: lowercase alphanumeric or dash, starting alphanumeric",
                "semantic",
            ));
        }
        validate_origin(&base, source, issues);
        validate_branch(&base, source, issues);
        validate_poll(&base, source, issues);
        validate_hooks(
            &format!("{base}.hooks.preApply"),
            &source.hooks.pre_apply,
            issues,
        );
        validate_hooks(
            &format!("{base}.hooks.postApply"),
            &source.hooks.post_apply,
            issues,
        );
    }
}

/// Source names double as directory names of managed clones.
pub(crate) fn valid_source_name(name: &str) -> bool {
    let mut chars = name.chars();
    chars
        .next()
        .is_some_and(|first| first.is_ascii_lowercase() || first.is_ascii_digit())
        && name.len() <= 32
        && chars.all(|c| c.is_ascii_lowercase() || c.is_ascii_digit() || c == '-')
}

fn validate_origin(base: &str, source: &SourceConfig, issues: &mut Vec<ValidationIssue>) {
    match (&source.path, &source.url) {
        (Some(_), Some(_)) | (None, None) => issues.push(ValidationIssue::new(
            base,
            "source needs exactly one of `path` (local checkout) or `url` (managed clone)",
            "semantic",
        )),
        (Some(path), None) if path.trim().is_empty() || path.contains('\0') => {
            issues.push(ValidationIssue::new(
                format!("{base}.path"),
                "path must be a non-empty directory path",
                "semantic",
            ))
        }
        (None, Some(url)) if !valid_remote_url(url) => issues.push(ValidationIssue::new(
            format!("{base}.url"),
            "url must be https://, ssh://, file:// or scp-like user@host:path and contain no password",
            "semantic",
        )),
        _ => {}
    }
}

/// Accepts the remote forms `git clone` understands, but rejects embedded
/// passwords so secrets never land in a committed config.
pub(crate) fn valid_remote_url(url: &str) -> bool {
    if url.chars().any(|c| c.is_whitespace() || c.is_control()) {
        return false;
    }
    if let Some(rest) = url.strip_prefix("https://") {
        let authority = rest.split('/').next().unwrap_or_default();
        return !authority.is_empty() && !authority.contains('@') && rest.contains('/');
    }
    if let Some(rest) = url.strip_prefix("ssh://") {
        let authority = rest.split('/').next().unwrap_or_default();
        let user = authority
            .rsplit_once('@')
            .map(|(user, _)| user)
            .unwrap_or_default();
        return !authority.is_empty() && !user.contains(':') && rest.contains('/');
    }
    if let Some(path) = url.strip_prefix("file://") {
        return path.starts_with('/');
    }
    scp_like(url)
}

/// `git@github.com:org/repo.git`: user without password, host, non-empty path.
fn scp_like(url: &str) -> bool {
    let Some((user_host, path)) = url.split_once(':') else {
        return false;
    };
    let Some((user, host)) = user_host.split_once('@') else {
        return false;
    };
    !user.is_empty() && !host.is_empty() && !host.contains('/') && !path.is_empty()
}

fn validate_branch(base: &str, source: &SourceConfig, issues: &mut Vec<ValidationIssue>) {
    let path = format!("{base}.branch");
    match (source.branch.as_deref(), source.url.is_some()) {
        (None | Some(AUTO_BRANCH), true) => issues.push(ValidationIssue::new(
            path,
            "a managed clone (`url`) needs a fixed branch; `auto` only follows local checkouts",
            "semantic",
        )),
        (Some(branch), _) if branch != AUTO_BRANCH && !valid_branch_name(branch) => issues.push(
            ValidationIssue::new(path, "branch is not a valid Git branch name", "semantic"),
        ),
        _ => {}
    }
}

/// Subset of `git check-ref-format --branch` that needs no Git binary.
pub(crate) fn valid_branch_name(branch: &str) -> bool {
    const FORBIDDEN: &[char] = &['~', '^', ':', '?', '*', '[', '\\', ' '];
    !branch.is_empty()
        && !branch.starts_with(['-', '/', '.'])
        && !branch.ends_with(['/', '.'])
        && !branch.ends_with(".lock")
        && !branch.contains("..")
        && !branch.contains("//")
        && !branch.contains("@{")
        && !branch
            .chars()
            .any(|c| c.is_control() || FORBIDDEN.contains(&c))
}

fn validate_poll(base: &str, source: &SourceConfig, issues: &mut Vec<ValidationIssue>) {
    let Some(poll) = &source.poll else { return };
    let in_range = source
        .poll_interval()
        .is_some_and(|interval| (MIN_POLL..=MAX_POLL).contains(&interval));
    if !in_range {
        issues.push(ValidationIssue::new(
            format!("{base}.poll"),
            format!("poll {poll:?} must be a duration between 30s and 24h, e.g. `5m`"),
            "semantic",
        ));
    }
}

fn validate_hooks(base: &str, hooks: &[String], issues: &mut Vec<ValidationIssue>) {
    if hooks.len() > MAX_HOOKS {
        issues.push(ValidationIssue::new(
            base,
            format!("at most {MAX_HOOKS} hook commands"),
            "semantic",
        ));
    }
    for (index, command) in hooks.iter().enumerate() {
        if command.trim().is_empty() || command.contains('\0') {
            issues.push(ValidationIssue::new(
                format!("{base}[{index}]"),
                "hook command must be a non-empty shell command",
                "semantic",
            ));
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    /// Validates the full fixture with `spec.sources` replaced by `sources`.
    fn validate_with(sources: Value) -> Result<Environment, Vec<ValidationIssue>> {
        let mut document: Value = serde_yaml::from_str(include_str!(
            "../../../tests/fixtures/validate/valid-full.yaml"
        ))
        .unwrap();
        document["spec"]["sources"] = sources;
        validate_source(&serde_yaml::to_string(&document).unwrap())
    }

    fn issue_paths(sources: Value) -> Vec<String> {
        validate_with(sources)
            .expect_err("config must be rejected")
            .into_iter()
            .map(|issue| issue.path)
            .collect()
    }

    #[test]
    fn accepts_local_checkout_and_managed_clone() {
        let environment = validate_with(json!({
            "self": {"path": ".", "poll": "5m", "hooks": {"postApply": ["make lab-update"]}},
            "app": {"url": "git@github.com:org/app.git", "branch": "main", "poll": "10m"},
        }))
        .unwrap();
        let sources = &environment.spec.sources;
        assert_eq!(sources["self"].fixed_branch(), None);
        assert_eq!(
            sources["self"].poll_interval(),
            Some(Duration::from_secs(300))
        );
        assert_eq!(sources["app"].fixed_branch(), Some("main"));
    }

    #[test]
    fn rejects_missing_or_both_origins() {
        assert_eq!(
            issue_paths(json!({"a": {"branch": "main"}})),
            ["$.spec.sources.a"]
        );
        assert_eq!(
            issue_paths(json!({"a": {"path": ".", "url": "https://h/x.git", "branch": "main"}})),
            ["$.spec.sources.a"]
        );
    }

    #[test]
    fn managed_clone_needs_fixed_branch() {
        for branch in [json!(null), json!("auto")] {
            let mut source = json!({"url": "https://github.com/org/app.git"});
            if !branch.is_null() {
                source["branch"] = branch;
            }
            assert_eq!(
                issue_paths(json!({"app": source})),
                ["$.spec.sources.app.branch"]
            );
        }
    }

    #[test]
    fn remote_urls_reject_passwords_and_unknown_schemes() {
        for url in [
            "https://github.com/org/app.git",
            "ssh://git@github.com/org/app.git",
            "git@github.com:org/app.git",
            "file:///Users/me/repos/app.git",
        ] {
            assert!(valid_remote_url(url), "{url}");
        }
        for url in [
            "https://user:token@github.com/org/app.git",
            "https://token@github.com/org/app.git",
            "ssh://git:pw@github.com/org/app.git",
            "http://github.com/org/app.git",
            "file://relative/app.git",
            "github.com/org/app.git",
            "git@github.com:",
        ] {
            assert!(!valid_remote_url(url), "{url}");
        }
    }

    #[test]
    fn rejects_bad_names_branches_polls_and_hooks() {
        assert_eq!(
            issue_paths(json!({"App": {"path": "."}})),
            ["$.spec.sources.App"]
        );
        assert_eq!(
            issue_paths(json!({"a": {"path": ".", "branch": "feat..x"}})),
            ["$.spec.sources.a.branch"]
        );
        for poll in ["10s", "2d", "5", "1w"] {
            assert_eq!(
                issue_paths(json!({"a": {"path": ".", "poll": poll}})),
                ["$.spec.sources.a.poll"],
                "{poll}"
            );
        }
        assert_eq!(
            issue_paths(json!({"a": {"path": ".", "hooks": {"preApply": ["  "]}}})),
            ["$.spec.sources.a.hooks.preApply[0]"]
        );
    }

    #[test]
    fn branch_names_follow_git_rules() {
        for branch in ["main", "feature/x-1", "release-2026.12"] {
            assert!(valid_branch_name(branch), "{branch}");
        }
        for branch in ["", "-x", "x/", "x.lock", "a b", "a~1", "a@{1}", "/x", ".x"] {
            assert!(!valid_branch_name(branch), "{branch}");
        }
    }

    #[test]
    fn source_names_are_short_directory_names() {
        assert!(valid_source_name("self"));
        assert!(valid_source_name("app-2"));
        assert!(!valid_source_name("-app"));
        assert!(!valid_source_name("app_2"));
        assert!(!valid_source_name(&"a".repeat(33)));
    }
}
