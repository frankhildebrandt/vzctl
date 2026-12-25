//! Integration tests against real `git` and throwaway local repositories:
//! a bare "remote", a working copy and a second clone that pushes upstream.
use super::checkout::{Checkout, Origin};
use super::inspect::SourceState;
use super::sync::PullResult;
use super::*;
use std::fs;
use std::path::{Path, PathBuf};
use std::process::Command;
use std::sync::atomic::{AtomicU32, Ordering};
use std::time::Duration;

#[path = "worktree_tests.rs"]
mod worktree_tests;

static COUNTER: AtomicU32 = AtomicU32::new(0);

struct Fixture {
    root: PathBuf,
    remote: PathBuf,
    work: PathBuf,
    pusher: PathBuf,
}

impl Drop for Fixture {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.root);
    }
}

fn sh(dir: &Path, args: &[&str]) -> String {
    let output = Command::new("git")
        .arg("-C")
        .arg(dir)
        .args([
            "-c",
            "user.name=t",
            "-c",
            "user.email=t@t",
            "-c",
            "commit.gpgsign=false",
        ])
        .args(args)
        .env("GIT_CONFIG_GLOBAL", "/dev/null")
        .output()
        .expect("git runs");
    assert!(
        output.status.success(),
        "git {args:?}: {}",
        String::from_utf8_lossy(&output.stderr)
    );
    String::from_utf8_lossy(&output.stdout).trim().to_string()
}

/// Remote with one commit on `main`, cloned into `work` and `pusher`.
fn fixture() -> Fixture {
    let root = std::env::temp_dir().join(format!(
        "vzctl-sources-{}-{}",
        std::process::id(),
        COUNTER.fetch_add(1, Ordering::SeqCst)
    ));
    let _ = fs::remove_dir_all(&root);
    fs::create_dir_all(&root).unwrap();
    let remote = root.join("remote.git");
    sh(
        &root,
        &[
            "init",
            "--quiet",
            "--bare",
            "--initial-branch=main",
            remote.to_str().unwrap(),
        ],
    );
    let seed = root.join("seed");
    sh(
        &root,
        &[
            "init",
            "--quiet",
            "--initial-branch=main",
            seed.to_str().unwrap(),
        ],
    );
    commit(&seed, "config.yaml", "v1");
    sh(
        &seed,
        &["remote", "add", "origin", remote.to_str().unwrap()],
    );
    sh(&seed, &["push", "--quiet", "-u", "origin", "main"]);
    let work = root.join("work");
    let pusher = root.join("pusher");
    for dir in [&work, &pusher] {
        sh(
            &root,
            &[
                "clone",
                "--quiet",
                remote.to_str().unwrap(),
                dir.to_str().unwrap(),
            ],
        );
    }
    Fixture {
        root,
        remote,
        work,
        pusher,
    }
}

fn commit(dir: &Path, file: &str, content: &str) {
    fs::write(dir.join(file), content).unwrap();
    sh(dir, &["add", file]);
    sh(
        dir,
        &[
            "commit",
            "--quiet",
            "-m",
            &format!("set {file} to {content}"),
        ],
    );
}

fn push_upstream(fixture: &Fixture, content: &str) {
    commit(&fixture.pusher, "config.yaml", content);
    sh(&fixture.pusher, &["push", "--quiet"]);
}

fn local(dir: &Path, branch: Option<&str>) -> Checkout {
    Checkout {
        name: "self".into(),
        dir: dir.to_path_buf(),
        origin: Origin::Local,
        branch: branch.map(str::to_string),
    }
}

#[test]
fn fetch_reports_new_upstream_commits_and_pull_fast_forwards() {
    let fixture = fixture();
    let checkout = local(&fixture.work, None);
    assert_eq!(inspect(&checkout).state, SourceState::UpToDate);

    push_upstream(&fixture, "v2");
    let status = fetch(&checkout);
    assert_eq!(status.state, SourceState::UpdateAvailable);
    assert_eq!((status.ahead, status.behind), (0, 1));
    assert_eq!(status.branch.as_deref(), Some("main"));
    assert_eq!(status.commits[0].subject, "set config.yaml to v2");

    let outcome = pull(&checkout);
    assert_eq!(outcome.result, PullResult::Pulled, "{:?}", outcome.reason);
    assert_ne!(outcome.from, outcome.to);
    assert_eq!(
        fs::read_to_string(fixture.work.join("config.yaml")).unwrap(),
        "v2"
    );
    assert_eq!(inspect(&checkout).state, SourceState::UpToDate);
}

#[test]
fn dirty_tracked_files_block_the_pull_and_stay_untouched() {
    let fixture = fixture();
    push_upstream(&fixture, "v2");
    fs::write(fixture.work.join("config.yaml"), "ui edit").unwrap();
    let checkout = local(&fixture.work, None);

    assert_eq!(fetch(&checkout).state, SourceState::Dirty);
    let outcome = pull(&checkout);
    assert_eq!(outcome.result, PullResult::Skipped);
    assert_eq!(
        outcome.reason.as_deref(),
        Some("local changes in tracked files")
    );
    assert_eq!(
        fs::read_to_string(fixture.work.join("config.yaml")).unwrap(),
        "ui edit"
    );
}

#[test]
fn untracked_files_do_not_count_as_dirty() {
    let fixture = fixture();
    push_upstream(&fixture, "v2");
    fs::write(fixture.work.join("notes.txt"), "scratch").unwrap();
    assert_eq!(
        fetch(&local(&fixture.work, None)).state,
        SourceState::UpdateAvailable
    );
}

