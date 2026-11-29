//! Private NDJSON transport for the macOS shell. No TCP listener, no credentials in output.
use serde_json::{Value, json};
use std::{
    io::{self, BufRead, Write},
    sync::mpsc,
    time::Duration,
};
use veyterm::{gateway, incoming, journal, shared::*};
fn snapshot(app: &App) -> Value {
    let messages: Vec<_> = app
        .snapshot
        .borrow()
        .iter()
        .cloned()
        .map(|mut record| {
            if record["type"] == "tool_call" {
                let label = tool_call_label(&record["data"]);
                record["data"]["displayText"] = json!(label);
            }
            record
        })
        .collect();
    let session = app.selected.and_then(|i| app.sessions.get(i));
    json!({"type":"state","authority":gateway::endpoint_authority(&app.endpoint),"verbose":app.verbose,"connection":app.connection,"notice":app.notice,"working":app.working,
 "sessions":app.sessions.iter().map(|s|json!({"key":s.key,"name":s.name,"model":s.model})).collect::<Vec<_>>(),
 "selected":session.map(|s|&s.key),"model":session.map(|s|&s.model),
 "thinking":session.map(|s|&s.thinking),"reasoning":session.map(|s|&s.reasoning),
 "context":session.map(|s|context_label(s,&app.models)),"quota":app.quota(session.map(|s|s.provider.as_str())),
 "text":app.chat,"live":app.live,"liveRunId":app.live_run,"input":app.input,"messages":messages,
 "models":app.models,"commands":app.catalog,
 "modelOptions":app.modal_options("model"),"thinkingOptions":app.modal_options("thinkingLevel"),
 "newMedia":app.incoming.iter().map(|f| &f.url).collect::<Vec<_>>(),
 "media":app.media.iter().enumerate().map(|(i,f)|json!({"id":i,"name":f.name,"source":f.url})).collect::<Vec<_>>()})
}
fn main() -> io::Result<()> {
    use clap::Parser as _;
    let cli = Cli::parse();
    let endpoint = if cli.endpoint.contains("://") {
        cli.endpoint
    } else {
        format!("wss://{}", cli.endpoint)
    };
    let (commands, command_rx) = mpsc::channel();
    let mut app = App::new(endpoint.clone(), commands);
    app.journal = cli
        .log
        .as_ref()
        .map(|p| journal::Journal::open(p, &endpoint, cli.session.as_deref()))
        .transpose()?;
    app.verbose = cli.verbose;
    app.startup_session = cli.session;
    app.tls_insecure = cli.tls_insecure;
    app.tls_pin = cli.tls_sha256.clone();
    let (tx, rx) = mpsc::channel();
    gateway::start(endpoint, cli.tls_sha256, cli.tls_insecure, tx, command_rx);
    let (itx, irx) = mpsc::channel();
    std::thread::spawn(move || {
        for line in io::stdin().lock().lines() {
            let Ok(line) = line else { break };
            if let Ok(v) = serde_json::from_str::<Value>(&line) {
                if itx.send(v).is_err() {
                    break;
                }
            }
        }
    });
    let (mtx, mrx) = mpsc::channel::<Value>();
    let cache = std::env::temp_dir().join(format!("veyterm-gui-{}", std::process::id()));
    std::fs::create_dir_all(&cache)?;
    use std::os::unix::fs::PermissionsExt;
    std::fs::set_permissions(&cache, std::fs::Permissions::from_mode(0o700))?;
    let mut out = io::BufWriter::new(io::stdout());
    let mut last = String::new();
    loop {
        for update in rx.try_iter() {
            app.update(update);
        }
        app.poll_background();
        loop {
            let v = match irx.try_recv() {
                Ok(v) => v,
                Err(mpsc::TryRecvError::Empty) => break,
                Err(_) => {
                    let _ = std::fs::remove_dir_all(&cache);
                    return Ok(());
                }
            };
            let text = v["text"].as_str().unwrap_or("");
            match v["action"].as_str().unwrap_or("") {
                "quit" => {
                    let _ = std::fs::remove_dir_all(&cache);
                    return Ok(());
                }
                "select" => {
                    app.incoming.clear();
                    app.search.clear();
                    if let Some(i) = app.sessions.iter().position(|s| s.key == text) {
                        app.selection.select(Some(i));
                        app.pick();
                    }
                }
                "new" => {
                    app.incoming.clear();
                    app.search.clear();
                    app.selection.select(Some(app.sessions.len()));
                    app.pick();
                }
                "refresh" => app.request(
                    "sessions.list",
                    json!({"limit":200,"includeDerivedTitles":true,"excludeSubagents":true}),
                ),
                "send" => {
                    if app.selected.is_some() && !text.trim().is_empty() {
                        app.input.clear();
                        app.send_chat(text.to_owned());
                    }
                }
                "cancel" => {
                    if let Some(i) = app.selected {
                        app.request("chat.abort", json!({"sessionKey":app.sessions[i].key}));
                    }
                }
                "clearInput" => {
                    app.input.clear();
                    app.cursor = 0;
                }
                "complete" => {
                    app.input = text.to_owned();
                    app.cursor = app.input.len();
                    app.completion = None;
                    app.complete(false);
                }
                "toggleVerbose" => {
                    app.verbose = !app.verbose;
                }
                "cycleReasoning" => app.cycle_reasoning(),
                "models" => {
                    if let Some(i) = app.selected {
                        app.request("models.list", json!({"sessionKey":app.sessions[i].key}));
                    }
                }
                "preview" => {
                    if let Some(file) = v["id"]
                        .as_u64()
                        .and_then(|i| app.media.get(i as usize))
                        .cloned()
                    {
                        let id = v["id"].clone();
                        let epoch = app.selected.map(|i| app.sessions[i].key.clone());
                        let dir = cache.join(format!("{}-{}", app.view_epoch, id));
                        std::fs::create_dir_all(&dir)?;
                        let tx = mtx.clone();
                        let endpoint = app.endpoint.clone();
                        let pin = app.tls_pin.clone();
                        let insecure = app.tls_insecure;
                        std::thread::spawn(move || {
                            let result =
                                incoming::save_in(&file, &endpoint, insecure, pin.as_deref(), &dir);
                            let value = match result {
                                Ok(path) => {
                                    json!({"type":"media","id":id,"session":epoch,"path":path,"name":file.name,"source":file.url})
                                }
                                Err(e) => {
                                    json!({"type":"mediaError","id":id,"session":epoch,"error":e})
                                }
                            };
                            let _ = tx.send(value);
                        });
                    }
                }
                _ => {}
            }
        }
        for value in mrx.try_iter() {
            writeln!(out, "{value}")?;
        }
        let state = snapshot(&app).to_string();
        app.incoming.clear();
        if state != last {
            writeln!(out, "{state}")?;
            last = state;
        }
        out.flush()?;
        std::thread::sleep(Duration::from_millis(70));
    }
}
#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn snapshot_keeps_markdown_as_data_not_html() {
        let (tx, _) = mpsc::channel();
        let mut app = App::new("wss://example.test".into(), tx);
        app.chat = "|a|b|\n|---|---|\n|1|2|\n<script>literal</script>".into();
        assert_eq!(snapshot(&app)["text"], app.chat);
        assert!(snapshot(&app).get("html").is_none());
    }
    #[test]
    fn avatar_flags_and_message_roles() {
        use clap::Parser;
        let cli = Cli::try_parse_from([
            "veyterm",
            "host:443",
            "--agent-avatar",
            "/tmp/agent.png",
            "--user-avatar=/tmp/user.png",
        ])
        .unwrap();
        assert_eq!(cli.agent_avatar.unwrap().to_str(), Some("/tmp/agent.png"));
        assert_eq!(cli.user_avatar.unwrap().to_str(), Some("/tmp/user.png"));
        let (tx, _) = mpsc::channel();
        let app = App::new("wss://host".into(), tx);
        app.log_message(&app.message_record("user", "assistant › is literal text, not a role"));
        app.log_message(&app.message_record("assistant", "Hello"));
        let state = snapshot(&app);
        assert_eq!(state["messages"][0]["data"]["role"], "user");
        assert_eq!(state["messages"][1]["data"]["role"], "assistant");
        assert_eq!(
            state["messages"][0]["data"]["text"],
            "assistant › is literal text, not a role"
        );
    }
    #[test]
    fn history_media_stays_with_its_message_including_media_only() {
        let (tx, _) = mpsc::channel();
        let app = App::new("wss://host".into(), tx);
        app.history_records(&json!({"messages":[
            {"role":"assistant","timestamp":1000,"content":[{"type":"image","url":"/first.png","fileName":"first.png"}]},
            {"role":"user","timestamp":2000,"content":"Next question"},
            {"role":"assistant","timestamp":3000,"content":[{"type":"text","text":"Second image"},{"type":"video","url":"/second.mp4","fileName":"second.mp4"}]}
        ]}));
        let s = snapshot(&app);
        assert_eq!(s["messages"].as_array().unwrap().len(), 3);
        assert_eq!(s["messages"][0]["data"]["media"], json!(["/first.png"]));
        assert_eq!(s["messages"][1]["data"]["media"], json!([]));
        assert_eq!(s["messages"][2]["data"]["media"], json!(["/second.mp4"]));
        assert_eq!(s["messages"][1]["data"]["text"], "Next question");
        assert_eq!(s["newMedia"], json!([]));
    }
    #[test]
    fn live_media_only_final_precedes_next_message() {
        let (tx, _) = mpsc::channel();
        let mut app = App::new("wss://host".into(), tx);
        app.update(gateway::Update::Sessions(
            json!({"sessions":[{"key":"s","displayName":"s"}]}),
        ));
        app.selected = Some(0);
        app.update(gateway::Update::Event(json!({"event":"chat","payload":{
            "sessionKey":"s","runId":"r","state":"final",
            "message":{"role":"assistant","content":[{"type":"image","url":"/live.png","fileName":"live.png"}]}
        }})));
        app.log_message(&app.message_record("user", "After image"));
        let s = snapshot(&app);
        assert_eq!(s["messages"][0]["data"]["media"], json!(["/live.png"]));
        assert_eq!(s["messages"][1]["data"]["text"], "After image");
        assert_eq!(s["media"][0]["source"], "/live.png");
        assert_eq!(s["newMedia"], json!(["/live.png"]));
    }
}

