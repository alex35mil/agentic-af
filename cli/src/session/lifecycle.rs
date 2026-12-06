//! A Piton session's state: where it runs ([`Placement`]) decides which states it can have, and its [`Lifecycle`] is
//! changed only by [`Placement::next`]. See "Sessions" in docs/design.md.
//!
//! A session starts as a draft, runs its creation steps (`creating`), is `live` while its pi runs, and is `stopped`
//! once pi ends, from where it resumes through the same steps (only `launch`). A step that fails or times out leaves it
//! `failed` at that step, keeping the prompt, until it's retried or discarded. A session in the project's source
//! checkout lives there for good; a worker's session waits for its new worker (`pending`), runs in it (`active`), and is
//! `archived` when the worker is deleted, keeping only pi's file.

use std::path::PathBuf;

use serde::{Deserialize, Serialize};

use crate::pi::models::ModelChoice;

/// One run of the creation steps, with the pi file it runs on: a first run (pi may have saved one before it failed),
/// or a resume of a stopped session's file.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "kind", rename_all = "snake_case")]
pub enum Run {
    First {
        #[serde(default, skip_serializing_if = "Option::is_none")]
        file: Option<PathBuf>,
        /// The model and thinking level its launch passes to pi: the draft's, changed while the run is failed.
        #[serde(default, skip_serializing_if = "ModelChoice::is_empty")]
        choice: ModelChoice,
    },
    Resume {
        file: PathBuf,
    },
}

impl Run {
    /// pi's file this run has: a resume's, or what a first run's pi saved.
    pub fn file(&self) -> Option<&PathBuf> {
        match self {
            Run::First { file, .. } => file.as_ref(),
            Run::Resume { file } => Some(file),
        }
    }

    /// A first run with `choice` and no file yet.
    pub fn first(choice: ModelChoice) -> Run {
        Run::First { file: None, choice }
    }

    /// The same run on `file`, which pi named.
    fn on(&self, file: PathBuf) -> Run {
        match self {
            Run::First { choice, .. } => Run::First {
                file: Some(file),
                choice: choice.clone(),
            },
            Run::Resume { .. } => Run::Resume { file },
        }
    }
}

/// A creation step, in the order a first run takes them.
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Step {
    Title,
    /// A new worker is created for the session.
    Worker,
    Launch,
    Prompt,
}

impl Step {
    pub fn name(self) -> &'static str {
        match self {
            Step::Title => "title",
            Step::Worker => "worker",
            Step::Launch => "launch",
            Step::Prompt => "prompt",
        }
    }

    fn after(self) -> Option<Step> {
        match self {
            Step::Title => Some(Step::Worker),
            Step::Worker => Some(Step::Launch),
            Step::Launch => Some(Step::Prompt),
            Step::Prompt => None,
        }
    }
}

/// Why a step failed, with what a client needs to explain it or answer it before a retry.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize, thiserror::Error)]
#[serde(tag = "kind", rename_all = "snake_case")]
pub enum StepError {
    /// The title couldn't be made: pi failed, answered nothing, or its model couldn't be found.
    #[error("{message}")]
    Title { message: String },
    /// The new worker was refused: a `protected_files_update` refusal carries the files and the commit a retry
    /// approves.
    #[error("{refusal}")]
    Worker { refusal: crate::project::WorkerRefusal },
    /// The repository needs the user's trust first: decide (`trust.decide`), then retry.
    #[error("{needed}")]
    TrustNeeded { needed: crate::trust::TrustNeeded },
    #[error("{message}")]
    Launch { message: String },
    /// pi refused the prompt, or ended before answering it.
    #[error("{message}")]
    Prompt { message: String },
    #[error("the {} step didn't finish within {}s", step.name(), after_secs)]
    TimedOut { step: Step, after_secs: u64 },
    /// The daemon stopped while the step ran.
    #[error("the daemon restarted during the {} step", step.name())]
    Interrupted { step: Step },
    /// Another live session's pi has the session's file open (pi switched to it there).
    #[error("session {session} has this conversation open")]
    FileInUse { session: u64 },
}

/// A session's state where its checkout exists.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(tag = "state", rename_all = "snake_case")]
pub enum Lifecycle {
    /// A run of the steps: a first run starts here when the session is created (from a submitted draft).
    Creating {
        run: Run,
        step: Step,
    },
    /// pi runs on `file`; saved, so a restart resumes it.
    Live {
        file: PathBuf,
    },
    Failed {
        run: Run,
        step: Step,
        error: StepError,
    },
    /// pi ended and its file is there: resumes any time.
    Stopped {
        file: PathBuf,
    },
}

/// A worker session's state before its new worker exists: only a first run's states up to the worker step.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(tag = "state", rename_all = "snake_case")]
pub enum PendingWorkerStatus {
    /// At `Title` or `Worker`.
    Creating {
        step: Step,
    },
    Failed {
        step: Step,
        error: StepError,
    },
}

