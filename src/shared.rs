use crate::{files, gateway, incoming, journal};
use serde_json::Value;
use std::{sync::mpsc, time::Duration};
pub struct Session {
    pub name: String,
    pub key: String,
    pub model: String,
    pub thinking: String,
    pub reasoning: String,
    pub provider: String,
    pub context_used: Option<u64>,
    pub context_limit: Option<u64>,
}
pub struct App {
    pub verbose: bool,
    pub media: Vec<incoming::File>,
    pub journal: Option<journal::Journal>,
    pub snapshot: std::cell::RefCell<Vec<Value>>,
    pub attachment_markers: std::cell::RefCell<std::collections::HashMap<String, Vec<Value>>>,
    pub had_connection: bool,
    pub observed_tools: std::cell::RefCell<Vec<Value>>,
    pub incoming: std::collections::VecDeque<incoming::File>,
    pub media_since: u64,
    pub media_refresh: Option<(std::time::Instant, String, u8)>,
    pub seen_files: std::collections::HashSet<String>,
    pub downloads: Vec<mpsc::Receiver<String>>,
    pub tls_insecure: bool,
    pub tls_pin: Option<String>,
    pub endpoint: String,
    pub sessions: Vec<Session>,
    pub search: String,
    pub selection: Selection,
    pub selected: Option<usize>,
    pub notice: String,
    pub connection: String,
    pub transport_notice: Option<String>,
    pub view_epoch: u64,
    pub request_serial: std::cell::Cell<u64>,
    pub history_serial: u64,
    pub usage: Value,
    pub startup_session: Option<String>,
    pub input: String,
    pub cursor: usize,
    pub catalog: Vec<Value>,
    pub completion: Option<(Vec<String>, usize, String)>,
    pub reasoning_pending: Option<String>,
    pub command_refresh: bool,
    pub models: Vec<Value>,
    pub modal_filter: String,
    pub modal: Option<(String, Vec<String>, Selection)>,
    pub chat: String,
    pub scroll: u16,
    pub page_height: u16,
    pub max_scroll: u16,
    pub follow: bool,
    pub working: bool,
    pub active_runs: std::collections::HashSet<String>,
    pub finished_runs: std::collections::HashSet<String>,
    pub live_run: Option<String>,
    pub live: String,
    live_raw: String,
    pub tick: usize,
    pub commands: mpsc::Sender<gateway::Request>,
}
impl App {
    pub fn new(endpoint: String, commands: mpsc::Sender<gateway::Request>) -> Self {
        Self {
            verbose: false,
            media: Vec::new(),
            endpoint,
            commands,
            input: String::new(),
            cursor: 0,
            catalog: Vec::new(),
            completion: None,
            reasoning_pending: None,
            command_refresh: false,
            models: Vec::new(),
            modal_filter: String::new(),
            modal: None,
            chat: String::new(),
            scroll: 0,
            page_height: 1,
            max_scroll: 0,
            follow: true,
            working: false,
            active_runs: Default::default(),
            finished_runs: Default::default(),
            live_run: None,
            live: String::new(),
            live_raw: String::new(),
            tick: 0,
            sessions: Vec::new(),
            incoming: Default::default(),
            media_since: u64::MAX,
            media_refresh: None,
            seen_files: Default::default(),
            downloads: Vec::new(),
            tls_insecure: false,
            tls_pin: None,
            connection: "DISCONNECTED".into(),
            transport_notice: None,
            view_epoch: 0,
            request_serial: std::cell::Cell::new(0),
            history_serial: 0,
            journal: None,
            snapshot: std::cell::RefCell::new(Vec::new()),
            attachment_markers: Default::default(),
            had_connection: false,
            observed_tools: std::cell::RefCell::new(Vec::new()),
            usage: Value::Null,
            startup_session: None,
            search: String::new(),
            selection: Selection::default().with_selected(Some(0)),
            selected: None,
            notice: "Connecting to Gateway…".into(),
        }
    }
    pub fn observe_run(&mut self, payload: &Value, finished: bool) {
        if let Some(run_id) = payload["runId"].as_str() {
            if finished {
                self.active_runs.remove(run_id);
            } else {
                self.active_runs.insert(run_id.to_owned());
            }
            self.working = !self.active_runs.is_empty();
        } else {
            // Older Gateways/events may omit runId.
            if finished {
                self.active_runs.clear();
            }
            self.working = !finished;
        }
    }
    pub fn schedule_media_refresh(&mut self) {
        if let Some(i) = self.selected {
            self.media_refresh = Some((
                std::time::Instant::now() + Duration::from_secs(1),
                self.sessions[i].key.clone(),
                3,
            ));
        }
    }
    pub fn log(&self, kind: &str, data: Value) {
        if let Some(journal) = &self.journal {
            journal.record(kind, data);
        }
    }

    pub fn session_metadata(&self) -> Value {
        let session = self.selected.and_then(|i| self.sessions.get(i));
        let server = url::Url::parse(&self.endpoint)
            .ok()
            .and_then(|url| {
                Some(format!(
                    "{}:{}",
                    url.host_str()?,
                    url.port_or_known_default()?
                ))
            })
            .unwrap_or_else(|| self.endpoint.clone());
        serde_json::json!({
            "host": self.endpoint, "server": server,
            "name": session.map(|s| s.name.as_str()),
            "sessionKey": session.map(|s| s.key.as_str())
        })
    }

    pub fn log_session(&self) {
        self.snapshot.borrow_mut().clear();
        self.observed_tools.borrow_mut().clear();
        self.log("session", self.session_metadata());
    }

    pub fn message_record(&self, role: &str, text: &str) -> Value {
        journal::entry(
            if role == "user" && text.starts_with('/') {
                "command"
            } else {
                "message"
            },
            serde_json::json!({"role":role, "text":text}),
        )
    }

    pub fn log_message(&self, record: &Value) {
        self.snapshot.borrow_mut().push(record.clone());
        if let Some(journal) = &self.journal {
            journal.record_entry(record);
        }
    }