#[cfg(test)]
mod choice_tests {
    use super::*;
    #[test]
    fn gui_options_and_reasoning_cycle_match_shared_cli_logic() {
        let (tx, rx) = mpsc::channel();
        let mut app = App::new("wss://test".into(), tx);
        app.update(gateway::Update::Sessions(
            json!({"sessions":[{"key":"s","model":"p/m","reasoningLevel":"off"}]}),
        ));
        app.selected = Some(0);
        app.models = vec![json!({"provider":"p","id":"m","thinkingLevels":["low","high"]})];
        app.open_modal("thinkingLevel");
        assert_eq!(
            snapshot(&app)["thinkingOptions"],
            json!(app.modal.as_ref().unwrap().1)
        );
        assert_eq!(snapshot(&app)["modelOptions"], json!(["default", "p/m"]));
        for (before, after) in [("off", "on"), ("on", "stream"), ("stream", "off")] {
            app.sessions[0].reasoning = before.into();
            app.reasoning_pending = None;
            while rx.try_recv().is_ok() {}
            app.cycle_reasoning();
            let request = rx.try_recv().unwrap();
            assert_eq!(request.params["message"], format!("/reasoning {after}"));
            app.cycle_reasoning();
            assert!(rx.try_recv().is_err());
        }
    }
}