/// A worker session.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(tag = "worker", rename_all = "snake_case")]
pub enum WorkerPlacement {
    /// "New worker" was chosen and the worker isn't created yet. `choice` is its first run's, once the worker exists.
    Pending {
        status: PendingWorkerStatus,
        #[serde(default, skip_serializing_if = "ModelChoice::is_empty")]
        choice: ModelChoice,
    },
    /// The worker `<repo>.workers/<name>` exists.
    Active { name: String, lifecycle: Lifecycle },
    /// The worker was deleted; pi's file is kept. Not resumable (#493 may restore it).
    Archived { name: String, file: PathBuf },
}

/// Where a session runs, and so which states it can have.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(tag = "kind", rename_all = "snake_case")]
pub enum Placement {
    /// The project's source checkout: never deleted, so its sessions are never archived.
    Source {
        lifecycle: Lifecycle,
    },
    Worker {
        worker: WorkerPlacement,
    },
}

/// What happens to a session.
#[derive(Debug, Clone, PartialEq)]
pub enum Event {
    /// The step running finished; `next` is the next one this run needs.
    StepDone {
        next: Option<Step>,
    },
    /// The launch step's pi is running on `file` (pi names it at start); the run goes on with `next`, or is live.
    Launched {
        file: PathBuf,
        next: Option<Step>,
    },
    /// The worker step created the worker `name`; the run goes on at `next`.
    WorkerCreated {
        name: String,
        next: Step,
    },
    StepFailed(StepError),
    /// `live`: the session's pi is running, so a failed prompt is sent again to it; otherwise pi launches first.
    Retry {
        live: bool,
    },
    Resume,
    /// The live pi switched to `file` (`new_session`, `switch_session`, `fork`, `clone` inside it).
    FileChanged {
        file: PathBuf,
    },
    /// pi ended: requested, exited, or crashed. A daemon shutdown isn't one: the state stays for the next start.
    PiEnded,
    /// pi ended for a restart (new credentials): a live session resumes on its file at once, so a client reconnecting
    /// meanwhile finds it starting, never stopped.
    PiRestarting,
    /// pi exited by itself just before the daemon shut down (macOS signals every process at a restart or logout): it
    /// ended with the daemon, so the session is live again and resumes at the next start.
    EndedWithDaemon,
    Discard,
    /// The worker is gone (deleted through Piton, or found missing).
    CheckoutDeleted,
    /// A new model and thinking level for a failed first run: its retry launches with them.
    Choose(ModelChoice),
}

/// What a transition comes to: a new placement, or the session's removal.
#[derive(Debug, Clone, PartialEq)]
pub enum Next {
    State(Placement),
    Removed,
}

/// An event the session's state doesn't take.
#[derive(Debug, Clone, PartialEq, Eq, thiserror::Error)]
#[error("a {state} session can't {event}")]
pub struct TransitionError {
    pub state: &'static str,
    pub event: &'static str,
}

fn refusal(state: &'static str, event: &Event) -> TransitionError {
    TransitionError {
        state,
        event: match event {
            Event::StepDone { .. } => "finish a step",
            Event::Launched { .. } => "launch",
            Event::WorkerCreated { .. } => "create its worker",
            Event::StepFailed(_) => "fail a step",
            Event::Retry { .. } => "be retried",
            Event::Resume => "be resumed",
            Event::FileChanged { .. } => "change its file",
            Event::PiEnded => "end its pi",
            Event::PiRestarting => "restart its pi",
            Event::EndedWithDaemon => "end with the daemon",
            Event::Discard => "be discarded",
            Event::CheckoutDeleted => "lose its checkout",
            Event::Choose(_) => "change its model",
        },
    }
}

/// What a lifecycle transition comes to.
enum Moved {
    To(Lifecycle),
    Removed,
}

