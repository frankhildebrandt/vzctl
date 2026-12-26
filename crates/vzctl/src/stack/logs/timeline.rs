//! Keep at most one global tail between reads. Never assign host arrival
//! times to undated records or silently correct a guest's clock.
use super::redaction::{diagnostic_text, redact_key_blocks, MAX_LINE_BYTES, REDACTED};
use super::{json, Environment, ExitCode, Format, Value, API_VERSION, COMMAND, EXIT_DEBUG};
use serde::Serialize;
use time::{format_description::well_known::Rfc3339, Duration, OffsetDateTime};

#[derive(Clone, Eq, Ord, PartialEq, PartialOrd, Serialize)]
pub(super) struct Source {
    vm_id: String,
    source: &'static str,
    #[serde(skip_serializing_if = "Option::is_none")]
    service: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    container: Option<String>,
}

impl Source {
    pub(super) fn new(id: &str, source: &'static str) -> Self {
        Self {
            vm_id: id.into(),
            source,
            service: None,
            container: None,
        }
    }

    pub(super) fn service(id: &str, source: &'static str, name: &str) -> Self {
        Self {
            service: Some(name.into()),
            ..Self::new(id, source)
        }
    }

    pub(super) fn container(id: &str, name: &str) -> Self {
        Self {
            container: Some(name.into()),
            ..Self::new(id, "container")
        }
    }

    fn label(&self) -> String {
        match self.service.as_ref().or(self.container.as_ref()) {
            Some(name) => format!("{} {}/{name}", self.vm_id, self.source),
            None => format!("{} {}", self.vm_id, self.source),
        }
    }
}

pub(super) struct Message<'a> {
    timestamp: Option<&'a str>,
    instant: Option<OffsetDateTime>,
    text: &'a str,
}

impl<'a> Message<'a> {
    pub(super) fn parse(line: &'a str) -> Self {
        let (prefix, rest) = line.split_once(char::is_whitespace).unwrap_or((line, ""));
        let ts = prefix
            .strip_prefix('[')
            .and_then(|s| s.strip_suffix(']'))
            .unwrap_or(prefix);
        if let Ok(instant) = OffsetDateTime::parse(ts, &Rfc3339) {
            Self {
                timestamp: Some(ts),
                instant: Some(instant),
                text: rest,
            }
        } else {
            Self {
                timestamp: None,
                instant: None,
                text: line,
            }
        }
    }

    pub(super) fn guest(line: &'a Value) -> Option<Self> {
        if let Some(line) = line.as_str() {
            return Some(Self::parse(line));
        }
        let text = line["text"].as_str()?;
        let timestamp = line["ts"].as_str().filter(|s| !s.is_empty());
        Some(Self {
            timestamp,
            instant: timestamp.and_then(|ts| OffsetDateTime::parse(ts, &Rfc3339).ok()),
            text,
        })
    }
}

#[derive(Serialize)]
struct Line {
    #[serde(flatten)]
    source: Source,
    timestamp: Option<String>,
    time_status: &'static str,
    text: String,
    #[serde(skip)]
    instant: Option<OffsetDateTime>,
}

#[derive(Serialize)]
struct Outcome {
    #[serde(flatten)]
    source: Source,
    status: &'static str,
    lines: usize,
    truncated: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    reason: Option<String>,
}

pub(super) struct Report {
    pub(super) tail: usize,
    now: OffsetDateTime,
    lines: Vec<Line>,
    sources: Vec<Outcome>,
}

impl Report {
    pub(super) fn new(tail: usize) -> Self {
        Self {
            tail,
            now: OffsetDateTime::now_utc(),
            lines: Vec::new(),
            sources: Vec::new(),
        }
    }

    pub(super) fn fail(&mut self, source: Source, reason: impl Into<String>) {
        self.sources.push(Outcome {
            source,
            status: "fail",
            lines: 0,
            truncated: false,
            reason: Some(reason.into()),
        });
    }

