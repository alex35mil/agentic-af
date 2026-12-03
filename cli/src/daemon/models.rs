//! The models a session not running yet can use, for the apps' model selector (`models.list`): listed by pi's SDK in
//! the workspace's launch, as its sessions would run (`pi::models`), under the trust the user decided. A live session's
//! list is its pi's (`session.models` on the session).

use std::path::Path;

use super::Daemon;
use crate::{
    launch::{self, LaunchMode, oneoff},
    pi::models::{self, ListError, ModelList},
};

/// Why `models.list` has no list.
#[derive(Debug, thiserror::Error)]
pub enum ModelsError {
    #[error(transparent)]
    Route(#[from] super::RouteError),
    #[error(transparent)]
    List(#[from] ListError),
}

impl Daemon {
    /// The models for a session that isn't live: a failed first run's project, in its workspace when its worker exists
    /// (else the project's), with its saved choice as what it starts with when it has one.
    pub async fn session_models(&self, key: crate::session::SessionKey) -> Result<ModelList, ModelsError> {
        let record = self.records.get(key).ok_or(super::RouteError::Unknown { key })?;
        let workspace = record.workspace().unwrap_or_else(|| record.project.clone());
        Ok(self.list_models(&workspace, record.mode).await?)
    }

    /// The models for a new session's target, checked as a draft's is.
    pub async fn target_models(
        &self,
        target: super::DraftTargetRequest,
        caller: super::Caller,
    ) -> Result<ModelList, ModelsError> {
        let (workspace, mode) = self.models_workspace(target, caller)?;
        Ok(self.list_models(&workspace, mode).await?)
    }

    /// The models a session in `workspace` in `mode` can use, and what it starts with.
    pub async fn list_models(&self, workspace: &Path, mode: LaunchMode) -> Result<ModelList, ListError> {
        let failed = |e: launch::LaunchError| ListError::Failed { message: e.to_string() };
        let config = self.config();
        match mode {
            LaunchMode::Sandbox => launch::check_workspace_links(workspace).map_err(failed)?,
            LaunchMode::Host => {}
        }
        let workspace = launch::resolve_workspace(workspace).map_err(failed)?;
        let state = self.trust_state(&workspace).map_err(failed)?;
        let launch_config = launch::resolve_config(&config, &workspace, &state.filter()).map_err(failed)?;
        let prepared = launch::prepare(
            &config,
            &self.integrations,
            &launch_config,
            &self.base_env,
            &workspace.path,
            mode,
        )
        .await
        .map_err(failed)?;
        let run = oneoff::Launch::new(&config, prepared, &launch_config.levels);
        let pi_program = config.pi.command.first().map(String::as_str).unwrap_or("pi");
        let key = models::Key {
            package: crate::pi::providers::package(pi_program, run.env())?,
            checkout: workspace.checkout.clone(),
            mode,
            project_trusted: state.pi_trusts(),
            env: models::env_digest(run.env()),
        };
        let agent_dir = launch::sandbox::agent_dir(
            run.env()
                .get("PI_CODING_AGENT_DIR")
                .filter(|v| !v.is_empty())
                .map(String::as_str),
            &config.paths.home,
            &workspace.path,
        );
        let watched = models::watched(&agent_dir, &workspace.checkout);
        if let Some(list) = self.models.get(&key, &watched) {
            return Ok(list);
        }
        let started = std::time::Instant::now();
        let list = models::list(&run, &self.agent_tokens, pi_program, &key).await;
        match &list {
            Ok(list) => {
                crate::log!(
                    "models in {}: {} in {}ms",
                    workspace.path.display(),
                    list.models.len(),
                    started.elapsed().as_millis()
                );
                self.models.put(key, &watched, list);
            }
            Err(e) => crate::log!("models in {} failed: {e}", workspace.path.display()),
        }
        list
    }
}