impl Lifecycle {
    pub fn name(&self) -> &'static str {
        match self {
            Lifecycle::Creating { .. } => "creating",
            Lifecycle::Live { .. } => "live",
            Lifecycle::Failed { .. } => "failed",
            Lifecycle::Stopped { .. } => "stopped",
        }
    }

    /// pi's file this state has.
    pub fn file(&self) -> Option<&PathBuf> {
        match self {
            Lifecycle::Creating { run, .. } | Lifecycle::Failed { run, .. } => run.file(),
            Lifecycle::Live { file } | Lifecycle::Stopped { file } => Some(file),
        }
    }

    /// The state after `event`, where the checkout exists. `CheckoutDeleted` and `WorkerCreated` are the placement's.
    fn next(&self, event: Event) -> Result<Moved, TransitionError> {
        let refuse = |event: &Event| refusal(self.name(), event);
        match (self, event) {
            (Lifecycle::Creating { run, step }, Event::StepDone { next: Some(next) }) if *step != Step::Launch => {
                Ok(Moved::To(Lifecycle::Creating {
                    run: run.clone(),
                    step: next,
                }))
            }
            // The prompt was the last step: pi runs on the file the launch reported.
            (
                Lifecycle::Creating {
                    run: Run::First { file: Some(file), .. },
                    step: Step::Prompt,
                },
                Event::StepDone { next: None },
            ) => Ok(Moved::To(Lifecycle::Live { file: file.clone() })),
            (
                Lifecycle::Creating {
                    run,
                    step: Step::Launch,
                },
                Event::Launched { file, next },
            ) => match next {
                Some(step) => Ok(Moved::To(Lifecycle::Creating {
                    run: run.on(file),
                    step,
                })),
                None => Ok(Moved::To(Lifecycle::Live { file })),
            },
            (Lifecycle::Creating { run, step }, Event::StepFailed(error)) => Ok(Moved::To(Lifecycle::Failed {
                run: run.clone(),
                step: *step,
                error,
            })),
            (Lifecycle::Failed { run, step, .. }, Event::Retry { live }) => {
                let step = match (step, live) {
                    (Step::Prompt, false) => Step::Launch,
                    (Step::Prompt, true) | (Step::Title | Step::Worker | Step::Launch, true | false) => *step,
                };
                Ok(Moved::To(Lifecycle::Creating { run: run.clone(), step }))
            }
            // A first run pi saved stops on its file instead: the conversation is there to resume.
            (
                Lifecycle::Failed {
                    run: Run::First { file, .. },
                    ..
                },
                Event::Discard,
            ) => match file {
                Some(file) => Ok(Moved::To(Lifecycle::Stopped { file: file.clone() })),
                None => Ok(Moved::Removed),
            },
            // A failed resume goes back to where it came from: the session is still there to resume.
            (
                Lifecycle::Failed {
                    run: Run::Resume { file },
                    ..
                },
                Event::Discard,
            ) => Ok(Moved::To(Lifecycle::Stopped { file: file.clone() })),
            (Lifecycle::Stopped { file }, Event::Resume) => Ok(Moved::To(Lifecycle::Creating {
                run: Run::Resume { file: file.clone() },
                step: Step::Launch,
            })),
            (Lifecycle::Live { .. }, Event::FileChanged { file }) => Ok(Moved::To(Lifecycle::Live { file })),
            (Lifecycle::Creating { run, step }, Event::FileChanged { file }) => Ok(Moved::To(Lifecycle::Creating {
                run: run.on(file),
                step: *step,
            })),
            // A failed first run's retry launches with the new choice.
            (
                Lifecycle::Failed {
                    run: Run::First { file, .. },
                    step,
                    error,
                },
                Event::Choose(choice),
            ) => Ok(Moved::To(Lifecycle::Failed {
                run: Run::First {
                    file: file.clone(),
                    choice,
                },
                step: *step,
                error: error.clone(),
            })),
            (Lifecycle::Live { file }, Event::PiEnded) => Ok(Moved::To(Lifecycle::Stopped { file: file.clone() })),
            (Lifecycle::Stopped { file }, Event::EndedWithDaemon) => {
                Ok(Moved::To(Lifecycle::Live { file: file.clone() }))
            }
            (Lifecycle::Live { file }, Event::PiRestarting) => Ok(Moved::To(Lifecycle::Creating {
                run: Run::Resume { file: file.clone() },
                step: Step::Launch,
            })),
            // pi ended before the run finished (it crashed at once, or was stopped): the run fails at its launch, keeping
            // the prompt, so a retry starts pi again.
            (Lifecycle::Creating { run, .. }, Event::PiEnded) => Ok(Moved::To(Lifecycle::Failed {
                run: run.clone(),
                step: Step::Launch,
                error: StepError::Launch {
                    message: "pi ended before the session was ready".into(),
                },
            })),
            (
                _,
                event @ (Event::StepDone { .. }
                | Event::Launched { .. }
                | Event::WorkerCreated { .. }
                | Event::StepFailed(_)
                | Event::Retry { .. }
                | Event::Resume
                | Event::FileChanged { .. }
                | Event::PiEnded
                | Event::PiRestarting
                | Event::EndedWithDaemon
                | Event::Discard
                | Event::CheckoutDeleted
                | Event::Choose(_)),
            ) => Err(refuse(&event)),
        }
    }

    /// The state a saved session is in when the daemon starts: nothing runs yet, so a session that was live (its pi
    /// ended with the daemon) resumes, and a step that was running was interrupted.
    fn at_start(self) -> Lifecycle {
        match self {
            Lifecycle::Live { file } => Lifecycle::Creating {
                run: Run::Resume { file },
                step: Step::Launch,
            },
            Lifecycle::Creating { run, step } => Lifecycle::Failed {
                run,
                step,
                error: StepError::Interrupted { step },
            },
            other @ (Lifecycle::Failed { .. } | Lifecycle::Stopped { .. }) => other,
        }
    }

    /// The state when its worker is gone: a conversation is archived, a session without one is removed.
    fn without_checkout(&self) -> Option<PathBuf> {
        match self {
            Lifecycle::Creating { run, .. } | Lifecycle::Failed { run, .. } => run.file().cloned(),
            Lifecycle::Live { file } | Lifecycle::Stopped { file } => Some(file.clone()),
        }
    }
}