    pub(super) fn skip(&mut self, source: Source) {
        self.sources.push(Outcome {
            source,
            status: "skipped",
            lines: 0,
            truncated: false,
            reason: Some("vm_stopped".into()),
        });
    }

    pub(super) fn add(&mut self, source: Source, messages: Vec<Message<'_>>, truncated: bool) {
        self.add_streams(source, [messages], truncated);
    }

    fn append(&mut self, source: &Source, messages: &[Message<'_>]) {
        // Filter secrets per source, before interleaving, clipping or printing.
        let mut texts: Vec<_> = messages.iter().map(|message| message.text).collect();
        redact_key_blocks(&mut texts);
        let mut previous: Option<OffsetDateTime> = None;
        for (msg, text) in messages.iter().zip(texts) {
            let time_status = match msg.instant {
                None if msg.timestamp.is_some() => "invalid",
                None => "missing",
                Some(t)
                    if t > self.now + Duration::minutes(5)
                        || previous.is_some_and(|last| last - t > Duration::minutes(5)) =>
                {
                    "clock_skew"
                }
                Some(_) => "ok",
            };
            if msg.instant.is_some() {
                previous = msg.instant;
            }
            self.lines.push(Line {
                source: source.clone(),
                timestamp: msg.timestamp.map(diagnostic_text),
                time_status,
                text: diagnostic_text(text),
                instant: msg.instant,
            });
        }
    }

    pub(super) fn add_streams<const N: usize>(
        &mut self,
        source: Source,
        streams: [Vec<Message<'_>>; N],
        mut truncated: bool,
    ) {
        let mut count = 0;
        for messages in streams {
            count += messages.len();
            truncated |= messages.iter().any(|msg| msg.text.len() > MAX_LINE_BYTES);
            self.append(&source, &messages);
        }
        self.sources.push(Outcome {
            source,
            status: "ok",
            lines: count.min(self.tail),
            truncated: truncated || count > self.tail,
            reason: None,
        });
        // Stable sort preserves line order within one source at equal times.
        // Undated lines sort first so they cannot displace recent dated events.
        self.lines
            .sort_by(|a, b| (a.instant, &a.source).cmp(&(b.instant, &b.source)));
        self.lines
            .drain(..self.lines.len().saturating_sub(self.tail));
    }

    pub(super) fn emit(self, env: &Environment, format: Format) -> ExitCode {
        let failed = self.sources.iter().filter(|s| s.status == "fail").count();
        let (status, code) = if failed == 0 {
            ("ok", 0)
        } else if self.sources.iter().any(|s| s.status == "ok") {
            ("warn", 0)
        } else {
            ("fail", EXIT_DEBUG)
        };
        let count = self.lines.len();
        let project = &env.spec.project;
        let message = format!("{count} log line(s) for {project}, {failed} source(s) failed");
        match format {
            Format::Json => println!(
                "{}",
                json!({
                    "apiVersion": API_VERSION, "command": COMMAND, "status": status, "exit_code": code,
                    "stack": { "project": project, "name": env.metadata.name },
                    "summary": {
                        "message": message, "tail": self.tail, "lines": count, "failed_sources": failed,
                        "redacted": self.lines.iter().filter(|line| line.text == REDACTED).count(),
                    },
                    "sources": self.sources, "lines": self.lines,
                })
            ),
            Format::Human => {
                for line in self.lines {
                    let ts = line.timestamp.as_deref().unwrap_or("-");
                    let marker = match line.time_status {
                        "ok" => "",
                        "clock_skew" => " [clock skew]",
                        "invalid" => " [invalid time]",
                        _ => " [no time]",
                    };
                    println!("{ts}{marker} {} {}", line.source.label(), line.text);
                }
                for outcome in self.sources {
                    if let Some(reason) = outcome.reason {
                        eprintln!("{} {}: {reason}", outcome.status, outcome.source.label());
                    } else if outcome.truncated {
                        eprintln!("truncated {}", outcome.source.label());
                    }
                }
                if count == 0 {
                    eprintln!("{message}");
                }
            }
        }
        ExitCode::from(code)
    }
}