    pub fn history_records(&self, payload: &Value) {
        let mut records: Vec<_> = payload["messages"]
            .as_array()
            .into_iter()
            .flatten()
            .filter(|m| matches!(m["role"].as_str(), Some("user" | "assistant")))
            .filter_map(|m| {
                let text = message_text(m);
                let mut media = Vec::new();
                incoming::collect(m, &mut media);
                if text.is_empty() && media.is_empty() {
                    return None;
                }
                let mut record = self.message_record(m["role"].as_str().unwrap(), &text);
                record["data"]["media"] =
                    serde_json::json!(media.iter().map(|f| &f.url).collect::<Vec<_>>());
                if let Some(timestamp) = m.get("timestamp") {
                    record["timestamp"] = timestamp.clone();
                }
                Some(record)
            })
            .collect();
        // History is a display/snapshot source, never a journal event. A refresh
        // may contain the entire session, including messages predating this client.
        records.extend(self.observed_tools.borrow().iter().cloned());
        if let Some(session) = self.selected.and_then(|i| self.sessions.get(i)) {
            if let Some(markers) = self.attachment_markers.borrow().get(&session.key) {
                records.extend(markers.iter().cloned());
            }
        }
        records.sort_by_key(|record| record["timestamp"].as_u64().unwrap_or_default());
        *self.snapshot.borrow_mut() = records;
    }

    pub fn request(&self, method: &str, params: Value) {
        let serial = self.request_serial.get() + 1;
        self.request_serial.set(serial);
        if method == "chat.send" {
            if let Some(text) = params["message"].as_str() {
                if !text.is_empty()
                    || params["attachments"]
                        .as_array()
                        .is_none_or(|a| a.is_empty())
                {
                    let record = self.message_record("user", text);
                    self.log_message(&record);
                }
            }
        }
        let _ = self.commands.send(gateway::Request {
            method: method.into(),
            params,
            epoch: self.view_epoch,
            serial,
        });
    }
    pub fn history(&self) {
        if let Some(i) = self.selected {
            self.request(
                "commands.list",
                serde_json::json!({"sessionKey":self.sessions[i].key,"includeArgs":true}),
            );
            self.request(
                "models.list",
                serde_json::json!({"sessionKey":self.sessions[i].key}),
            );
            self.request(
                "chat.history",
                serde_json::json!({"sessionKey":self.sessions[i].key,"limit":100}),
            );
        }
    }
    pub fn visible(&self) -> Vec<usize> {
        let query = self.search.to_lowercase();
        self.sessions
            .iter()
            .enumerate()
            .filter(|(_, s)| {
                format!("{} {}", s.name, s.key)
                    .to_lowercase()
                    .contains(&query)
            })
            .map(|(i, _)| i)
            .collect()
    }
    pub fn move_selection(&mut self, delta: isize) {
        let count = self.visible().len() + 1; // Last item is always New session.
        let current = self.selection.selected().unwrap_or(0).min(count - 1);
        let next = current.saturating_add_signed(delta).min(count - 1);
        self.selection.select(Some(next));
    }
    pub fn pick(&mut self) {
        self.view_epoch += 1;
        let visible = self.visible();
        if let Some(&id) = visible.get(self.selection.selected().unwrap_or(0)) {
            self.media_since = std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .unwrap_or_default()
                .as_millis() as u64;
            self.media_refresh = None;
            self.media.clear();
            self.selected = Some(id);
            self.log_session();
            self.finished_runs.clear();
            self.active_runs.clear();
            self.working = false;
            self.live.clear();
            self.live_raw.clear();
            self.live_run = None;
            self.chat.clear();
            self.history();
            self.scroll = 0;
            self.follow = true;
            self.notice.clear();
            self.request(
                "chat.history",
                serde_json::json!({"sessionKey":self.sessions[id].key,"limit":100}),
            );
        } else {
            self.request(
                "sessions.create",
                serde_json::json!({"displayName":"session"}),
            );
        }
    }
}
pub fn context_label(session: &Session, models: &[Value]) -> String {
    let limit = session.context_limit.or_else(|| {
        models
            .iter()
            .find(|m| {
                let id = m["id"].as_str().unwrap_or("");
                let provider = m["provider"].as_str().unwrap_or("");
                !id.is_empty()
                    && (session.model == format!("{provider}/{id}")
                        || (session.model == id
                            && (provider.is_empty() || provider == session.provider)))
            })
            .and_then(|m| {
                m["contextWindow"]
                    .as_u64()
                    .or_else(|| m["contextTokens"].as_u64())
            })
            .filter(|n| *n > 0)
    });
    pub fn k(n: Option<u64>) -> String {
        n.map(|n| {
            format!("{:.1}", n as f64 / 1000.0)
                .trim_end_matches('0')
                .trim_end_matches('.')
                .to_owned()
                + "k"
        })
        .unwrap_or_else(|| "?".into())
    }
    format!("{}/{}", k(session.context_used), k(limit))
}