impl PendingWorkerStatus {
    pub fn name(&self) -> &'static str {
        match self {
            PendingWorkerStatus::Creating { .. } => "creating",
            PendingWorkerStatus::Failed { .. } => "failed",
        }
    }

    /// The state after `event`, for a pending worker whose first run will have `choice`.
    fn next(&self, choice: &ModelChoice, event: Event) -> Result<Next, TransitionError> {
        let pending = |status, choice: ModelChoice| {
            Ok(Next::State(Placement::Worker {
                worker: WorkerPlacement::Pending { status, choice },
            }))
        };
        match (self, event) {
            (
                PendingWorkerStatus::Creating { step: Step::Title },
                Event::StepDone {
                    next: Some(Step::Worker),
                },
            ) => pending(PendingWorkerStatus::Creating { step: Step::Worker }, choice.clone()),
            (PendingWorkerStatus::Creating { step: Step::Worker }, Event::WorkerCreated { name, next }) => {
                Ok(Next::State(Placement::Worker {
                    worker: WorkerPlacement::Active {
                        name,
                        lifecycle: Lifecycle::Creating {
                            run: Run::first(choice.clone()),
                            step: next,
                        },
                    },
                }))
            }
            (PendingWorkerStatus::Creating { step }, Event::StepFailed(error)) => {
                pending(PendingWorkerStatus::Failed { step: *step, error }, choice.clone())
            }
            (PendingWorkerStatus::Failed { step, .. }, Event::Retry { .. }) => {
                pending(PendingWorkerStatus::Creating { step: *step }, choice.clone())
            }
            (PendingWorkerStatus::Failed { .. }, Event::Discard) => Ok(Next::Removed),
            // Nothing has launched yet: the choice waits for the worker.
            (status @ PendingWorkerStatus::Failed { .. }, Event::Choose(new)) => pending(status.clone(), new),
            (
                status,
                event @ (Event::StepDone { .. }
                | Event::Launched { .. }
                | Event::WorkerCreated { .. }
                | Event::StepFailed(_)
                | Event::Retry { .. }
                | Event::Resume
                | Event::FileChanged { .. }
                | Event::PiEnded
                | Event::PiRestarting
                | Event::EndedWithDaemon
                | Event::Discard
                | Event::CheckoutDeleted
                | Event::Choose(_)),
            ) => Err(refusal(status.name(), &event)),
        }
    }
}

