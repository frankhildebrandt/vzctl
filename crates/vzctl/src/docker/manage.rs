//! Removing containers and reading their logs, images and volumes as JSON
//! envelopes. Only `--format json` selects these verbs; without it the same
//! words go to the docker CLI unchanged, with all of its options.
use super::exec::DockerSession;
use serde_json::{json, Value};

/// Log lines returned without `--tail`.
const DEFAULT_TAIL: u32 = 500;

#[derive(Debug, Clone, PartialEq, Eq)]
pub(super) enum ManageOp {
    RemoveContainer { id: String, force: bool },
    Logs { id: String, tail: u32 },
    Images,
    PullImage { reference: String },
    RemoveImage { reference: String, force: bool },
    PruneImages,
    Volumes,
    CreateVolume { name: String },
    RemoveVolume { name: String },
}

impl ManageOp {
    /// `None` leaves other words and options to the docker CLI.
    pub(super) fn parse(args: &[String]) -> Option<Self> {
        let args = args.iter().map(String::as_str).collect::<Vec<_>>();
        let named = |name: &str| (!name.is_empty() && !name.starts_with('-')).then(|| name.into());
        Some(match args.as_slice() {
            ["rm", id] => Self::RemoveContainer {
                id: named(id)?,
                force: false,
            },
            ["rm", "--force", id] => Self::RemoveContainer {
                id: named(id)?,
                force: true,
            },
            ["logs", id] => Self::Logs {
                id: named(id)?,
                tail: DEFAULT_TAIL,
            },
            ["logs", "--tail", tail, id] => Self::Logs {
                id: named(id)?,
                tail: tail.parse().ok()?,
            },
            ["image", "ls"] => Self::Images,
            ["image", "pull", image] => Self::PullImage {
                reference: named(image)?,
            },
            ["image", "rm", image] => Self::RemoveImage {
                reference: named(image)?,
                force: false,
            },
            ["image", "rm", "--force", image] => Self::RemoveImage {
                reference: named(image)?,
                force: true,
            },
            ["image", "prune"] => Self::PruneImages,
            ["volume", "ls"] => Self::Volumes,
            ["volume", "create", name] => Self::CreateVolume { name: named(name)? },
            ["volume", "rm", name] => Self::RemoveVolume { name: named(name)? },
            _ => return None,
        })
    }

    pub(super) fn command(&self) -> &'static str {
        match self {
            Self::RemoveContainer { .. } => "docker.rm",
            Self::Logs { .. } => "docker.logs",
            Self::Images => "docker.image.ls",
            Self::PullImage { .. } => "docker.image.pull",
            Self::RemoveImage { .. } => "docker.image.rm",
            Self::PruneImages => "docker.image.prune",
            Self::Volumes => "docker.volume.ls",
            Self::CreateVolume { .. } => "docker.volume.create",
            Self::RemoveVolume { .. } => "docker.volume.rm",
        }
    }

    fn docker_args(&self) -> Vec<String> {
        let tail;
        let (words, target): (&[&str], Option<&String>) = match self {
            Self::RemoveContainer { id, force: false } => (&["rm"], Some(id)),
            Self::RemoveContainer { id, force: true } => (&["rm", "--force"], Some(id)),
            Self::Logs { id, tail: lines } => {
                tail = lines.to_string();
                return ["logs", "--timestamps", "--tail", &tail, id]
                    .map(String::from)
                    .into();
            }
            Self::Images | Self::Volumes => {
                (&["system", "df", "--verbose", "--format", "json"], None)
            }
            Self::PullImage { reference } => (&["image", "pull", "--quiet"], Some(reference)),
            Self::RemoveImage {
                reference,
                force: false,
            } => (&["image", "rm"], Some(reference)),
            Self::RemoveImage {
                reference,
                force: true,
            } => (&["image", "rm", "--force"], Some(reference)),
            // Only images without a tag that no container uses.
            Self::PruneImages => (&["image", "prune", "--force"], None),
            Self::CreateVolume { name } => (&["volume", "create"], Some(name)),
            Self::RemoveVolume { name } => (&["volume", "rm"], Some(name)),
        };
        words
            .iter()
            .map(|word| word.to_string())
            .chain(target.cloned())
            .collect()
    }

    /// Runs the operation; the exit code is docker's.
    pub(super) fn run(
        &self,
        session: &DockerSession,
        project: &str,
    ) -> Result<(u8, Value), String> {
        let (code, stdout, stderr) = session.output(&self.docker_args())?;
        let mut summary = if code == 0 {
            self.summary(&stdout, &stderr)?
        } else {
            json!({ "message": stderr.trim() })
        };
        summary["project"] = project.into();
        Ok((code, summary))
    }

    fn summary(&self, stdout: &str, stderr: &str) -> Result<Value, String> {
        Ok(match self {
            Self::RemoveContainer { id, .. } => {
                json!({ "message": format!("removed {id}"), "id": id })
            }
            Self::Logs { id, .. } => json!({
                "message": format!("logs of {id}"), "id": id, "logs": merge_logs(stdout, stderr),
            }),
            Self::Images => {
                let images = rows(&usage(stdout)?, "Images", image);
                json!({ "message": format!("{} image(s)", images.len()), "images": images })
            }
            Self::PullImage { reference } => {
                json!({ "message": format!("pulled {reference}"), "image": reference })
            }
            Self::RemoveImage { reference, .. } => {
                json!({ "message": format!("removed {reference}"), "image": reference })
            }
            Self::PruneImages => json!({ "message": stdout.lines().last().unwrap_or_default() }),
            Self::Volumes => {
                let usage = usage(stdout)?;
                let volumes = rows(&usage, "Volumes", |row| volume(row, &usage["Containers"]));
                json!({ "message": format!("{} volume(s)", volumes.len()), "volumes": volumes })
            }
            Self::CreateVolume { name } => {
                json!({ "message": format!("created {name}"), "volume": name })
            }
            Self::RemoveVolume { name } => {
                json!({ "message": format!("removed {name}"), "volume": name })
            }
        })
    }
}