pub fn field(value: &Value, names: &[&str]) -> String {
    names
        .iter()
        .find_map(|name| value[*name].as_str().filter(|s| !s.is_empty()))
        .unwrap_or("unknown")
        .to_string()
}
impl App {
    pub fn update(&mut self, update: gateway::Update) {
        match update {
            gateway::Update::Response(request, payload, ok) => {
                if let Some(key) = request.params["sessionKey"].as_str()
                    && !self.selected.is_some_and(|i| self.sessions[i].key == key)
                {
                    return;
                }
                if request.method == "chat.history" {
                    if request.epoch != self.view_epoch || request.serial < self.history_serial {
                        return;
                    }
                    self.history_serial = request.serial;
                }
                if request.method == "chat.send"
                    && let Some(local) = request.params["idempotencyKey"].as_str()
                {
                    if !ok {
                        self.active_runs.remove(local);
                        self.working = !self.active_runs.is_empty();
                    } else if let Some(actual) = payload["runId"].as_str()
                        && actual != local
                        && self.active_runs.remove(local)
                        && !self.finished_runs.contains(actual)
                    {
                        self.active_runs.insert(actual.into());
                    }
                    self.working = !self.active_runs.is_empty();
                }
                if !ok {
                    self.notice = format!("{}: {}", request.method, payload);
                    if request.method == "sessions.patch" {
                        self.reasoning_pending = None;
                    }
                    return;
                }
                self.update(gateway::Update::Reply(request.method, payload));
            }
            gateway::Update::RequestFailed(request) => {
                if request.method == "chat.send" {
                    if let Some(id) = request.params["idempotencyKey"].as_str() {
                        self.active_runs.remove(id);
                    }
                    self.working = !self.active_runs.is_empty();
                    if self
                        .selected
                        .is_some_and(|i| request.params["sessionKey"] == self.sessions[i].key)
                    {
                        self.notice =
                            "Message delivery unconfirmed; check history before resending".into();
                    }
                }
            }

            gateway::Update::Reply(method, payload) => {
                if method == "commands.list" {
                    self.catalog = payload["commands"].as_array().cloned().unwrap_or_default();
                }
                if method == "models.list" {
                    self.models = payload["models"].as_array().cloned().unwrap_or_default();
                    if self.modal.is_some()
                        && self
                            .modal
                            .as_ref()
                            .is_some_and(|(_, options, _)| options.len() <= 1)
                    {
                        let kind = self.modal.as_ref().unwrap().0.clone();
                        self.open_modal(&kind);
                    }
                }
                if method == "chat.send"
                    && (self.command_refresh || self.reasoning_pending.is_some())
                {
                    self.request("sessions.list", serde_json::json!({"limit":200,"includeDerivedTitles":true,"excludeSubagents":true}));
                }
                if method == "sessions.patch" {
                    if let Some(value) = self.reasoning_pending.take()
                        && let Some(i) = self.selected
                    {
                        self.sessions[i].reasoning = value;
                    }
                    self.notice = "Session settings updated".into();
                    self.request("sessions.list", serde_json::json!({"limit":200,"includeDerivedTitles":true,"excludeSubagents":true}));
                }
                if method == "error" {
                    self.reasoning_pending = None;
                    self.notice = payload.to_string();
                    self.active_runs.clear();
                    self.working = false;
                }
                if method == "sessions.create" {
                    let key = payload["key"]
                        .as_str()
                        .or(payload["session"]["key"].as_str());
                    if let Some(key) = key {
                        self.sessions.push(Session {
                            name: "session".into(),
                            key: key.into(),
                            model: "unknown".into(),
                            thinking: "unknown".into(),
                            reasoning: "unknown".into(),
                            provider: String::new(),
                            context_used: None,
                            context_limit: None,
                        });
                        self.selected = Some(self.sessions.len() - 1);
                        self.log_session();
                        self.notice.clear();
                        self.chat.clear();
                        self.input.clear();
                        self.cursor = 0;
                        self.history();
                    } else {
                        self.notice = "Created; refresh session list to select".into();
                    }
                }
                if method == "chat.history" {
                    if let Some(messages) = payload["messages"].as_array() {
                        for message in messages {
                            let new_reply = message["timestamp"]
                                .as_u64()
                                .is_some_and(|t| t >= self.media_since);
                            let mut files = Vec::new();
                            incoming::collect(message, &mut files);
                            for file in files {
                                if !self.media.iter().any(|f| f.url == file.url) {
                                    self.media.push(file.clone());
                                }
                                if message["role"] == "assistant"
                                    && new_reply
                                    && self.seen_files.insert(file.url.clone())
                                {
                                    self.incoming.push_back(file);
                                }
                            }
                        }
                    }

                    if let Some(i) = self.selected
                        && let Some(t) = payload["thinkingLevel"].as_str()
                    {
                        self.sessions[i].thinking = t.into();
                    }

                    // Delayed post-command/media refreshes can contain a snapshot
                    // from before the next chat.send. Keep the optimistic user turn
                    // and live tool output until the run finishes; final events
                    // schedule fresh history again. Media above is still collected.
                    if !self.working {
                        self.history_records(&payload);
                        self.chat = payload["messages"]
                            .as_array()
                            .map(|rows| {
                                rows.iter()
                                    .filter_map(|m| {
                                        let role = m["role"].as_str()?;
                                        if role != "user" && role != "assistant" {
                                            return None;
                                        }
                                        let text = message_text(m);
                                        if text.is_empty() {
                                            None
                                        } else {
                                            Some(format!("{role} › {text}"))
                                        }
                                    })
                                    .collect::<Vec<_>>()
                                    .join("\n\n")
                            })
                            .unwrap_or_default();
                    }
                }
            }
            gateway::Update::Event(v) => {
                let p = &v["payload"];
                if p["runId"]
                    .as_str()
                    .is_some_and(|id| self.finished_runs.contains(id))
                {
                    return;
                }
                if self.selected.is_some_and(|i| {
                    p["sessionKey"].as_str() == Some(self.sessions[i].key.as_str())
                }) {
                    if v["event"] == "chat" || v["event"] == "agent" {
                        let mut files = Vec::new();
                        incoming::collect(p, &mut files);
                        for file in files {
                            if !self.media.iter().any(|f| f.url == file.url) {
                                self.media.push(file.clone());
                            }
                            if self.seen_files.insert(file.url.clone()) {
                                self.incoming.push_back(file);
                            }
                        }
                    }
                    if v["event"] == "chat" {
                        self.notice =
                            format!("Agent: {}", p["state"].as_str().unwrap_or("working"));
                        if p["state"] == "delta" {
                            if !reasoning_only(p) && !reasoning_only(&p["message"]) {
                                let run = p["runId"].as_str().map(str::to_owned);
                                if self.live_run != run {
                                    self.live_raw.clear();
                                    self.live.clear();
                                    self.live_raw.clear();
                                }
                                // Gateway wire projection can omit message after the first
                                // snapshot. deltaText is incremental unless replace=true.
                                if let Some(delta) = p["deltaText"].as_str() {
                                    if p["replace"] == true {
                                        self.live_raw = delta.to_owned();
                                    } else {
                                        self.live_raw.push_str(delta);
                                    }
                                    self.live = visible_assistant_text(&self.live_raw);
                                    self.live_run = run;
                                } else if p["message"].get("content").is_some() {
                                    self.live_raw = raw_message_text(&p["message"]);
                                    self.live = message_text(&p["message"]);
                                    self.live_run = run;
                                }
                            }
                            self.observe_run(p, false);
                        } else if matches!(p["state"].as_str(), Some("final" | "aborted" | "error"))
                        {
                            self.view_epoch += 1;
                            if let Some(id) = p["runId"].as_str() {
                                self.finished_runs.insert(id.into());
                            }
                            self.observe_run(p, true);
                            self.command_refresh = false;
                            self.reasoning_pending = None;
                            self.request("sessions.list", serde_json::json!({"limit":200,"includeDerivedTitles":true,"excludeSubagents":true}));
                            let final_text = message_text(&p["message"]);
                            self.schedule_media_refresh();

                            let owns_live = self.live_run.as_deref() == p["runId"].as_str();
                            let text = if final_text.is_empty() && owns_live {
                                self.live_run = None;
                                {
                                    self.live_raw.clear();
                                    std::mem::take(&mut self.live)
                                }
                            } else {
                                if owns_live {
                                    self.live.clear();
                                    self.live_raw.clear();
                                    self.live_run = None;
                                }
                                final_text
                            };
                            let mut media = Vec::new();
                            incoming::collect(p, &mut media);
                            if !text.is_empty() || !media.is_empty() {
                                let mut record = self.message_record("assistant", &text);
                                record["data"]["runId"] = p["runId"].clone();
                                record["data"]["media"] = serde_json::json!(
                                    media.iter().map(|f| &f.url).collect::<Vec<_>>()
                                );
                                self.log_message(&record);
                                self.chat.push_str(&format!("\n\nassistant › {text}"));
                            }
                        } else if p["state"] == "status" {
                            self.observe_run(p, false);
                        }
                    }
                    if v["event"] == "agent" {
                        let data = &p["data"];
                        if p["stream"] == "lifecycle" {
                            match data["phase"].as_str() {
                                Some("start") => self.observe_run(p, false),
                                Some("end" | "error") => {
                                    // chat terminal owns run retirement. A lifecycle end
                                    // can precede its final and another run's start.
                                    self.working = !self.active_runs.is_empty();
                                    self.schedule_media_refresh();
                                }
                                _ => (),
                            }
                        }
                        if p["stream"] == "tool" {
                            self.observe_run(p, false);
                            if data["phase"] == "start" {
                                let record = journal::entry(
                                    "tool_call",
                                    serde_json::json!({
                                        "name": data["name"], "args": data["args"],
                                        "autoExpand": self.verbose
                                    }),
                                );
                                self.observed_tools.borrow_mut().push(record.clone());
                                self.snapshot.borrow_mut().push(record.clone());
                                if let Some(journal) = &self.journal {
                                    journal.record_entry(&record);
                                }
                                self.chat
                                    .push_str(&format!("\n\n⚙ {}", tool_call_label(data)));
                            }
                        }
                    }
                }
            }

            gateway::Update::Status(status) => {
                let restored =
                    status.starts_with("CONNECTED") && !self.connection.starts_with("CONNECTED");
                if status.starts_with("CONNECTED") {
                    if restored && self.had_connection {
                        self.log("connection", serde_json::json!({"status":"restored"}));
                    }
                    self.had_connection = true;
                }
                self.connection = status;
                if restored {
                    if self.transport_notice.as_deref() == Some(self.notice.as_str()) {
                        self.notice.clear();
                    }
                    self.transport_notice = None;
                    if self.selected.is_some() {
                        self.history();
                    }
                }
            }
            gateway::Update::Error(error) => {
                if self.connection.starts_with("CONNECTED") {
                    self.log("connection", serde_json::json!({"status":"disconnected"}));
                }
                self.connection = "DISCONNECTED".into();
                self.view_epoch += 1;
                self.live.clear();
                self.live_raw.clear();
                self.live_run = None;
                self.media_refresh = None;
                self.reasoning_pending = None;
                self.command_refresh = false;
                self.transport_notice = Some(error.clone());
                self.active_runs.clear();
                self.working = false;
                self.notice = error;
                self.usage = Value::Null;
            }
            gateway::Update::Usage(usage) => self.usage = usage,
            gateway::Update::Sessions(payload) => {
                let selected_key = self
                    .selected
                    .and_then(|i| self.sessions.get(i))
                    .map(|s| s.key.clone());
                if let Some(rows) = payload["sessions"].as_array() {
                    self.sessions = rows
                        .iter()
                        .filter(|r| r["key"].is_string())
                        .map(|r| {
                            let mut model = field(r, &["model", "modelOverride"]);
                            if model == "unknown" {
                                model = field(&payload["defaults"], &["model"]);
                            }
                            Session {
                                name: field(r, &["label", "displayName", "derivedTitle", "key"]),
                                key: field(r, &["key"]),
                                context_used: if r["totalTokensFresh"] == false
                                    || r["usageReport"]["state"] == "unavailable"
                                {
                                    None
                                } else {
                                    r["totalTokens"].as_u64()
                                },
                                context_limit: r["contextTokens"].as_u64().filter(|n| *n > 0),
                                model,
                                thinking: inherited(r, &payload["defaults"], "thinkingLevel"),
                                reasoning: inherited(r, &payload["defaults"], "reasoningLevel"),
                                provider: field(r, &["modelProvider", "providerOverride"]),
                            }
                        })
                        .collect();
                    self.selected = selected_key
                        .and_then(|key| self.sessions.iter().position(|s| s.key == key));
                    if let Some(target) = self.startup_session.take() {
                        match resolve_startup_session(rows, &target) {
                            Ok(key) => {
                                if let Some(index) = self.sessions.iter().position(|s| s.key == key)
                                {
                                    self.selection.select(Some(index));
                                    self.pick();
                                }
                            }
                            Err(error) => {
                                self.notice = error;
                                return;
                            }
                        }
                    }
                    let max = self.visible().len();
                    self.selection
                        .select(Some(self.selection.selected().unwrap_or(0).min(max)));
                    if self.selected.is_none() {
                        self.notice = format!("{} sessions loaded", self.sessions.len());
                    }
                } else {
                    self.notice = "Unexpected sessions.list response".into();
                }
            }
        }
    }
    pub fn quota(&self, provider: Option<&str>) -> String {
        let now = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap_or_default()
            .as_millis() as u64;
        self.quota_at(provider, now)
    }
    pub fn quota_at(&self, provider: Option<&str>, now_ms: u64) -> String {
        let Some(providers) = self.usage["providers"].as_array() else {
            return "quota unavailable".into();
        };
        let Some(provider) = provider else {
            return "quota: select session".into();
        };
        for p in providers {
            if p["provider"].as_str() != Some(provider) {
                continue;
            }
            if let Some(windows) = p["windows"].as_array() {
                let labels = windows
                    .iter()
                    .filter_map(|w| {
                        let label = w["label"].as_str()?;
                        let used = w["usedPercent"].as_f64()?;
                        let reset = w["resetAt"]
                            .as_u64()
                            .filter(|at| *at > 0)
                            .map(|at| {
                                let minutes = at.saturating_sub(now_ms).div_ceil(60_000);
                                if minutes == 0 {
                                    " · 0m".into()
                                } else if minutes >= 1440 {
                                    format!(" · {}d {}h", minutes / 1440, minutes % 1440 / 60)
                                } else if minutes >= 60 {
                                    format!(" · {}h {}m", minutes / 60, minutes % 60)
                                } else {
                                    format!(" · {minutes}m")
                                }
                            })
                            .unwrap_or_default();
                        Some(format!(
                            "{} {:.0}%{}",
                            label,
                            (100.0 - used).clamp(0.0, 100.0),
                            reset
                        ))
                    })
                    .collect::<Vec<_>>();
                if !labels.is_empty() {
                    return labels.join(" / ");
                }
            }
        }
        "quota unavailable".into()
    }
}
#[derive(clap::Parser)]
#[command(version, about = "OpenClaw terminal client")]
pub struct Cli {
    /// Automatically expand tool calls (local display only; MCP methods omit arguments)
    #[arg(long)]
    pub verbose: bool,
    /// Gateway host:port or wss:// URL
    pub endpoint: String,
    /// Open a session by exact name, session ID, or key
    #[arg(short = 's', long = "session", value_name = "NAME_OR_ID")]
    pub session: Option<String>,
    /// Local avatar image for the agent in the native macOS frontend
    #[arg(long, value_name = "FILE")]
    pub agent_avatar: Option<std::path::PathBuf>,
    /// Local avatar image for the user in the native macOS frontend
    #[arg(long, value_name = "FILE")]
    pub user_avatar: Option<std::path::PathBuf>,
    /// Append session activity as NDJSON (without binary attachments)
    #[arg(short = 'l', long, value_name = "FILENAME")]
    pub log: Option<std::path::PathBuf>,
    /// SHA-256 fingerprint of the DER leaf certificate
    #[arg(long, value_name = "HEX", conflicts_with = "tls_insecure")]
    pub tls_sha256: Option<String>,
    /// Disable TLS certificate verification (self-signed gateways)
    #[arg(long)]
    pub tls_insecure: bool,
}
/// Reasoning is not a chat bubble, even when a provider wraps it as text.
fn reasoning_only(m: &Value) -> bool {
    m["isReasoning"] == true
        || m["isReasoningSnapshot"] == true
        || matches!(
            m["channel"].as_str(),
            Some("analysis" | "reasoning" | "thinking")
        )
        || matches!(
            m["type"].as_str(),
            Some("thinking" | "reasoning" | "redacted_thinking")
        )
        || m["__openclaw"]["catalogDisplay"]["type"] == "reasoning"
}