impl Placement {
    /// The state's name, for refusals and logs.
    pub fn name(&self) -> &'static str {
        match self {
            Placement::Source { lifecycle }
            | Placement::Worker {
                worker: WorkerPlacement::Active { lifecycle, .. },
            } => lifecycle.name(),
            Placement::Worker {
                worker: WorkerPlacement::Pending { status, .. },
            } => status.name(),
            Placement::Worker {
                worker: WorkerPlacement::Archived { .. },
            } => "archived",
        }
    }

    /// The model and thinking level a first run launches with; `None` once it launched, or for a resume.
    pub fn choice(&self) -> Option<&ModelChoice> {
        match self {
            Placement::Worker {
                worker: WorkerPlacement::Pending { choice, .. },
            } => Some(choice),
            Placement::Source { .. } | Placement::Worker { .. } => match self.lifecycle()? {
                Lifecycle::Creating {
                    run: Run::First { choice, .. },
                    ..
                }
                | Lifecycle::Failed {
                    run: Run::First { choice, .. },
                    ..
                } => Some(choice),
                Lifecycle::Creating {
                    run: Run::Resume { .. },
                    ..
                }
                | Lifecycle::Failed {
                    run: Run::Resume { .. },
                    ..
                }
                | Lifecycle::Live { .. }
                | Lifecycle::Stopped { .. } => None,
            },
        }
    }

    /// The lifecycle where the checkout exists; `None` while a worker is pending and once it's archived.
    pub fn lifecycle(&self) -> Option<&Lifecycle> {
        match self {
            Placement::Source { lifecycle }
            | Placement::Worker {
                worker: WorkerPlacement::Active { lifecycle, .. },
            } => Some(lifecycle),
            Placement::Worker {
                worker: WorkerPlacement::Pending { .. } | WorkerPlacement::Archived { .. },
            } => None,
        }
    }

    /// pi's file this session has, in any state.
    pub fn file(&self) -> Option<&PathBuf> {
        match self {
            Placement::Worker {
                worker: WorkerPlacement::Archived { file, .. },
            } => Some(file),
            Placement::Source { .. } | Placement::Worker { .. } => self.lifecycle().and_then(Lifecycle::file),
        }
    }

    /// The worker's name, once it exists or existed.
    pub fn worker_name(&self) -> Option<&str> {
        match self {
            Placement::Worker {
                worker: WorkerPlacement::Active { name, .. } | WorkerPlacement::Archived { name, .. },
            } => Some(name),
            Placement::Source { .. }
            | Placement::Worker {
                worker: WorkerPlacement::Pending { .. },
            } => None,
        }
    }

    /// The state after `event`.
    pub fn next(&self, event: Event) -> Result<Next, TransitionError> {
        let moved = |moved: Moved, wrap: &dyn Fn(Lifecycle) -> Placement| match moved {
            Moved::To(lifecycle) => Next::State(wrap(lifecycle)),
            Moved::Removed => Next::Removed,
        };
        match (self, event) {
            (Placement::Source { .. }, event @ Event::CheckoutDeleted) => Err(refusal(self.name(), &event)),
            (Placement::Source { lifecycle }, event) => Ok(moved(lifecycle.next(event)?, &|lifecycle| {
                Placement::Source { lifecycle }
            })),
            (
                Placement::Worker {
                    worker: WorkerPlacement::Pending { status, choice },
                },
                // Nothing of a pending session is in any worker yet.
                event,
            ) => status.next(choice, event),
            (
                Placement::Worker {
                    worker: WorkerPlacement::Active { lifecycle, .. },
                },
                Event::CheckoutDeleted,
            ) => Ok(match lifecycle.without_checkout() {
                Some(file) => Next::State(Placement::Worker {
                    worker: WorkerPlacement::Archived {
                        name: self.worker_name().unwrap_or_default().to_string(),
                        file,
                    },
                }),
                None => Next::Removed,
            }),
            (
                Placement::Worker {
                    worker: WorkerPlacement::Active { name, lifecycle },
                },
                event,
            ) => Ok(moved(lifecycle.next(event)?, &|lifecycle| Placement::Worker {
                worker: WorkerPlacement::Active {
                    name: name.clone(),
                    lifecycle,
                },
            })),
            (
                Placement::Worker {
                    worker: WorkerPlacement::Archived { .. },
                },
                event,
            ) => Err(refusal("archived", &event)),
        }
    }

    /// The state a saved session is in when the daemon starts (see [`Lifecycle`]'s rule; a pending session that was
    /// creating is interrupted the same way).
    pub fn at_start(self) -> Placement {
        match self {
            Placement::Source { lifecycle } => Placement::Source {
                lifecycle: lifecycle.at_start(),
            },
            Placement::Worker {
                worker: WorkerPlacement::Active { name, lifecycle },
            } => Placement::Worker {
                worker: WorkerPlacement::Active {
                    name,
                    lifecycle: lifecycle.at_start(),
                },
            },
            Placement::Worker {
                worker:
                    WorkerPlacement::Pending {
                        status: PendingWorkerStatus::Creating { step },
                        choice,
                    },
            } => Placement::Worker {
                worker: WorkerPlacement::Pending {
                    status: PendingWorkerStatus::Failed {
                        step,
                        error: StepError::Interrupted { step },
                    },
                    choice,
                },
            },
            other @ Placement::Worker {
                worker:
                    WorkerPlacement::Pending {
                        status: PendingWorkerStatus::Failed { .. },
                        ..
                    }
                    | WorkerPlacement::Archived { .. },
            } => other,
        }
    }

    /// Whether the session's prompt box takes a draft: while pi runs, and while a first run waits to be retried with its
    /// kept prompt. Not while its steps run, once it stopped, or archived.
    pub fn takes_draft(&self) -> bool {
        match self {
            Placement::Worker {
                worker: WorkerPlacement::Pending { status, .. },
            } => match status {
                PendingWorkerStatus::Failed { .. } => true,
                PendingWorkerStatus::Creating { .. } => false,
            },
            Placement::Worker {
                worker: WorkerPlacement::Archived { .. },
            } => false,
            Placement::Source { lifecycle }
            | Placement::Worker {
                worker: WorkerPlacement::Active { lifecycle, .. },
            } => match lifecycle {
                Lifecycle::Live { .. }
                | Lifecycle::Failed {
                    run: Run::First { .. }, ..
                } => true,
                Lifecycle::Creating { .. }
                | Lifecycle::Stopped { .. }
                | Lifecycle::Failed {
                    run: Run::Resume { .. },
                    ..
                } => false,
            },
        }
    }

    /// A new session's first state, at its first step: in `checkout`, or waiting for its new worker, to launch with
    /// `choice`.
    pub fn created(checkout: &super::draft::NewCheckout, first: Step, choice: ModelChoice) -> Placement {
        let creating = Lifecycle::Creating {
            run: Run::first(choice.clone()),
            step: first,
        };
        match checkout {
            super::draft::NewCheckout::Source => Placement::Source { lifecycle: creating },
            super::draft::NewCheckout::Worker { name } => Placement::Worker {
                worker: WorkerPlacement::Active {
                    name: name.clone(),
                    lifecycle: creating,
                },
            },
            super::draft::NewCheckout::NewWorker => Placement::Worker {
                worker: WorkerPlacement::Pending {
                    status: PendingWorkerStatus::Creating { step: first },
                    choice,
                },
            },
        }
    }
}

