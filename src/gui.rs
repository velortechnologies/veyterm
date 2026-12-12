//! Common state adapter for native Apple clients. No TCP listener, no credentials in output.
use crate::{gateway, incoming, journal, shared::*};
use serde_json::{Value, json};
use std::{io, sync::mpsc, time::Duration};
pub fn snapshot(app: &App) -> Value {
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
pub fn run(
    cli: Cli,
    token: String,
    irx: mpsc::Receiver<Value>,
    mut emit: impl FnMut(&str) -> io::Result<()>,
) -> io::Result<()> {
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
    gateway::start_authenticated(
        endpoint,
        cli.tls_sha256,
        cli.tls_insecure,
        tx,
        command_rx,
        token.clone(),
    );
    let (mtx, mrx) = mpsc::channel::<Value>();
    let cache = std::env::temp_dir().join(format!(
        "veyterm-gui-{}-{}",
        std::process::id(),
        std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap_or_default()
            .as_nanos()
    ));
    std::fs::create_dir_all(&cache)?;
    use std::os::unix::fs::PermissionsExt;
    std::fs::set_permissions(&cache, std::fs::Permissions::from_mode(0o700))?;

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
                "preview" | "inline" => {
                    let automatic = v["action"] == "inline";
                    if let Some(file) = v["id"]
                        .as_u64()
                        .and_then(|i| app.media.get(i as usize))
                        .filter(|f| !automatic || text == f.url)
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
                        let token = token.clone();
                        std::thread::spawn(move || {
                            let result = incoming::save_authenticated(
                                &file,
                                &endpoint,
                                insecure,
                                pin.as_deref(),
                                &dir,
                                Some(&token),
                                automatic,
                            );
                            let value = match result {
                                Ok(path) => {
                                    json!({"type":"media","id":id,"session":epoch,"path":path,"name":file.name,"source":file.url})
                                }
                                Err(e) => {
                                    json!({"type":"mediaError","id":id,"session":epoch,"source":file.url,"error":e})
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
            emit(&value.to_string())?;
        }
        let state = snapshot(&app).to_string();
        app.incoming.clear();
        if state != last {
            emit(&state)?;
            last = state;
        }

        std::thread::sleep(Duration::from_millis(70));
    }
}