#[cfg(test)]
mod streaming_identity_tests {
    use super::*;
    #[test]
    fn final_reuses_the_stream_run_identity_without_duplicate_live_text() {
        let (tx, _) = mpsc::channel();
        let mut app = App::new("wss://test".into(), tx);
        app.update(gateway::Update::Sessions(json!({"sessions":[{"key":"s"}]})));
        app.selected = Some(0);
        for state in ["delta", "final"] {
            app.update(gateway::Update::Event(json!({"event":"chat","payload":{"sessionKey":"s","runId":"r","state":state,"message":{"role":"assistant","content":"Reply"}}})));
            let current = snapshot(&app);
            if state == "delta" {
                assert_eq!(current["liveRunId"], "r");
                assert_eq!(current["live"], "Reply");
            } else {
                assert_eq!(current["messages"][0]["data"]["runId"], "r");
                assert_eq!(current["live"], "");
                assert!(current["liveRunId"].is_null());
            }
        }
    }
}

#[cfg(test)]
mod hidden_reasoning_tests {
    use super::*;
    #[test]
    fn reasoning_does_not_create_temporary_or_history_bubbles() {
        let (tx, _) = mpsc::channel();
        let mut app = App::new("wss://test".into(), tx);
        app.update(gateway::Update::Sessions(json!({"sessions":[{"key":"s"}]})));
        app.selected = Some(0);
        for content in [
            json!([{"type":"thinking","thinking":"private"}]),
            json!("<thi"),
            json!("<think>private"),
            json!("<think>private</think>"),
        ] {
            app.update(gateway::Update::Event(json!({"event":"chat","payload":{
                "sessionKey":"s","runId":"r","state":"delta",
                "message":{"role":"assistant","content":content}}})));
            assert_eq!(snapshot(&app)["live"], "");
            assert_eq!(snapshot(&app)["messages"], json!([]));
        }
        app.history_records(&json!({"messages":[
            {"role":"assistant","isReasoning":true,"content":"private"},
            {"role":"assistant","channel":"analysis","content":"private"},
            {"role":"assistant","content":[{"type":"thinking","thinking":"private"}]},
            {"role":"assistant","content":"<think>private</think>Answer"}
        ]}));
        assert_eq!(snapshot(&app)["messages"].as_array().unwrap().len(), 1);
        assert_eq!(snapshot(&app)["messages"][0]["data"]["text"], "Answer");
        assert_eq!(
            message_text(&json!({"role":"user","content":"<think>example"})),
            "<think>example"
        );
        assert_eq!(
            message_text(&json!({"role":"assistant","content":"Example: <think>"})),
            "Example: <think>"
        );
    }
    #[test]
    fn reasoning_event_does_not_replace_visible_answer() {
        let (tx, _) = mpsc::channel();
        let mut app = App::new("wss://test".into(), tx);
        app.update(gateway::Update::Sessions(json!({"sessions":[{"key":"s"}]})));
        app.selected = Some(0);
        for (flag, text) in [(false, "Answer"), (true, "private")] {
            app.update(gateway::Update::Event(json!({"event":"chat","payload":{
                "sessionKey":"s","runId":"r","state":"delta","isReasoning":flag,
                "message":{"role":"assistant","content":text}}})));
            assert_eq!(snapshot(&app)["live"], "Answer");
        }
    }
}

