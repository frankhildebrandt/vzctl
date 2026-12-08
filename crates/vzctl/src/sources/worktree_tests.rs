use super::*;

#[test]
fn reset_discards_tracked_edits_and_preserves_config_and_untracked_files() {
    let fixture = fixture();
    let checkout = local(&fixture.work, None);
    let config = fixture.work.join("config.yaml");
    let tracked = fixture.work.join("tracked.txt");
    commit(&fixture.work, "tracked.txt", "committed");
    let head = sh(&fixture.work, &["rev-parse", "HEAD"]);
    fs::write(&config, "staged yaml").unwrap();
    fs::write(&tracked, "staged tracked").unwrap();
    sh(&fixture.work, &["add", "config.yaml", "tracked.txt"]);
    fs::write(&config, "local yaml").unwrap();
    fs::write(&tracked, "local tracked").unwrap();
    fs::write(fixture.work.join("notes.txt"), "untracked").unwrap();

    reset(&checkout, &config).unwrap();

    assert_eq!(sh(&fixture.work, &["rev-parse", "HEAD"]), head);
    assert_eq!(sh(&fixture.work, &["show", ":config.yaml"]), "staged yaml");
    assert_eq!(sh(&fixture.work, &["show", ":tracked.txt"]), "committed");
    assert_eq!(fs::read_to_string(&config).unwrap(), "local yaml");
    assert_eq!(fs::read_to_string(&tracked).unwrap(), "committed");
    assert_eq!(
        fs::read_to_string(fixture.work.join("notes.txt")).unwrap(),
        "untracked"
    );
}

#[test]
fn reset_refuses_to_overwrite_obstructing_untracked_files() {
    let fixture = fixture();
    commit(&fixture.work, "tracked.txt", "committed");
    sh(&fixture.work, &["rm", "--quiet", "tracked.txt"]);
    let ignore_case = sh(
        &fixture.work,
        &[
            "config",
            "--type=bool",
            "--default=false",
            "--get",
            "core.ignorecase",
        ],
    );
    let obstruction = fixture.work.join(if ignore_case == "true" {
        "TRACKED.txt"
    } else {
        "tracked.txt"
    });
    fs::create_dir(&obstruction).unwrap();
    fs::write(obstruction.join("notes.txt"), "untracked").unwrap();

    let error = reset(
        &local(&fixture.work, None),
        &fixture.work.join("config.yaml"),
    )
    .unwrap_err();

    assert_eq!(error.code, "source_untracked");
    assert_eq!(
        fs::read_to_string(obstruction.join("notes.txt")).unwrap(),
        "untracked"
    );
}

#[test]
fn temporary_branch_round_trip_keeps_config_and_blocks_unselected_updates_offline() {
    let fixture = fixture();
    sh(&fixture.pusher, &["switch", "--quiet", "-c", "topic"]);
    commit(&fixture.pusher, "topic.txt", "feature");
    sh(
        &fixture.pusher,
        &["push", "--quiet", "-u", "origin", "topic"],
    );
    let checkout = local(&fixture.work, None);
    let config = fixture.work.join("config.yaml");
    assert_eq!(fetch(&checkout).state, SourceState::UpToDate);
    let candidates: Vec<_> = branches(&checkout)
        .unwrap()
        .into_iter()
        .map(|branch| branch.full_ref)
        .collect();
    assert_eq!(
        candidates,
        [
            "refs/heads/main",
            "refs/remotes/origin/main",
            "refs/remotes/origin/topic"
        ]
    );

    switch(&checkout, &config, "refs/remotes/origin/topic").unwrap();
    assert_eq!(
        inspect(&checkout).temporary_branch.as_deref(),
        Some("origin/topic")
    );
    switch(&checkout, &config, "refs/heads/main").unwrap();
    assert_eq!(inspect(&checkout).temporary_branch.as_deref(), Some("main"));
    sh(
        &fixture.work,
        &["remote", "set-url", "origin", "/nonexistent/remote.git"],
    );
    let status = fetch(&checkout);
    assert_eq!(status.state, SourceState::Error);
    assert_eq!(status.return_branch.as_deref(), Some("main"));
    assert_eq!(
        update(&UpdateRequest {
            config_file: &config,
            checkouts: &[],
            all_checkouts: std::slice::from_ref(&checkout),
            confirm: true,
            trusted_hooks: None,
        })
        .result,
        UpdateResult::Blocked
    );

    return_to_branch(&checkout, &config).unwrap();
    assert_eq!(inspect(&checkout).branch.as_deref(), Some("main"));
    assert_eq!(inspect(&checkout).temporary_branch, None);
    assert_eq!(fs::read_to_string(&config).unwrap(), "v1");
}

