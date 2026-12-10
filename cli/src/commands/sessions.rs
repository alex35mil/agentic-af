//! `piton ls`, `piton stop`: live pis; `piton start`: a session through the creation route.

use std::{path::PathBuf, process::ExitCode};

use super::control::{control, report};
use crate::{
    config::DaemonConfig,
    daemon::{ControlRequest, ControlResponse, DraftTargetRequest, SessionCreate},
    launch::LaunchMode,
    session::{LiveInfo, NewCheckout},
};

pub async fn ls(config: &DaemonConfig, json: bool) -> ExitCode {
    match control(&config.socket, ControlRequest::List).await {
        Ok(ControlResponse::Sessions { sessions }) => {
            print_sessions(&sessions, json);
            ExitCode::SUCCESS
        }
        other => report(other),
    }
}

/// What `piton start` asks for.
pub struct Start {
    pub host: bool,
    pub new_worker: bool,
    pub title: Option<String>,
    pub prompt: String,
    /// Save the prompt as a draft instead of starting the session.
    pub draft: bool,
}

pub async fn start(config: &DaemonConfig, workspace: Option<PathBuf>, start: Start) -> ExitCode {
    let Start {
        host,
        new_worker,
        title,
        prompt,
        draft,
    } = start;
    let workspace = match workspace.map_or_else(std::env::current_dir, Ok) {
        Ok(dir) => dir,
        Err(e) => {
            eprintln!("piton: {e}");
            return ExitCode::from(2);
        }
    };
    let mode = if host { LaunchMode::Host } else { LaunchMode::Sandbox };
    // The workspace names its project and checkout: a worker's path is that worker.
    let checkout = match new_worker {
        true => NewCheckout::NewWorker,
        false => NewCheckout::Source,
    };
    let target = || DraftTargetRequest::NewSession {
        project: workspace.clone(),
        checkout: checkout.clone(),
        mode: Some(mode),
        item: None,
        choice: Default::default(),
    };
    if draft {
        return match control(
            &config.socket,
            ControlRequest::Draft {
                target: target(),
                text: prompt,
            },
        )
        .await
        {
            Ok(ControlResponse::Drafted { draft }) => {
                println!("drafted {}", draft.key.as_str());
                ExitCode::SUCCESS
            }
            other => report(other),
        };
    }
    let request = || {
        ControlRequest::Create(SessionCreate::Direct {
            target: Box::new(target()),
            text: prompt.clone(),
            title: title.clone(),
        })
    };
    let mut response = control(&config.socket, request()).await;
    // Not decided yet: ask here when there's a terminal, then start again (asking again when the grants changed while
    // asked); otherwise say how to answer.
    while let Ok(ControlResponse::TrustNeeded { needed }) = &response {
        let Some(answer) = super::trust::ask(needed) else {
            eprintln!("piton: {needed}");
            return ExitCode::from(1);
        };
        if let Err(code) = super::trust::answer(config, needed, &answer).await {
            return code;
        }
        response = control(&config.socket, request()).await;
    }
    match response {
        Ok(ControlResponse::Created { session }) => {
            println!(
                "started {} in {} ({:?})",
                session.key,
                session.workspace.as_deref().unwrap_or(&session.project).display(),
                session.mode
            );
            ExitCode::SUCCESS
        }
        Ok(ControlResponse::TrustNeeded { needed }) => {
            eprintln!("piton: {needed}");
            ExitCode::from(1)
        }
        other => report(other),
    }
}

pub async fn stop(config: &DaemonConfig, session: String) -> ExitCode {
    match control(&config.socket, ControlRequest::Stop { session }).await {
        Ok(ControlResponse::Stopped { forced }) => {
            if forced {
                eprintln!("piton: pi didn't exit in time and was force-stopped");
            }
            ExitCode::SUCCESS
        }
        other => report(other),
    }
}

fn print_sessions(sessions: &[LiveInfo], json: bool) {
    if json {
        println!("{}", serde_json::to_string_pretty(sessions).unwrap_or_default());
        return;
    }
    for s in sessions {
        println!(
            "{:>4}  {:<11} {:<8} clients={}  {}  {}",
            s.key,
            format!("{:?}", s.status).to_lowercase(),
            format!("{:?}", s.mode).to_lowercase(),
            s.clients,
            s.workspace.display(),
            s.id.as_deref().unwrap_or("-"),
        );
    }
}