fn visible_assistant_text(text: &str) -> String {
    // Only leading provider wrappers, never tags quoted inside a normal answer.
    let mut rest = text.trim_start();
    loop {
        let pair = [
            ("<think>", "</think>"),
            ("<thinking>", "</thinking>"),
            ("<reasoning>", "</reasoning>"),
        ]
        .into_iter()
        .find(|(open, _)| rest.starts_with(open));
        if let Some((open, close)) = pair {
            let Some(end) = rest[open.len()..].find(close) else {
                return String::new();
            };
            rest = rest[open.len() + end + close.len()..].trim_start();
        } else {
            // Do not briefly render a partially streamed opening delimiter.
            if !rest.is_empty()
                && ["<think>", "<thinking>", "<reasoning>"]
                    .iter()
                    .any(|tag| tag.starts_with(rest))
            {
                return String::new();
            }
            return rest.to_owned();
        }
    }
}

fn raw_message_text(m: &Value) -> String {
    if reasoning_only(m) {
        return String::new();
    }
    if let Some(s) = m["content"].as_str() {
        s.to_owned()
    } else {
        m["content"]
            .as_array()
            .map(|a| {
                a.iter()
                    .filter(|v| v["type"] == "text" && !reasoning_only(v))
                    .filter_map(|v| v["text"].as_str())
                    .collect::<Vec<_>>()
                    .join("\n")
            })
            .unwrap_or_default()
    }
}
pub fn message_text(m: &Value) -> String {
    let text = raw_message_text(m);
    if m["role"] == "assistant" {
        visible_assistant_text(&text)
    } else {
        text
    }
}