#[test]
fn diverged_checkout_is_reported_not_merged() {
    let fixture = fixture();
    push_upstream(&fixture, "v2");
    commit(&fixture.work, "local.txt", "mine");
    let checkout = local(&fixture.work, None);

    let status = fetch(&checkout);
    assert_eq!(status.state, SourceState::Diverged);
    assert_eq!((status.ahead, status.behind), (1, 1));
    let head = status.head.clone();
    assert_eq!(pull(&checkout).result, PullResult::Skipped);
    assert_eq!(inspect(&checkout).head, head);
}

#[test]
fn detached_head_wrong_branch_and_missing_upstream_are_reported() {
    let fixture = fixture();
    sh(&fixture.work, &["switch", "--quiet", "--detach"]);
    assert_eq!(
        inspect(&local(&fixture.work, None)).state,
        SourceState::Detached
    );

    sh(&fixture.work, &["switch", "--quiet", "-c", "feature"]);
    assert_eq!(
        inspect(&local(&fixture.work, Some("main"))).state,
        SourceState::WrongBranch
    );
    assert_eq!(
        inspect(&local(&fixture.work, None)).state,
        SourceState::NoUpstream
    );
}

#[test]
fn local_checkout_that_does_not_exist_is_missing_and_never_cloned() {
    let fixture = fixture();
    let checkout = local(&fixture.root.join("nowhere"), None);
    assert_eq!(fetch(&checkout).state, SourceState::Missing);
    assert!(!checkout.dir.exists());
}

#[test]
fn managed_clone_is_created_on_fetch_and_follows_configured_branch() {
    let fixture = fixture();
    sh(&fixture.pusher, &["switch", "--quiet", "-c", "release"]);
    commit(&fixture.pusher, "config.yaml", "release");
    sh(
        &fixture.pusher,
        &["push", "--quiet", "-u", "origin", "release"],
    );
    let url = format!("file://{}", fixture.remote.display());
    let mut checkout = Checkout {
        name: "app".into(),
        dir: fixture.root.join("state/projects/lab/sources/app"),
        origin: Origin::Managed { url },
        branch: Some("main".into()),
    };

    let status = fetch(&checkout);
    assert_eq!(status.state, SourceState::UpToDate, "{:?}", status.error);
    assert_eq!(status.branch.as_deref(), Some("main"));

    checkout.branch = Some("release".into());
    let status = fetch(&checkout);
    assert_eq!(
        status.branch.as_deref(),
        Some("release"),
        "{:?}",
        status.error
    );
    assert_eq!(
        fs::read_to_string(checkout.dir.join("config.yaml")).unwrap(),
        "release"
    );
}

#[test]
fn managed_clone_follows_a_changed_url() {
    let fixture = fixture();
    let moved = fixture.root.join("moved.git");
    sh(
        &fixture.root,
        &[
            "clone",
            "--quiet",
            "--bare",
            fixture.remote.to_str().unwrap(),
            moved.to_str().unwrap(),
        ],
    );
    let managed = |url: &Path| Checkout {
        name: "app".into(),
        dir: fixture.root.join("sources/app"),
        origin: Origin::Managed {
            url: format!("file://{}", url.display()),
        },
        branch: Some("main".into()),
    };
    assert_eq!(
        fetch(&managed(&fixture.remote)).state,
        SourceState::UpToDate
    );

    sh(
        &fixture.pusher,
        &["remote", "set-url", "origin", moved.to_str().unwrap()],
    );
    push_upstream(&fixture, "moved");
    let status = fetch(&managed(&moved));
    assert_eq!(
        status.state,
        SourceState::UpdateAvailable,
        "{:?}",
        status.error
    );
}

#[test]
fn clone_killed_at_the_timeout_leaves_no_checkout_behind() {
    let _env = crate::test_env::lock();
    let fixture = fixture();
    let checkout = Checkout {
        name: "app".into(),
        dir: fixture.root.join("sources/app"),
        origin: Origin::Managed {
            url: "ssh://unused.invalid/app.git".into(),
        },
        branch: Some("main".into()),
    };
    let previous = std::env::var_os("GIT_SSH_COMMAND");
    std::env::set_var("GIT_SSH_COMMAND", "sleep 3 #");
    let result = sync::clone(
        &checkout,
        "ssh://unused.invalid/app.git",
        Duration::from_secs(1),
    );
    match previous {
        Some(command) => std::env::set_var("GIT_SSH_COMMAND", command),
        None => std::env::remove_var("GIT_SSH_COMMAND"),
    }
    assert!(result.unwrap_err().contains("timed out"));
    let left = fs::read_dir(fixture.root.join("sources")).unwrap().count();
    assert_eq!(left, 0);
}

#[test]
fn unreachable_remote_reports_error_without_prompting() {
    let fixture = fixture();
    sh(
        &fixture.work,
        &["remote", "set-url", "origin", "/nonexistent/remote.git"],
    );
    let status = fetch(&local(&fixture.work, None));
    assert_eq!(status.state, SourceState::Error);
    assert!(status.error.is_some());
}

#[test]
fn idle_update_keeps_failed_fetch_visible_when_local_refs_match() {
    let fixture = fixture();
    let config_file = fixture.root.join("hypernetwork.config.yaml");
    fs::write(
        &config_file,
        include_bytes!("../../tests/fixtures/validate/valid-docker-backend.yaml"),
    )
    .unwrap();
    sh(
        &fixture.work,
        &["remote", "set-url", "origin", "/nonexistent/remote.git"],
    );
    let checkouts = [local(&fixture.work, None)];

    let report = update(&UpdateRequest {
        config_file: &config_file,
        all_checkouts: &checkouts,
        checkouts: &checkouts,
        confirm: false,
        trusted_hooks: None,
    });
    assert_eq!(report.sources[0].state, SourceState::Error);
}