/// The step after `step` in a run that needs `needs` (a first run skips a title it has, and a worker it doesn't ask for).
pub fn following(step: Step, needs: impl Fn(Step) -> bool) -> Option<Step> {
    let mut next = step.after();
    while let Some(candidate) = next {
        if needs(candidate) {
            return Some(candidate);
        }
        next = candidate.after();
    }
    None
}

/// The first step a first run needs.
pub fn first(needs: impl Fn(Step) -> bool) -> Step {
    match needs(Step::Title) {
        true => Step::Title,
        false => following(Step::Title, needs).unwrap_or(Step::Prompt),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn source(lifecycle: Lifecycle) -> Placement {
        Placement::Source { lifecycle }
    }

    fn active(lifecycle: Lifecycle) -> Placement {
        Placement::Worker {
            worker: WorkerPlacement::Active {
                name: "fix".into(),
                lifecycle,
            },
        }
    }

    fn pending(status: PendingWorkerStatus) -> Placement {
        Placement::Worker {
            worker: WorkerPlacement::Pending {
                status,
                choice: ModelChoice::default(),
            },
        }
    }

    fn state(next: Result<Next, TransitionError>) -> Placement {
        match next.unwrap() {
            Next::State(state) => state,
            Next::Removed => panic!("removed"),
        }
    }

    fn file() -> PathBuf {
        "/s/a.jsonl".into()
    }

    /// A first run with pi's defaults, on `file` once pi saved one.
    fn first_run(file: Option<PathBuf>) -> Run {
        Run::First {
            file,
            choice: ModelChoice::default(),
        }
    }

    #[test]
    fn a_first_run_goes_live_on_the_file_pi_named() {
        let creating = Placement::created(
            &super::super::draft::NewCheckout::Source,
            Step::Title,
            ModelChoice::default(),
        );
        let launching = state(creating.next(Event::StepDone {
            next: Some(Step::Launch),
        }));
        assert_eq!(
            launching,
            source(Lifecycle::Creating {
                run: first_run(None),
                step: Step::Launch
            })
        );
        let prompting = state(launching.next(Event::Launched {
            file: file(),
            next: Some(Step::Prompt),
        }));
        assert_eq!(prompting.file(), Some(&file()));
        assert_eq!(
            state(prompting.next(Event::StepDone { next: None })),
            source(Lifecycle::Live { file: file() })
        );
        // A launch never finishes without its file.
        assert!(
            launching
                .next(Event::StepDone {
                    next: Some(Step::Prompt)
                })
                .is_err()
        );
    }

    #[test]
    fn a_new_worker_waits_then_becomes_active() {
        let creating = Placement::created(
            &super::super::draft::NewCheckout::NewWorker,
            Step::Title,
            ModelChoice::default(),
        );
        assert_eq!(creating, pending(PendingWorkerStatus::Creating { step: Step::Title }));
        let cloning = state(creating.next(Event::StepDone {
            next: Some(Step::Worker),
        }));
        assert_eq!(cloning, pending(PendingWorkerStatus::Creating { step: Step::Worker }));
        let failed = state(cloning.next(Event::StepFailed(StepError::Launch { message: "x".into() })));
        assert!(failed.takes_draft());
        assert!(!cloning.takes_draft());
        let retried = state(failed.next(Event::Retry { live: false }));
        let created = state(retried.next(Event::WorkerCreated {
            name: "fix".into(),
            next: Step::Launch,
        }));
        assert_eq!(
            created,
            active(Lifecycle::Creating {
                run: first_run(None),
                step: Step::Launch
            })
        );
        // Nothing but the worker step leaves pending, and a pending session can't be live, stopped, or archived.
        assert!(
            cloning
                .next(Event::Launched {
                    file: file(),
                    next: None
                })
                .is_err()
        );
        assert!(cloning.next(Event::Resume).is_err());
        assert_eq!(failed.next(Event::Discard), Ok(Next::Removed));
        assert!(cloning.next(Event::CheckoutDeleted).is_err());
    }

    /// A failed first run's choice changes, and its retry launches with it, a new worker's included; nothing else
    /// takes a choice.
    #[test]
    fn a_failed_first_run_changes_its_model_for_the_retry() {
        let chosen = ModelChoice::new(Some(crate::pi::models::ModelRef::new("faux", "faux-2")), None);
        let failed = source(Lifecycle::Failed {
            run: Run::first(ModelChoice::default()),
            step: Step::Launch,
            error: StepError::Launch {
                message: "Model not found".into(),
            },
        });
        let changed = state(failed.next(Event::Choose(chosen.clone())));
        assert_eq!(changed.choice(), Some(&chosen));
        let retried = state(changed.next(Event::Retry { live: false }));
        assert_eq!(
            retried,
            source(Lifecycle::Creating {
                run: Run::first(chosen.clone()),
                step: Step::Launch
            })
        );
        // Not while the steps run, once live, or for a resume.
        assert!(retried.next(Event::Choose(chosen.clone())).is_err());
        assert!(
            source(Lifecycle::Live { file: file() })
                .next(Event::Choose(chosen.clone()))
                .is_err()
        );
        assert!(
            source(Lifecycle::Failed {
                run: Run::Resume { file: file() },
                step: Step::Launch,
                error: StepError::Launch { message: "x".into() },
            })
            .next(Event::Choose(chosen.clone()))
            .is_err()
        );
        // A new worker that failed keeps the choice until the worker exists.
        let worker = Placement::Worker {
            worker: WorkerPlacement::Pending {
                status: PendingWorkerStatus::Failed {
                    step: Step::Worker,
                    error: StepError::Launch { message: "x".into() },
                },
                choice: ModelChoice::default(),
            },
        };
        let worker = state(worker.next(Event::Choose(chosen.clone())));
        let worker = state(worker.next(Event::Retry { live: false }));
        assert_eq!(worker.choice(), Some(&chosen));
        let created = state(worker.next(Event::WorkerCreated {
            name: "fix".into(),
            next: Step::Launch,
        }));
        assert_eq!(
            created,
            active(Lifecycle::Creating {
                run: Run::first(chosen),
                step: Step::Launch
            })
        );
    }

    #[test]
    fn a_failure_keeps_its_step_and_retries_there() {
        let creating = source(Lifecycle::Creating {
            run: first_run(None),
            step: Step::Launch,
        });
        let failed = state(creating.next(Event::StepFailed(StepError::Launch { message: "x".into() })));
        assert!(failed.takes_draft());
        assert_eq!(
            state(failed.next(Event::Retry { live: false })),
            source(Lifecycle::Creating {
                run: first_run(None),
                step: Step::Launch
            })
        );
        assert_eq!(failed.next(Event::Discard), Ok(Next::Removed));
        // A failed first run pi saved stops on its file when discarded: the conversation stays.
        let saved = source(Lifecycle::Failed {
            run: first_run(Some(file())),
            step: Step::Prompt,
            error: StepError::Prompt { message: "x".into() },
        });
        assert_eq!(
            state(saved.next(Event::Discard)),
            source(Lifecycle::Stopped { file: file() })
        );
    }

    /// A failed prompt is sent again to a running pi, and after a launch when pi isn't running.
    #[test]
    fn a_failed_prompt_retries_with_or_without_pi() {
        let failed = source(Lifecycle::Failed {
            run: first_run(Some(file())),
            step: Step::Prompt,
            error: StepError::Prompt { message: "x".into() },
        });
        let at = |live| match state(failed.next(Event::Retry { live })).lifecycle() {
            Some(Lifecycle::Creating { step, .. }) => *step,
            other => panic!("{other:?}"),
        };
        assert_eq!(at(true), Step::Prompt);
        assert_eq!(at(false), Step::Launch);
        // pi ending mid-run fails it at its launch.
        let creating = source(Lifecycle::Creating {
            run: first_run(Some(file())),
            step: Step::Prompt,
        });
        assert!(matches!(
            state(creating.next(Event::PiEnded)).lifecycle(),
            Some(Lifecycle::Failed { step: Step::Launch, .. })
        ));
    }

    #[test]
    fn stopped_resumes_on_its_file_and_a_failed_resume_goes_back() {
        let stopped = state(source(Lifecycle::Live { file: file() }).next(Event::PiEnded));
        assert_eq!(stopped, source(Lifecycle::Stopped { file: file() }));
        let resuming = state(stopped.next(Event::Resume));
        assert_eq!(
            resuming,
            source(Lifecycle::Creating {
                run: Run::Resume { file: file() },
                step: Step::Launch
            })
        );
        let failed = state(resuming.next(Event::StepFailed(StepError::Launch { message: "x".into() })));
        assert!(!failed.takes_draft());
        assert_eq!(state(failed.next(Event::Discard)), stopped);
        // pi switching files moves the session with it.
        let live = source(Lifecycle::Live { file: file() });
        assert_eq!(
            state(live.next(Event::FileChanged {
                file: "/s/b.jsonl".into()
            })),
            source(Lifecycle::Live {
                file: "/s/b.jsonl".into()
            })
        );
    }

    #[test]
    fn a_deleted_clone_archives_conversations_and_removes_the_rest() {
        let archived = |lifecycle| state(active(lifecycle).next(Event::CheckoutDeleted));
        let expected = Placement::Worker {
            worker: WorkerPlacement::Archived {
                name: "fix".into(),
                file: file(),
            },
        };
        assert_eq!(archived(Lifecycle::Stopped { file: file() }), expected);
        assert_eq!(archived(Lifecycle::Live { file: file() }), expected);
        let resume = Run::Resume { file: file() };
        assert_eq!(
            archived(Lifecycle::Creating {
                run: resume.clone(),
                step: Step::Launch
            }),
            expected
        );
        assert_eq!(
            archived(Lifecycle::Failed {
                run: first_run(Some(file())),
                step: Step::Prompt,
                error: StepError::Prompt { message: "x".into() }
            }),
            expected
        );
        assert_eq!(
            active(Lifecycle::Creating {
                run: first_run(None),
                step: Step::Launch
            })
            .next(Event::CheckoutDeleted),
            Ok(Next::Removed)
        );
        assert_eq!(
            active(Lifecycle::Failed {
                run: first_run(None),
                step: Step::Launch,
                error: StepError::Launch { message: "x".into() }
            })
            .next(Event::CheckoutDeleted),
            Ok(Next::Removed)
        );
        // Archived is final here; the source checkout is never deleted.
        assert!(expected.next(Event::Resume).is_err());
        assert!(
            source(Lifecycle::Stopped { file: file() })
                .next(Event::CheckoutDeleted)
                .is_err()
        );
    }

    #[test]
    fn wrong_events_are_refused() {
        assert_eq!(
            source(Lifecycle::Live { file: file() }).next(Event::Discard),
            Err(TransitionError {
                state: "live",
                event: "be discarded"
            })
        );
        assert!(
            source(Lifecycle::Stopped { file: file() })
                .next(Event::Retry { live: false })
                .is_err()
        );
        let stopped = source(Lifecycle::Stopped { file: file() });
        assert!(stopped.next(Event::PiEnded).is_err());
        assert!(source(Lifecycle::Live { file: file() }).next(Event::Resume).is_err());
    }

    /// pi restarted for new credentials: a live session resumes on its file at once; nothing else takes it.
    #[test]
    fn a_pi_restart_resumes_a_live_session() {
        let resuming = source(Lifecycle::Creating {
            run: Run::Resume { file: file() },
            step: Step::Launch,
        });
        assert_eq!(
            source(Lifecycle::Live { file: file() }).next(Event::PiRestarting),
            Ok(Next::State(resuming.clone()))
        );
        assert!(
            source(Lifecycle::Stopped { file: file() })
                .next(Event::PiRestarting)
                .is_err()
        );
        assert!(resuming.next(Event::PiRestarting).is_err());
    }

    /// pi exited just before the daemon's shutdown: a stopped session is live again on its file, so the next start
    /// resumes it; nothing else takes it.
    #[test]
    fn ending_with_the_daemon_makes_a_stopped_session_live() {
        let live = source(Lifecycle::Live { file: file() });
        assert_eq!(
            source(Lifecycle::Stopped { file: file() }).next(Event::EndedWithDaemon),
            Ok(Next::State(live.clone()))
        );
        assert!(live.next(Event::EndedWithDaemon).is_err());
        assert!(
            source(Lifecycle::Creating {
                run: Run::Resume { file: file() },
                step: Step::Launch,
            })
            .next(Event::EndedWithDaemon)
            .is_err()
        );
    }

    #[test]
    fn a_restart_resumes_live_and_interrupts_creating() {
        assert_eq!(
            source(Lifecycle::Live { file: file() }).at_start(),
            source(Lifecycle::Creating {
                run: Run::Resume { file: file() },
                step: Step::Launch
            })
        );
        assert_eq!(
            active(Lifecycle::Creating {
                run: Run::Resume { file: file() },
                step: Step::Launch
            })
            .at_start(),
            active(Lifecycle::Failed {
                run: Run::Resume { file: file() },
                step: Step::Launch,
                error: StepError::Interrupted { step: Step::Launch }
            })
        );
        assert_eq!(
            pending(PendingWorkerStatus::Creating { step: Step::Worker }).at_start(),
            pending(PendingWorkerStatus::Failed {
                step: Step::Worker,
                error: StepError::Interrupted { step: Step::Worker }
            })
        );
        let stopped = source(Lifecycle::Stopped { file: file() });
        assert_eq!(stopped.clone().at_start(), stopped);
    }

    #[test]
    fn steps_a_run_needs() {
        let all = |_| true;
        assert_eq!(first(all), Step::Title);
        let no_title_no_worker = |s| !matches!(s, Step::Title | Step::Worker);
        assert_eq!(first(no_title_no_worker), Step::Launch);
        assert_eq!(following(Step::Launch, no_title_no_worker), Some(Step::Prompt));
        assert_eq!(following(Step::Prompt, all), None);
        let no_worker = |s| s != Step::Worker;
        assert_eq!(following(Step::Title, no_worker), Some(Step::Launch));
    }
}