pub fn inherited(row: &Value, defaults: &Value, name: &str) -> String {
    row[name]
        .as_str()
        .or(defaults[name].as_str())
        .unwrap_or("default")
        .into()
}

impl App {
    pub fn move_cursor_vertical(&mut self, direction: isize) {
        let start = self.input[..self.cursor].rfind('\n').map_or(0, |i| i + 1);
        let column = self.input[start..self.cursor].chars().count();
        let target = if direction < 0 {
            if start == 0 {
                return;
            }
            let end = start - 1;
            (self.input[..end].rfind('\n').map_or(0, |i| i + 1), end)
        } else {
            let Some(end) = self.input[self.cursor..]
                .find('\n')
                .map(|i| self.cursor + i)
            else {
                return;
            };
            let start = end + 1;
            (
                start,
                self.input[start..]
                    .find('\n')
                    .map_or(self.input.len(), |i| start + i),
            )
        };
        self.cursor = self.input[target.0..target.1]
            .char_indices()
            .nth(column)
            .map_or(target.1, |(i, _)| target.0 + i);
    }
}

impl App {
    pub fn word_move(&mut self, right: bool) {
        if self.selected.is_none() {
            return;
        }
        if right {
            while let Some(c) = self.input[self.cursor..].chars().next() {
                if c.is_whitespace() {
                    break;
                }
                self.cursor += c.len_utf8();
            }
            while let Some(c) = self.input[self.cursor..].chars().next() {
                if !c.is_whitespace() {
                    break;
                }
                self.cursor += c.len_utf8();
            }
        } else {
            while let Some(c) = self.input[..self.cursor].chars().next_back() {
                if !c.is_whitespace() {
                    break;
                }
                self.cursor -= c.len_utf8();
            }
            while let Some(c) = self.input[..self.cursor].chars().next_back() {
                if c.is_whitespace() {
                    break;
                }
                self.cursor -= c.len_utf8();
            }
        }
    }
}