/// Containers write to two streams; their timestamps restore the order.
fn merge_logs(stdout: &str, stderr: &str) -> String {
    let mut lines = stdout.lines().chain(stderr.lines()).collect::<Vec<_>>();
    lines.sort_by_key(|line| line.split(' ').next());
    lines.join("\n")
}

fn usage(stdout: &str) -> Result<Value, String> {
    serde_json::from_str(stdout).map_err(|error| format!("docker system df decode failed: {error}"))
}

fn rows(usage: &Value, key: &str, row: impl Fn(&Value) -> Value) -> Vec<Value> {
    usage[key]
        .as_array()
        .into_iter()
        .flatten()
        .map(row)
        .collect()
}

/// `reference` names the image in other commands: its tag, else its ID.
fn image(row: &Value) -> Value {
    let known = |key: &str| {
        row[key]
            .as_str()
            .filter(|text| !text.is_empty() && *text != "<none>")
    };
    let reference = match (known("Repository"), known("Tag")) {
        (Some(repository), Some(tag)) => format!("{repository}:{tag}"),
        _ => row["ID"].as_str().unwrap_or_default().to_string(),
    };
    json!({
        "id": row["ID"],
        "reference": reference,
        "repository": known("Repository"),
        "tag": known("Tag"),
        "size": row["Size"],
        "created": row["CreatedSince"],
        "containers": count(&row["Containers"]),
    })
}

fn volume(row: &Value, containers: &Value) -> Value {
    let name = row["Name"].as_str().unwrap_or_default();
    let used_by = containers
        .as_array()
        .into_iter()
        .flatten()
        .filter(|container| {
            let mounts = container["Mounts"].as_str().unwrap_or_default();
            mounts.split(',').any(|mount| mount == name)
        })
        .map(|container| container["Names"].clone())
        .collect::<Vec<_>>();
    json!({
        "name": name,
        "driver": row["Driver"],
        "size": row["Size"],
        "containers": count(&row["Links"]),
        "usedBy": used_by,
    })
}

/// Docker prints counts as text and `N/A` when it does not know.
fn count(value: &Value) -> Option<u64> {
    value.as_str()?.parse().ok()
}

#[cfg(test)]
mod tests {
    use super::*;

    fn parse(line: &str) -> Option<ManageOp> {
        ManageOp::parse(&line.split(' ').map(String::from).collect::<Vec<_>>())
    }

    #[test]
    fn known_words_are_managed_and_other_options_stay_with_docker() {
        assert_eq!(
            parse("rm --force web").unwrap().docker_args(),
            ["rm", "--force", "web"]
        );
        assert_eq!(
            parse("logs --tail 20 web").unwrap().docker_args(),
            ["logs", "--timestamps", "--tail", "20", "web"]
        );
        assert_eq!(
            parse("image rm alpine:3").unwrap().command(),
            "docker.image.rm"
        );
        for line in [
            "rm -v web",
            "rm web db",
            "logs -f web",
            "image rm -f",
            "volume prune",
            "images",
        ] {
            assert_eq!(parse(line), None, "{line}");
        }
    }

    #[test]
    fn images_are_named_by_tag_or_id() {
        let usage = json!({"Images": [
            {"ID": "sha256:aa", "Repository": "alpine", "Tag": "3", "Size": "13.6MB", "CreatedSince": "9 days ago", "Containers": "2"},
            {"ID": "sha256:bb", "Repository": "<none>", "Tag": "<none>", "Size": "1MB", "CreatedSince": "now", "Containers": "N/A"},
        ]});
        let summary = ManageOp::Images.summary(&usage.to_string(), "").unwrap();
        assert_eq!(summary["images"][0]["reference"], "alpine:3");
        assert_eq!(summary["images"][0]["containers"], 2);
        assert_eq!(summary["images"][1]["reference"], "sha256:bb");
        assert_eq!(summary["images"][1]["containers"], Value::Null);
    }

    #[test]
    fn volumes_name_the_containers_that_mount_them() {
        let usage = json!({
            "Volumes": [{"Name": "data", "Driver": "local", "Size": "0B", "Links": "1"},
                        {"Name": "dat", "Driver": "local", "Size": "0B", "Links": "0"}],
            "Containers": [{"Names": "web", "Mounts": "data,/Users/me"}],
        });
        let summary = ManageOp::Volumes.summary(&usage.to_string(), "").unwrap();
        assert_eq!(summary["volumes"][0]["usedBy"], json!(["web"]));
        assert_eq!(summary["volumes"][1]["usedBy"], json!([]));
    }

    #[test]
    fn logs_of_both_streams_are_in_order() {
        let merged = merge_logs(
            "2026-01-01T00:00:01Z a\n2026-01-01T00:00:03Z c\n",
            "2026-01-01T00:00:02Z b\n",
        );
        assert_eq!(
            merged,
            "2026-01-01T00:00:01Z a\n2026-01-01T00:00:02Z b\n2026-01-01T00:00:03Z c"
        );
    }
}
