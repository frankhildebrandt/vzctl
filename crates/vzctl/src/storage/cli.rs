//! `vzctl storage status|default|move`.
use super::{Location, Storage};
use crate::exit::{EXIT_INVALID_INPUT, EXIT_USAGE};
use crate::failure::Failure;
use serde_json::{json, Value};
use std::path::Path;
use std::process::ExitCode;

const USAGE: &str = "usage: vzctl storage status | default <volume|internal> [--migrate] | \
move <stack> --to <volume|internal|default> [--format human|json]";

pub(crate) fn command(
    args: impl Iterator<Item = String>,
    state_dir: &Path,
    socket: &Path,
) -> ExitCode {
    let mut args = args.collect::<Vec<_>>();
    let json = match take_format(&mut args) {
        Ok(json) => json,
        Err(message) => return crate::emit_command_failure(false, "storage", EXIT_USAGE, &message),
    };
    let words = args.iter().map(String::as_str).collect::<Vec<_>>();
    let storage = Storage::open(state_dir);
    let (command, result) = match words.as_slice() {
        ["status"] => ("storage.status", storage.status()),
        ["default", volume] => (
            "storage.default",
            storage.set_default(volume, false, socket),
        ),
        ["default", volume, "--migrate"] => {
            ("storage.default", storage.set_default(volume, true, socket))
        }
        ["move", stack, "--to", volume] => ("storage.move", storage.choose(stack, volume, socket)),
        _ => ("storage", Err(Failure::new(EXIT_USAGE, USAGE))),
    };
    match result {
        Ok(summary) => {
            if json {
                println!("{}", envelope(command, &summary));
            } else {
                print_human(&summary);
            }
            ExitCode::SUCCESS
        }
        Err(failure) => crate::emit_command_failure(json, command, failure.code, &failure.message),
    }
}

impl Storage {
    /// Sets where new VMs go; `migrate` also moves the image library and every
    /// VM that follows the default. The setting changes last, so a failed
    /// migration can simply be repeated.
    fn set_default(&self, volume: &str, migrate: bool, socket: &Path) -> Result<Value, Failure> {
        let target = self.select(volume)?;
        let _lock = self.lock_exclusive()?;
        self.remove_leftovers(&target);
        let mut library = false;
        let mut moved = Vec::new();
        if migrate {
            library =
                std::env::var_os("VZCTL_IMAGES_DIR").is_none() && self.move_library(&target)?;
            moved = self.move_default_stacks(&target, socket)?;
        }
        self.update_settings(|settings| settings.default = target.clone())?;
        self.drop_all_unused_bases();
        Ok(json!({
            "message": format!("default is {}; moved {} VM(s)", self.name(&target), moved.len()),
            "default": self.describe(&target),
            "library_moved": library,
            "moved": moved,
        }))
    }

    /// Gives `stack` its own location, or lets it follow the default again,
    /// and moves its VMs there.
    fn choose(&self, stack: &str, volume: &str, socket: &Path) -> Result<Value, Failure> {
        if !crate::vm_create::valid_vm_id(stack) || stack.contains('/') {
            return Err(Failure::new(
                EXIT_INVALID_INPUT,
                format!("invalid stack name: {stack}"),
            ));
        }
        let own = (volume != "default")
            .then(|| self.select(volume))
            .transpose()?;
        let target = match &own {
            Some(location) => location.clone(),
            None => self.settings()?.default,
        };
        let _lock = self.lock_exclusive()?;
        self.remove_leftovers(&target);
        let moved = self.move_stack(stack, &target, socket)?;
        self.update_settings(|settings| {
            match own {
                Some(location) => settings.stacks.insert(stack.to_string(), location),
                None => settings.stacks.remove(stack),
            };
        })?;
        self.drop_all_unused_bases();
        Ok(json!({
            "message": format!("{stack} uses {}; moved {} VM(s)", self.name(&target), moved.len()),
            "stack": stack,
            "storage": self.describe(&target),
            "moved": moved,
        }))
    }

    fn drop_all_unused_bases(&self) {
        self.drop_unused_bases(&Location::Internal);
        for location in self.known_volumes() {
            self.drop_unused_bases(&location);
        }
    }
}

/// Removes `--format <value>` from `args`; true for JSON.
fn take_format(args: &mut Vec<String>) -> Result<bool, String> {
    let Some(index) = args.iter().position(|arg| arg == "--format") else {
        return Ok(false);
    };
    let json = match args.get(index + 1).map(String::as_str) {
        Some("json") => true,
        Some("human") => false,
        _ => return Err("--format requires human or json".into()),
    };
    args.drain(index..=index + 1);
    Ok(json)
}

fn envelope(command: &str, summary: &Value) -> Value {
    json!({
        "apiVersion": crate::CLI_API_VERSION,
        "command": command,
        "status": "ok",
        "exit_code": 0,
        "summary": summary,
    })
}

fn print_human(summary: &Value) {
    if let Some(message) = summary["message"].as_str() {
        println!("{message}");
        return;
    }
    println!("default  {}", place(&summary["default"]));
    println!("images   {}", place(&summary["library"]));
    println!("\nVOLUMES");
    for volume in list(&summary["volumes"]) {
        let detail = match (volume["state"].as_str(), volume["problem"].as_str()) {
            (Some("available"), Some(problem)) => format!("not usable: {problem}"),
            (Some("available"), None) => {
                format!(
                    "{} GiB free",
                    volume["free_bytes"].as_u64().unwrap_or(0) >> 30
                )
            }
            (state, _) => state.unwrap_or("?").to_string(),
        };
        println!("  {}  {detail}", volume["name"].as_str().unwrap_or("?"));
    }
    println!("\nSTACKS");
    for stack in list(&summary["stacks"]) {
        for vm in list(&stack["vms"]) {
            let id = vm["id"].as_str().unwrap_or("?");
            println!("  {id}  {}", place(&vm["storage"]));
        }
    }
}

fn list(value: &Value) -> impl Iterator<Item = &Value> {
    value.as_array().into_iter().flatten()
}

fn place(storage: &Value) -> String {
    let Some(volume) = storage["volume"].as_str() else {
        return "internal".into();
    };
    match storage["state"].as_str() {
        Some("available") => volume.to_string(),
        state => format!("{volume} ({})", state.unwrap_or("?")),
    }
}