#[cfg(test)]
mod wire_delta_tests {
    use super::*;
    #[test]
    fn projected_deltas_keep_bubble_until_final() {
        let (tx, _) = mpsc::channel();
        let mut app = App::new("wss://test".into(), tx);
        app.update(gateway::Update::Sessions(json!({"sessions":[{"key":"s"}]})));
        app.selected = Some(0);
        for (fields, expected) in [
            (
                json!({"message":{"role":"assistant","content":"З"},"deltaText":"З"}),
                "З",
            ),
            (json!({"deltaText":"ловила"}), "Зловила"),
            (json!({}), "Зловила"),
            (json!({"deltaText":" 🙂"}), "Зловила 🙂"),
            (
                json!({"deltaText":"Зловила 🙂!","replace":true}),
                "Зловила 🙂!",
            ),
        ] {
            let mut p = json!({"sessionKey":"s","runId":"r","state":"delta"});
            p.as_object_mut()
                .unwrap()
                .extend(fields.as_object().unwrap().clone());
            app.update(gateway::Update::Event(json!({"event":"chat","payload":p})));
            assert_eq!(snapshot(&app)["live"], expected);
            assert_eq!(snapshot(&app)["liveRunId"], "r");
        }
        app.update(gateway::Update::Event(json!({"event":"chat","payload":{
            "sessionKey":"s","runId":"r","state":"final","message":{"role":"assistant","content":"Зловила 🙂!"}}})));
        assert_eq!(snapshot(&app)["messages"][0]["data"]["text"], "Зловила 🙂!");
        assert_eq!(snapshot(&app)["live"], "");
    }
    #[test]
    fn split_reasoning_wrapper_is_filtered_after_accumulation() {
        let (tx, _) = mpsc::channel();
        let mut app = App::new("wss://test".into(), tx);
        app.update(gateway::Update::Sessions(json!({"sessions":[{"key":"s"}]})));
        app.selected = Some(0);
        for (delta, expected) in [
            ("<thi", ""),
            ("nk>hidden", ""),
            ("</think>Answer", "Answer"),
        ] {
            app.update(gateway::Update::Event(json!({"event":"chat","payload":{
                "sessionKey":"s","runId":"r","state":"delta","deltaText":delta}})));
            assert_eq!(snapshot(&app)["live"], expected);
        }
    }
}

#[cfg(test)]
mod tool_projection_tests {
    use super::*;
    #[test]
    fn projects_mcp_method_without_parameters_and_preserves_arrival_flag() {
        let (tx, _) = mpsc::channel();
        let app = App::new("test".into(), tx);
        app.snapshot
            .borrow_mut()
            .push(json!({"type":"tool_call","data":{
                "name":"mcp__tb_primary__read","args":{"path":"private"},"autoExpand":true
            }}));
        let state = snapshot(&app);
        assert_eq!(
            state["messages"][0]["data"]["displayText"],
            "mcp__tb_primary__read"
        );
        assert_eq!(state["messages"][0]["data"]["autoExpand"], true);
    }
}