#[test]
fn switching_rejects_a_config_change_dirty_files_and_ignored_obstructions() {
    let fixture = fixture();
    let config = fixture.work.join("config.yaml");
    let checkout = local(&fixture.work, None);
    sh(&fixture.work, &["switch", "--quiet", "-c", "topic"]);
    commit(&fixture.work, "generated.txt", "tracked on topic");
    sh(&fixture.work, &["switch", "--quiet", "-c", "new-config"]);
    commit(&fixture.work, "config.yaml", "new config");
    sh(&fixture.work, &["switch", "--quiet", "main"]);

    let error = switch(&checkout, &config, "refs/heads/new-config").unwrap_err();
    assert_eq!(error.code, "source_config_changed");
    fs::write(&config, "local yaml").unwrap();
    let error = switch(&checkout, &config, "refs/heads/topic").unwrap_err();
    assert_eq!(error.code, "source_dirty");
    fs::write(&config, "v1").unwrap();
    fs::write(fixture.work.join(".git/info/exclude"), "generated.txt\n").unwrap();
    let ignored = fixture.work.join("generated.txt");
    fs::write(&ignored, "local generated").unwrap();
    let error = switch(&checkout, &config, "refs/heads/topic").unwrap_err();
    assert_eq!(error.code, "source_untracked");
    assert_eq!(fs::read_to_string(&ignored).unwrap(), "local generated");
    assert_eq!(inspect(&checkout).branch.as_deref(), Some("main"));
}

#[test]
fn worktree_commands_protect_config_on_case_insensitive_volumes() {
    let fixture = fixture();
    let config = fixture.work.join("Config.YAML");
    if !config.exists() {
        return;
    }
    let checkout = local(&fixture.work, None);
    sh(&fixture.work, &["switch", "--quiet", "-c", "other-config"]);
    commit(&fixture.work, "config.yaml", "other config");
    sh(&fixture.work, &["switch", "--quiet", "main"]);
    fs::write(&config, "local yaml").unwrap();
    reset(&checkout, &config).unwrap();
    assert_eq!(fs::read_to_string(&config).unwrap(), "local yaml");
    fs::write(&config, "v1").unwrap();

    let error = switch(&checkout, &config, "refs/heads/other-config").unwrap_err();
    assert_eq!(error.code, "source_config_changed");
    assert_eq!(fs::read_to_string(&config).unwrap(), "v1");
}

#[test]
fn worktree_commands_protect_indirect_config_symlinks() {
    use std::os::unix::fs::symlink;

    let fixture = fixture();
    let checkout = local(&fixture.work, None);
    let config = fixture.work.join("config.yaml");
    let current = fixture.work.join("current");
    let live = fixture.work.join("live");
    for (dir, yaml) in [("first", "one"), ("second", "two")] {
        let dir = fixture.work.join(dir);
        fs::create_dir(&dir).unwrap();
        fs::write(dir.join("stack.yaml"), yaml).unwrap();
    }
    fs::remove_file(&config).unwrap();
    symlink("current", &config).unwrap();
    symlink("live/stack.yaml", &current).unwrap();
    symlink("first", &live).unwrap();
    sh(&fixture.work, &["add", "."]);
    sh(&fixture.work, &["commit", "-qm", "link the stack config"]);
    sh(&fixture.work, &["switch", "-qc", "other-config"]);
    fs::remove_file(&live).unwrap();
    symlink("second", &live).unwrap();
    sh(
        &fixture.work,
        &["commit", "-qam", "use another stack config"],
    );
    sh(&fixture.work, &["switch", "-q", "main"]);

    let error = switch(&checkout, &config, "refs/heads/other-config").unwrap_err();
    assert_eq!(error.code, "source_config_changed");
    assert_eq!(fs::read_to_string(&config).unwrap(), "one");

    fs::remove_file(&current).unwrap();
    symlink("second/stack.yaml", &current).unwrap();
    reset(&checkout, &config).unwrap();
    assert_eq!(fs::read_to_string(&config).unwrap(), "two");
}

#[test]
fn linked_worktree_keeps_a_detached_commit_protected() {
    let fixture = fixture();
    let linked = fixture.root.join("linked");
    sh(
        &fixture.work,
        &[
            "worktree",
            "add",
            "--quiet",
            "-b",
            "linked",
            linked.to_str().unwrap(),
        ],
    );
    let checkout = local(&linked, None);
    let config = linked.join("config.yaml");

    switch(&checkout, &config, "refs/heads/main").unwrap();
    commit(&linked, "new.txt", "detached commit");

    assert_eq!(inspect(&local(&fixture.work, None)).temporary_branch, None);
    assert_eq!(inspect(&checkout).temporary_branch.as_deref(), Some("main"));
    assert_eq!(inspect(&checkout).return_branch.as_deref(), Some("linked"));
    assert_eq!(
        return_to_branch(&checkout, &config).unwrap_err().code,
        "source_detached_commits"
    );
    sh(&linked, &["branch", "saved", "HEAD"]);
    let saved = sh(&linked, &["rev-parse", "HEAD"]);
    return_to_branch(&checkout, &config).unwrap();
    assert_eq!(inspect(&checkout).branch.as_deref(), Some("linked"));
    assert_eq!(sh(&linked, &["rev-parse", "saved"]), saved);
}