impl App {
    pub fn modal_options(&self, kind: &str) -> Vec<String> {
        let Some(i) = self.selected else {
            return Vec::new();
        };
        let mut options = vec!["default".to_owned()];
        if kind == "model" {
            options.extend(self.models.iter().filter_map(|m| {
                let id = m["id"].as_str()?;
                let provider = m["provider"].as_str().unwrap_or("");
                Some(
                    if provider.is_empty() || id.starts_with(&format!("{provider}/")) {
                        id.into()
                    } else {
                        format!("{provider}/{id}")
                    },
                )
            }));
        } else if let Some(m) = self.models.iter().find(|m| {
            m["id"].as_str().is_some_and(|id| {
                id == self.sessions[i].model || self.sessions[i].model.ends_with(&format!("/{id}"))
            })
        }) && let Some(levels) = m["thinkingLevels"].as_array()
        {
            options.extend(
                levels
                    .iter()
                    .filter_map(|v| v.as_str().or_else(|| v["id"].as_str()).map(str::to_owned)),
            );
        }
        options.sort_by_cached_key(|value| value.to_lowercase());
        options.dedup();
        options
    }
    pub fn open_modal(&mut self, kind: &str) {
        let Some(i) = self.selected else {
            return;
        };
        let current = if kind == "model" {
            &self.sessions[i].model
        } else {
            &self.sessions[i].thinking
        };
        let options = self.modal_options(kind);
        let selected = options
            .iter()
            .position(|v| v == current || v.ends_with(&format!("/{current}")))
            .unwrap_or(0);
        let selected = if self.modal_filter.is_empty() {
            selected
        } else {
            0
        };
        self.modal = Some((
            kind.into(),
            options,
            Selection::default().with_selected(Some(selected)),
        ));
    }
}

impl App {
    pub fn complete(&mut self, reverse: bool) {
        if !self.input.starts_with('/') {
            return;
        }
        // A completed directory starts a new completion scope on the next Tab.
        if self.input.starts_with("/attach ") && self.input[..self.cursor].ends_with('/') {
            self.completion = None;
        }
        if let Some((choices, index, suffix)) = &mut self.completion {
            *index = if reverse {
                (*index + choices.len() - 1) % choices.len()
            } else {
                (*index + 1) % choices.len()
            };
            self.input = format!("{}{}", choices[*index], suffix);
            self.cursor = choices[*index].len();
            return;
        }
        let prefix = &self.input[..self.cursor];
        let mut choices = Vec::new();
        if let Some(path) = prefix.strip_prefix("/attach ") {
            choices = files::complete(path);
        } else if !prefix.contains(char::is_whitespace) {
            choices.push("/attach".into());
            choices.push("/save".into());
            for c in &self.catalog {
                if let Some(name) = c["name"].as_str() {
                    choices.push(format!("/{}", name.trim_start_matches('/')));
                }
                if let Some(aliases) = c["textAliases"].as_array() {
                    choices.extend(aliases.iter().filter_map(|a| a.as_str().map(str::to_owned)));
                }
            }
        } else {
            let start = prefix.rfind(char::is_whitespace).unwrap() + 1;
            let head = &prefix[..start];
            let words: Vec<_> = prefix.split_whitespace().collect();
            let command = words.first().copied().unwrap_or("");
            let arg_index = head.split_whitespace().count().saturating_sub(1);
            if command == "/model" && arg_index == 0 {
                for m in &self.models {
                    if let (Some(provider), Some(id)) = (m["provider"].as_str(), m["id"].as_str()) {
                        choices.push(format!("{head}{provider}/{id}"));
                    }
                }
            }
            for c in &self.catalog {
                let matches = c["name"]
                    .as_str()
                    .is_some_and(|n| n.trim_start_matches('/') == command.trim_start_matches('/'))
                    || c["textAliases"]
                        .as_array()
                        .is_some_and(|a| a.iter().any(|v| v == command));
                if matches && let Some(values) = c["args"][arg_index]["choices"].as_array() {
                    for v in values {
                        if let Some(value) = v.as_str().or(v["value"].as_str()) {
                            choices.push(format!("{head}{value}"));
                        }
                    }
                }
            }
        }
        choices.retain(|v| v.starts_with(prefix));
        choices.sort();
        choices.dedup();
        if choices.is_empty() {
            return;
        }
        let suffix = self.input[self.cursor..].to_owned();
        if !suffix.starts_with(char::is_whitespace) {
            for choice in &mut choices {
                if !choice.ends_with('/') {
                    choice.push(' ');
                }
            }
        }
        let index = if reverse { choices.len() - 1 } else { 0 };
        self.input = format!("{}{}", choices[index], suffix);
        self.cursor = choices[index].len();
        self.completion = Some((choices, index, suffix));
    }
}

impl App {
    pub fn send_chat(&mut self, message: String) {
        if message.trim() == "/attach" {
            self.notice = "Usage: /attach PATH [caption]".into();
            self.input = "/attach ".into();
            self.cursor = self.input.len();
            return;
        }
        if message.trim() == "/save" || message.starts_with("/save ") {
            let filename = message.strip_prefix("/save").unwrap().trim();
            if filename.is_empty() {
                self.notice = "Usage: /save FILENAME".into();
                return;
            }
            self.log(
                "command",
                serde_json::json!({"role":"user", "text":message}),
            );
            let mut records = vec![journal::entry("session", self.session_metadata())];
            records.extend(self.snapshot.borrow().iter().cloned());
            if !self.live.is_empty() {
                records.push(self.message_record("assistant", &self.live));
            }
            let path = files::expand(filename);
            match journal::save(&path, &records) {
                Ok(()) => {
                    self.notice = format!("History snapshot saved to {filename}");
                }
                Err(error) => self.notice = format!("History snapshot save failed: {error}"),
            }
            return;
        }
        if !self.connection.starts_with("CONNECTED") {
            self.notice = "Offline; message kept in input".into();
            self.input = message;
            self.cursor = self.input.len();
            return;
        }

        let attachment_label = message.strip_prefix("/attach ").map(|raw| {
            let (path, _) = files::split_attachment(raw);
            format!("📎 {path}")
        });
        let (message, attachments) = if let Some(path) = message.strip_prefix("/attach ") {
            let (path, caption) = files::split_attachment(path);
            match files::load(&path) {
                Ok(file) => (caption.to_owned(), vec![file]),
                Err(e) => {
                    self.notice = format!("Attachment: {e}");
                    self.input = message;
                    self.cursor = self.input.len();
                    return;
                }
            }
        } else {
            (message, Vec::new())
        };

        self.view_epoch += 1;
        self.command_refresh |= message.starts_with('/');
        let Some(i) = self.selected else {
            return;
        };
        let nonce = format!(
            "veyterm-{}",
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .unwrap_or_default()
                .as_nanos()
        );
        self.active_runs.insert(nonce.clone());
        if let Some(label) = &attachment_label {
            // Local display metadata only; never add filesystem paths to the RPC prompt.
            let mut record = self.message_record("user", label);
            record["data"]["localAttachment"] = Value::Bool(true);
            self.attachment_markers
                .borrow_mut()
                .entry(self.sessions[i].key.clone())
                .or_default()
                .push(record.clone());
            self.log_message(&record);
        }
        // Terminal followups should steer the running turn, not inherit a
        // channel's interrupt policy and cancel context preparation repeatedly.
        self.request("chat.send", serde_json::json!({"sessionKey":self.sessions[i].key,"message":message,"idempotencyKey":nonce,"attachments":attachments,"queueMode":"steer"}));
        let display = match attachment_label {
            Some(label) if message.is_empty() => label,
            Some(label) => format!("{label}\n{message}"),
            None => message.clone(),
        };
        self.chat.push_str(&format!("\n\nuser › {display}"));
        self.notice = "Sending…".into();
        self.follow = true;
        if !self.working {
            self.live.clear();
            self.live_raw.clear();
            self.live_run = None;
        }
        self.working = true;
    }
}

pub fn erase_input(input: &mut String, cursor: &mut usize, word: bool) {
    let end = *cursor;
    let mut start = end;
    if word {
        while start > 0 {
            let c = input[..start].chars().next_back().unwrap();
            if !c.is_whitespace() {
                break;
            }
            start -= c.len_utf8();
        }
        while start > 0 {
            let c = input[..start].chars().next_back().unwrap();
            if c.is_whitespace() {
                break;
            }
            start -= c.len_utf8();
        }
    } else {
        start = input[..end].rfind('\n').map_or(0, |i| i + 1);
    }
    input.drain(start..end);
    *cursor = start;
}
pub fn resolve_startup_session(rows: &[Value], target: &str) -> Result<String, String> {
    let ids: Vec<_> = rows
        .iter()
        .filter(|r| r["key"].as_str() == Some(target) || r["sessionId"].as_str() == Some(target))
        .collect();
    let matches = if ids.is_empty() {
        rows.iter()
            .filter(|r| field(r, &["label", "displayName", "derivedTitle", "key"]) == target)
            .collect::<Vec<_>>()
    } else {
        ids
    };
    match matches.as_slice() {
        [row] => row["key"]
            .as_str()
            .map(str::to_owned)
            .ok_or("Session has no key".into()),
        [] => Err(format!("Session not found: {target}")),
        _ => Err(format!(
            "Ambiguous session name or ID: {target}; use a unique session ID"
        )),
    }
}
/// MCP names use mcp__server__method or server.method. Built-in namespaces
/// also use dots, but their arguments should remain visible.
pub fn mcp_tool(name: &str) -> bool {
    name.starts_with("mcp__")
        || name.starts_with("mcp.")
        || (name.contains('.')
            && ![
                "functions.",
                "openclaw.",
                "web.",
                "clock.",
                "image_gen.",
                "browser.",
                "collaboration.",
            ]
            .iter()
            .any(|prefix| name.starts_with(prefix)))
}
pub fn tool_call_label(data: &Value) -> String {
    let name = data["name"].as_str().unwrap_or("tool");
    let args = &data["args"];
    if args.is_null() || mcp_tool(name) {
        return name.to_owned();
    }
    let formatted = serde_json::to_string_pretty(args).unwrap_or_else(|_| args.to_string());
    format!("{name}\n{formatted}")
}

/// UI-neutral list cursor. Rendering offsets belong to the frontend.
#[derive(Default)]
pub struct Selection {
    index: Option<usize>,
    pub offset: usize,
}
impl Selection {
    pub fn with_selected(mut self, index: Option<usize>) -> Self {
        self.index = index;
        self
    }
    pub fn selected(&self) -> Option<usize> {
        self.index
    }
    pub fn select(&mut self, index: Option<usize>) {
        self.index = index;
    }
}

impl App {
    pub fn poll_background(&mut self) -> bool {
        let mut dirty = false;
        if let Some(error) = self.journal.as_ref().and_then(journal::Journal::take_error) {
            self.notice = error;
            dirty = true;
        }
        self.downloads.retain(|rx| match rx.try_recv() {
            Ok(status) => {
                self.chat.push_str(&format!("\n\n{status}"));
                dirty = true;
                false
            }
            Err(mpsc::TryRecvError::Empty) => true,
            Err(_) => false,
        });
        if self
            .media_refresh
            .as_ref()
            .is_some_and(|(at, _, _)| std::time::Instant::now() >= *at)
        {
            let (_, key, remaining) = self.media_refresh.take().unwrap();
            if self.selected.is_some_and(|i| self.sessions[i].key == key) {
                self.request(
                    "chat.history",
                    serde_json::json!({"sessionKey":key,"limit":200}),
                );
                if remaining > 1 {
                    self.media_refresh = Some((
                        std::time::Instant::now() + Duration::from_secs(1),
                        key,
                        remaining - 1,
                    ));
                }
            }
        }

        dirty
    }
}

#[cfg(test)]
mod quota_reset_tests {
    use super::*;
    use serde_json::json;
    #[test]
    fn reset_countdown_uses_selected_provider_and_millisecond_deadline() {
        let (tx, _) = mpsc::channel();
        let mut app = App::new("test".into(), tx);
        app.usage = json!({"providers":[{"provider":"other","windows":[{"label":"wrong","usedPercent":99}]},{"provider":"chosen","windows":[{"label":"5h","usedPercent":20,"resetAt":7_200_000},{"label":"Week","usedPercent":50,"resetAt":176_400_000}]}]});
        assert_eq!(
            app.quota_at(Some("chosen"), 3_600_000),
            "5h 80% · 1h 0m / Week 50% · 2d 0h"
        );
        assert!(app.quota_at(Some("chosen"), 7_199_999).contains("1m"));
        assert!(app.quota_at(Some("chosen"), 7_200_000).contains("0m"));
        assert_eq!(app.quota_at(Some("other"), 0), "wrong 1%");
        assert_eq!(app.quota_at(Some("missing"), 0), "quota unavailable");
    }
}

impl App {
    pub fn cycle_reasoning(&mut self) {
        if self.selected.is_none() || self.reasoning_pending.is_some() {
            return;
        }
        let i = self.selected.unwrap();
        let next = match self.sessions[i].reasoning.as_str() {
            "on" => "stream",
            "stream" => "off",
            _ => "on",
        };
        self.request(
                    "chat.send",
                    serde_json::json!({"sessionKey":self.sessions[i].key,"message":format!("/reasoning {next}"),"idempotencyKey":format!("veyterm-reasoning-{}",std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap_or_default().as_nanos())}),
                );
        self.reasoning_pending = Some(next.into());
    }
}

#[cfg(test)]
mod attachment_display_tests {
    use super::*;
    use serde_json::json;
    #[test]
    fn sent_path_survives_history_refresh_without_changing_rpc_caption() {
        let (tx, rx) = mpsc::channel();
        let mut app = App::new("wss://test".into(), tx);
        app.update(gateway::Update::Sessions(
            json!({"sessions":[{"key":"a"},{"key":"b"}]}),
        ));
        app.selected = Some(0);
        app.connection = "CONNECTED".into();
        let path =
            std::env::temp_dir().join(format!("veyterm-attachment-{}.txt", std::process::id()));
        std::fs::write(&path, b"test").unwrap();
        app.send_chat(format!("/attach {}", path.display()));
        let sent = rx.try_iter().find(|r| r.method == "chat.send").unwrap();
        assert_eq!(sent.params["message"], "");
        let marker = format!("📎 {}", path.display());
        assert_eq!(app.snapshot.borrow()[0]["data"]["text"], marker);
        assert_eq!(app.snapshot.borrow().len(), 1);
        for _ in 0..2 {
            app.history_records(&json!({"messages":[]}));
        }
        assert_eq!(app.snapshot.borrow().len(), 1);
        assert_eq!(app.snapshot.borrow()[0]["data"]["text"], marker);
        app.selected = Some(1);
        app.history_records(&json!({"messages":[]}));
        assert!(app.snapshot.borrow().is_empty());
        std::fs::remove_file(path).unwrap();
    }
}

impl App {
    pub fn display_chat(&self) -> String {
        let mut text = self.chat.clone();
        if !self.verbose {
            for record in self.observed_tools.borrow().iter() {
                let data = &record["data"];
                if let Some(name) = data["name"].as_str().filter(|name| !mcp_tool(name)) {
                    text = text.replace(
                        &format!("⚙ {}", tool_call_label(data)),
                        &format!("⚙ {name} ›"),
                    );
                }
            }
        }
        text
    }
}

#[cfg(test)]
mod verbose_display_tests {
    use super::*;
    use clap::Parser;
    use serde_json::json;
    #[test]
    fn verbose_is_opt_in_and_expands_all_non_mcp_tools() {
        assert!(!Cli::try_parse_from(["veyterm", "host"]).unwrap().verbose);
        assert!(
            Cli::try_parse_from(["veyterm", "host", "--verbose"])
                .unwrap()
                .verbose
        );
        let (tx, rx) = mpsc::channel();
        let mut app = App::new("wss://host".into(), tx);
        let bash = json!({"name":"bash","args":{"command":"printf hello"}});
        let other = json!({"name":"read","args":{"path":"/tmp/file"}});
        app.chat = format!(
            "user › hi\n\n⚙ {}\n\n⚙ {}\n\nassistant › done",
            tool_call_label(&bash),
            tool_call_label(&other)
        );
        app.observed_tools.borrow_mut().extend([
            json!({"type":"tool_call","data":bash}),
            json!({"type":"tool_call","data":other}),
        ]);
        let original = app.chat.clone();
        assert!(app.display_chat().contains("⚙ bash ›"));
        assert!(!app.display_chat().contains("printf hello"));
        assert!(!app.display_chat().contains("/tmp/file"));
        assert!(app.display_chat().contains("⚙ read ›"));
        app.verbose = true;
        assert_eq!(app.display_chat(), original);
        app.verbose = false;
        assert_eq!(app.chat, original);
        assert!(rx.try_recv().is_err());
        app.send_chat(" /attach ".into());
        assert!(rx.try_recv().is_err());
        assert_eq!(app.input, "/attach ");
    }
}

#[cfg(test)]
mod tool_arrival_tests {
    use super::*;
    use serde_json::json;
    #[test]
    fn gui_expansion_is_captured_at_arrival_not_retroactive() {
        let (tx, _) = mpsc::channel();
        let mut app = App::new("wss://test".into(), tx);
        app.update(gateway::Update::Sessions(json!({"sessions":[{"key":"s"}]})));
        app.selected = Some(0);
        for (verbose, name) in [(false, "bash"), (true, "web_search"), (false, "read")] {
            app.verbose = verbose;
            app.update(gateway::Update::Event(json!({"event":"agent","payload":{"sessionKey":"s","stream":"tool","data":{"phase":"start","name":name,"args":{"command":"true"}}}})));
        }
        let flags: Vec<_> = app
            .snapshot
            .borrow()
            .iter()
            .map(|r| r["data"]["autoExpand"].clone())
            .collect();
        assert_eq!(flags, vec![json!(false), json!(true), json!(false)]);
        app.verbose = true;
        app.history_records(&json!({"messages":[]}));
        let flags: Vec<_> = app
            .snapshot
            .borrow()
            .iter()
            .map(|r| r["data"]["autoExpand"].clone())
            .collect();
        assert_eq!(flags, vec![json!(false), json!(true), json!(false)]);
    }
}

#[cfg(test)]
mod mcp_display_tests {
    use super::*;
    use serde_json::json;
    #[test]
    fn mcp_arguments_are_hidden_in_both_verbose_modes() {
        for name in ["mcp__tb_primary__read", "tb_primary.read", "mcp.read"] {
            let data = json!({"name":name,"args":{"path":"private-path","options":{"limit":3}}});
            assert_eq!(tool_call_label(&data), name);
            let (tx, _) = mpsc::channel();
            let mut app = App::new("test".into(), tx);
            app.chat = format!("⚙ {}", tool_call_label(&data));
            app.observed_tools
                .borrow_mut()
                .push(json!({"type":"tool_call","data":data}));
            for verbose in [false, true] {
                app.verbose = verbose;
                assert_eq!(app.display_chat(), format!("⚙ {name}"));
            }
        }
        for name in [
            "bash",
            "web_search",
            "functions.exec",
            "web.run",
            "openclaw.gateway_exec",
        ] {
            assert!(
                tool_call_label(&json!({"name":name,"args":{"query":"visible"}}))
                    .contains("visible")
            );
        }
    }
}
