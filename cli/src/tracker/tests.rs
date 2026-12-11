//! The tracker reader's decisions: which workspace states read nothing, which items count as open, how each tracker's
//! response becomes items and their kinds, the two lists' order, references, and the reply's shape. The credential's
//! value is never needed: providers are fed recorded responses (values redacted).

use serde_json::{Value, json};

use super::*;
use crate::config::tables::tracker::{GitHubTracker, LinearTracker};

const STATUS: &str = r#"{ backlog = "Backlog", todo = "Todo", in_progress = "In Progress", in_review = "In Review", done = "Done", canceled = "Canceled" }"#;

fn github_config(epic_label: bool) -> GitHubTracker {
    let labels = match epic_label {
        true => {
            "[labels.groups.kind]\napplies_to = [\"epic\", \"deliverable\"]\ncardinality = \"exactlyOne\"\n\
             [labels.groups.kind.values.epic]\nname = \"Kind: Epic\"\ncolor = \"#8250DF\"\ndescription = \"\"\n"
        }
        false => "",
    };
    let text = format!(
        "provider = \"github\"\nmcp_server = \"github\"\nrepository = {{ owner = \"o\", repo = \"r\" }}\n\
         project = {{ owner = \"o\", owner_type = \"user\", number = 2 }}\n\
         fields.status = {{ field = \"Status\", values = {STATUS} }}\n\
         fields.priority = {{ scope = \"project\", field = \"Priority\", values = [\"Urgent\", \"High\", \"Medium\", \"Low\"] }}\n{labels}"
    );
    toml::from_str(&text).unwrap()
}

fn linear_config() -> LinearTracker {
    let text = format!(
        "provider = \"linear\"\nmcp_server = \"linear\"\nteam = \"ALE\"\n\
         statuses = {{ issues = {STATUS}, projects = {STATUS} }}\n"
    );
    toml::from_str(&text).unwrap()
}

/// A Project item as the GitHub query returns it.
fn github_node(
    number: u64,
    status: &str,
    priority: Option<&str>,
    created: &str,
    labels: &[&str],
    parent: Value,
) -> Value {
    json!({
        "status": {"name": status},
        "priority": priority.map(|p| json!({"name": p})),
        "content": {
            "__typename": "Issue",
            "number": number,
            "title": format!("Issue {number}"),
            "url": format!("https://github.com/o/r/issues/{number}"),
            "state": "OPEN",
            "createdAt": created,
            "repository": {"nameWithOwner": "o/r"},
            "labels": {"nodes": labels.iter().map(|l| json!({"name": l})).collect::<Vec<_>>()},
            "parent": parent,
        },
    })
}

#[test]
fn github_items_kinds_and_open_filter() {
    let epic = json!({"number": 208, "title": "Sessions", "labels": {"nodes": [{"name": "Kind: Epic"}]}});
    let plain_parent = json!({"number": 9, "title": "Not an Epic", "labels": {"nodes": []}});
    let nodes = vec![
        github_node(
            208,
            "In Progress",
            Some("High"),
            "2026-11-01T00:00:00Z",
            &["Kind: Epic"],
            Value::Null,
        ),
        github_node(473, "Todo", Some("High"), "2026-11-30T00:00:00Z", &[], epic.clone()),
        github_node(10, "Backlog", None, "2026-10-01T00:00:00Z", &[], Value::Null),
        github_node(11, "Triage", Some("Unknown"), "2026-10-02T00:00:00Z", &[], plain_parent),
        // On the board with no Status: open, its Status unset.
        {
            let mut unset = github_node(17, "Todo", None, "2026-10-04T00:00:00Z", &[], Value::Null);
            unset["status"] = Value::Null;
            unset
        },
        // Closed by Status, by state, or not an issue of the repository: left out.
        github_node(12, "Done", Some("High"), "2026-10-03T00:00:00Z", &[], Value::Null),
        github_node(13, "Canceled", Some("High"), "2026-10-03T00:00:00Z", &[], Value::Null),
        {
            let mut closed = github_node(14, "Todo", None, "2026-10-03T00:00:00Z", &[], Value::Null);
            closed["content"]["state"] = json!("CLOSED");
            closed
        },
        {
            let mut other = github_node(15, "Todo", None, "2026-10-03T00:00:00Z", &[], Value::Null);
            other["content"]["repository"]["nameWithOwner"] = json!("o/other");
            other
        },
        json!({"status": {"name": "Todo"}, "content": {"__typename": "PullRequest", "number": 16}}),
        json!({"status": {"name": "Todo"}, "content": {"__typename": "DraftIssue"}}),
    ];
    let mut nodes = nodes;
    nodes[0]["databaseId"] = json!(304435234);
    let items = github::items_of(&github_config(true), &nodes);
    let refs: Vec<_> = items.iter().map(|i| i.reference.clone().unwrap()).collect();
    assert_eq!(refs, ["#208", "#473", "#10", "#11", "#17"]);
    // The board item's ID, read with it: its pane on the configured board; without one, no board page.
    assert_eq!(
        items[0].board_url.as_deref(),
        Some("https://github.com/users/o/projects/2?pane=issue&itemId=304435234")
    );
    assert_eq!(items[1].board_url, None);

    let item = |n: usize| &items[n];
    assert_eq!(item(4).status, Status::Unset);
    assert_eq!(item(0).kind, ItemKind::Epic);
    assert_eq!(
        item(1).kind,
        ItemKind::Task {
            parent: Parent::Epic {
                reference: Some("#208".into()),
                title: "Sessions".into()
            }
        }
    );
    assert_eq!(item(2).kind, ItemKind::Task { parent: Parent::None });
    // A parent without the Epic label isn't an Epic: a standalone Task.
    assert_eq!(item(3).kind, ItemKind::Task { parent: Parent::None });
    assert_eq!(item(1).id, "github:o/r#473");
    assert_eq!(
        item(1).status,
        Status::Set {
            name: "Todo".into(),
            lifecycle: Some(OpenLifecycle::Todo)
        }
    );
    // A Status the configuration doesn't name stays listed, without a lifecycle; an unknown Priority counts as unset.
    assert_eq!(
        item(3).status,
        Status::Set {
            name: "Triage".into(),
            lifecycle: None
        }
    );
    assert_eq!(item(3).priority, None);
    assert_eq!(item(1).priority.as_deref(), Some("High"));

    // Without an Epic label, top-level work can't be told apart; a sub-issue is still a Task of its parent.
    let unlabeled = github::items_of(&github_config(false), &nodes);
    assert_eq!(unlabeled[0].kind, ItemKind::Unclassified);
    assert!(matches!(
        unlabeled[1].kind,
        ItemKind::Task {
            parent: Parent::Epic { .. }
        }
    ));
}

#[test]
fn github_filter_and_references() {
    let config = github_config(true);
    assert_eq!(
        github::filter(&config, None),
        r#"is:issue is:open repo:o/r -"Status":"Done","Canceled""#
    );
    assert_eq!(
        github::filter(&config, Some(" say \"hi\" ")),
        r#"is:issue is:open repo:o/r -"Status":"Done","Canceled" say hi"#
    );
    assert_eq!(github::reference("#473"), Some(473));
    assert_eq!(github::reference("#"), None);
    assert_eq!(github::reference("473"), None);
    assert_eq!(github::reference("#47a"), None);
}

fn linear_issue(id: &str, state: (&str, &str), priority: u64, order: f64, created: &str, project: Value) -> Value {
    let labels = ["No priority", "Urgent", "High", "Medium", "Low"];
    json!({
        "id": format!("uuid-{id}"),
        "identifier": id,
        "title": format!("Issue {id}"),
        "url": format!("https://linear.app/x/issue/{id}"),
        "priority": priority,
        "priorityLabel": labels[priority as usize],
        "prioritySortOrder": order,
        "createdAt": created,
        "state": {"name": state.0, "type": state.1},
        "project": project,
    })
}

#[test]
fn linear_items_leave_out_every_closed_state() {
    let config = linear_config();
    let project = json!({"id": "p1", "name": "Probes"});
    let issues = vec![
        linear_issue(
            "ALE-1",
            ("Todo", "unstarted"),
            2,
            -7044.0,
            "2026-09-30T00:00:00Z",
            project.clone(),
        ),
        linear_issue(
            "ALE-7",
            ("Backlog", "backlog"),
            0,
            -5979.0,
            "2026-10-23T00:00:00Z",
            Value::Null,
        ),
        linear_issue(
            "ALE-8",
            ("Triage", "triage"),
            1,
            0.0,
            "2026-10-24T00:00:00Z",
            Value::Null,
        ),
        // Linear's second canceled-type state, and closed types under any name: left out.
        linear_issue(
            "ALE-9",
            ("Duplicate", "canceled"),
            1,
            0.0,
            "2026-10-24T00:00:00Z",
            Value::Null,
        ),
        linear_issue(
            "ALE-10",
            ("Shipped", "completed"),
            1,
            0.0,
            "2026-10-24T00:00:00Z",
            Value::Null,
        ),
        // The configured Done name under an open type: still closed.
        linear_issue(
            "ALE-11",
            ("Done", "started"),
            1,
            0.0,
            "2026-10-24T00:00:00Z",
            Value::Null,
        ),
    ];
    let items = linear::issues_of(&config, &issues);
    let refs: Vec<_> = items.iter().map(|(i, _)| i.reference.clone().unwrap()).collect();
    assert_eq!(refs, ["ALE-1", "ALE-7", "ALE-8"]);
    assert_eq!(
        items[0].0.kind,
        ItemKind::Task {
            parent: Parent::Epic {
                reference: None,
                title: "Probes".into()
            }
        }
    );
    assert_eq!(items[0].0.priority.as_deref(), Some("High"));
    assert_eq!(items[0].1, Some(2));
    assert_eq!(items[1].0.priority, None);
    assert_eq!(items[1].1, None);
    assert_eq!(
        items[2].0.status,
        Status::Set {
            name: "Triage".into(),
            lifecycle: None
        }
    );

    let projects = linear::projects_of(
        &config,
        &[
            json!({"id": "p1", "name": "Probes", "url": "https://linear.app/x/project/p1", "priority": 2,
                   "priorityLabel": "High", "prioritySortOrder": 1.0, "createdAt": "2026-09-01T00:00:00Z",
                   "status": {"name": "Backlog", "type": "backlog"}}),
            json!({"id": "p2", "name": "Old", "url": "u", "priority": 2, "priorityLabel": "High",
                   "prioritySortOrder": 1.0, "createdAt": "2026-09-01T00:00:00Z",
                   "status": {"name": "Canceled", "type": "canceled"}}),
        ],
    );
    assert_eq!(projects.len(), 1);
    assert_eq!(projects[0].0.kind, ItemKind::Epic);
    assert_eq!(projects[0].0.id, "linear:project:p1");
    assert_eq!(projects[0].0.reference, None);
}

#[test]
fn linear_references_and_filters() {
    assert_eq!(linear::reference("ALE-7").as_deref(), Some("ALE-7"));
    assert_eq!(linear::reference("ale-7").as_deref(), Some("ALE-7"));
    assert_eq!(linear::reference("ENG2-7").as_deref(), Some("ENG2-7"));
    assert_eq!(linear::reference("ALE-"), None);
    assert_eq!(linear::reference("ALE-7x"), None);
    assert_eq!(linear::reference("7-7"), None);

    assert_eq!(
        linear::team_filter("ALE"),
        json!({"or": [{"key": {"eq": "ALE"}}, {"name": {"eq": "ALE"}}]})
    );
    assert_eq!(
        linear::team_filter("5bdd05d9-d334-4372-a297-c813d5907e7d"),
        json!({"id": {"eq": "5bdd05d9-d334-4372-a297-c813d5907e7d"}})
    );

    // Worker items leave the server's results: issues and Projects each by their own IDs; GitHub ones don't apply.
    let active = [
        "linear:issue:i1".to_string(),
        "linear:project:p1".to_string(),
        "github:o/r#1".to_string(),
    ];
    let (projects, issues) = linear::filters(&linear_config(), &active);
    assert_eq!(projects["id"], json!({"nin": ["p1"]}));
    assert_eq!(issues["id"], json!({"nin": ["i1"]}));
    assert_eq!(
        issues["state"],
        json!({"type": {"nin": ["completed", "canceled"]}, "name": {"nin": ["Done", "Canceled"]}})
    );
    let (projects, issues) = linear::filters(&linear_config(), &[]);
    assert!(projects.get("id").is_none() && issues.get("id").is_none());
}

fn item(reference: &str, created: &str) -> Item {
    Item {
        id: reference.into(),
        reference: Some(reference.into()),
        title: reference.into(),
        url: String::new(),
        kind: ItemKind::Epic,
        status: Status::Set {
            name: "Todo".into(),
            lifecycle: Some(OpenLifecycle::Todo),
        },
        priority: None,
        created_at: created.into(),
        worker: None,
        board_url: None,
        prompt: format!("/epic {reference} {reference} "),
    }
}

#[test]
fn items_start_their_workflow() {
    let task = ItemKind::Task { parent: Parent::None };
    assert_eq!(prompt_for(&ItemKind::Epic, Some("#5"), "Plan"), "/epic #5 Plan ");
    assert_eq!(
        prompt_for(&task, Some("ENG-12"), "Fix login"),
        "/task ENG-12 Fix login "
    );
    assert_eq!(prompt_for(&ItemKind::PullRequest, Some("#9"), "Add x"), "/pr #9 Add x ");
    assert_eq!(prompt_for(&ItemKind::Unclassified, Some("#12"), "Fix"), "#12 Fix ");
    assert_eq!(prompt_for(&ItemKind::Epic, None, "Probes"), "/epic Probes ");
}

/// Linear's two server-sorted pages merge without reordering either: by Priority with Projects first within one, or
/// by creation.
#[test]
fn pages_merge_in_order() {
    let projects = || {
        vec![
            (item("p-high", "2026-01-04"), Some(2)),
            (item("p-unset", "2026-01-01"), None),
        ]
    };
    let issues = || {
        vec![
            (item("i-urgent", "2026-01-02"), Some(1)),
            (item("i-high", "2026-01-05"), Some(2)),
            (item("i-unset", "2026-01-03"), None),
        ]
    };
    let ids = |items: Vec<Item>| items.into_iter().map(|i| i.id).collect::<Vec<_>>();
    assert_eq!(
        ids(rank::by_priority(projects(), issues(), 10)),
        ["i-urgent", "p-high", "i-high", "p-unset", "i-unset"]
    );
    assert_eq!(ids(rank::by_priority(projects(), issues(), 2)), ["i-urgent", "p-high"]);
    let by_creation = |list: Vec<(Item, Option<usize>)>| {
        let mut list = list;
        list.sort_by(|a, b| b.0.created_at.cmp(&a.0.created_at));
        list
    };
    assert_eq!(
        ids(rank::recent(by_creation(projects()), by_creation(issues()), 3)),
        ["i-high", "p-high", "i-unset"]
    );
}

/// GitHub's by-Priority groups: one Project items filter per configured Priority, in order, then no Priority, aliased
/// into one query; the recent list is the issue search on the board; an issue search hit becomes a Project item with
/// this board's fields.
#[test]
fn github_requests() {
    let config = github_config(true);
    let filters = github::priority_filters(&config);
    let base = r#"is:issue is:open repo:o/r -"Status":"Done","Canceled""#;
    assert_eq!(
        filters,
        [
            format!(r#"{base} "Priority":"Urgent""#),
            format!(r#"{base} "Priority":"High""#),
            format!(r#"{base} "Priority":"Medium""#),
            format!(r#"{base} "Priority":"Low""#),
            format!(r#"{base} no:"Priority""#),
        ]
    );
    let query = github::query_for_tests(crate::config::tables::tracker::OwnerType::Org);
    assert!(query.contains("organization(login: $owner)"));
    assert!(query.contains("items(first: $first, query: $filter, orderBy: {field: POSITION, direction: ASC})"));
    assert_eq!(
        github::recent_query(&config),
        "repo:o/r is:issue is:open project:o/2 sort:created-desc"
    );

    let issue = json!({
        "number": 5, "title": "T", "url": "u", "state": "OPEN", "createdAt": "2026-01-01T00:00:00Z",
        "repository": {"nameWithOwner": "o/r"}, "labels": {"nodes": []}, "parent": null,
        "projectItems": {"nodes": [
            {"project": {"number": 7, "owner": {"login": "o"}}, "status": {"name": "Done"}, "priority": null},
            {"project": {"number": 2, "owner": {"login": "O"}}, "status": {"name": "Todo"}, "priority": {"name": "High"}},
        ]},
    });
    let items = github::items_of(&config, &[github::as_project_item(&config, &issue)]);
    assert_eq!(items.len(), 1, "this board's Status decides, not another Project's");
    assert_eq!(items[0].priority.as_deref(), Some("High"));
    // Done on this board, though open on GitHub: the issue search can't filter it, so it's dropped here.
    let mut done = issue.clone();
    done["projectItems"]["nodes"][1]["status"] = json!({"name": "Done"});
    assert!(github::items_of(&config, &[github::as_project_item(&config, &done)]).is_empty());
}

/// Writes the replies PitonKit decodes (`apps/packages/PitonKit/Tests/Fixtures/tracker.jsonl`): every reply state and
/// item kind, one per line. Fails when the committed file is stale; regenerate with `PITON_WRITE_FIXTURES=1 cargo test
/// tracker_fixture` in cli/.
#[test]
fn tracker_fixture() {
    let item =
        |reference: Option<&str>, kind: ItemKind, lifecycle: Option<OpenLifecycle>, priority: Option<&str>| Item {
            id: format!("github:o/r{}", reference.unwrap_or("")),
            prompt: prompt_for(&kind, reference, "Tracker issues for creation"),
            reference: reference.map(str::to_string),
            title: "Tracker issues for creation".into(),
            url: "https://github.com/o/r/issues/473".into(),
            kind,
            status: match lifecycle {
                Some(lifecycle) => Status::Set {
                    name: "In Progress".into(),
                    lifecycle: Some(lifecycle),
                },
                // The fixture's item without a lifecycle has no Status at all.
                None => Status::Unset,
            },
            priority: priority.map(str::to_string),
            created_at: "2026-11-30T09:50:59Z".into(),
            worker: None,
            board_url: None,
        };
    let task = ItemKind::Task {
        parent: Parent::Epic {
            reference: Some("#208".into()),
            title: "Sessions".into(),
        },
    };
    let unmapped = Item {
        status: Status::Set {
            name: "Triage".into(),
            lifecycle: None,
        },
        ..item(Some("#10"), ItemKind::Epic, None, None)
    };
    let replies = [
        serde_json::to_value(Listing::Ready {
            provider: Some(Provider::Github),
            items: vec![
                Item {
                    board_url: Some("https://github.com/users/o/projects/2?pane=issue&itemId=304435234".into()),
                    ..item(Some("#473"), task, Some(OpenLifecycle::InProgress), Some("High"))
                },
                item(Some("#208"), ItemKind::Epic, Some(OpenLifecycle::Todo), None),
                item(Some("#9"), ItemKind::Task { parent: Parent::None }, None, None),
                item(Some("#12"), ItemKind::Unclassified, Some(OpenLifecycle::Backlog), None),
                unmapped,
                item(Some("#77"), ItemKind::PullRequest, None, None),
                // Found by a reference while a worker is for it.
                Item {
                    worker: Some("/p/r.workers/12-fix-login".into()),
                    ..item(
                        Some("#12"),
                        ItemKind::Unclassified,
                        Some(OpenLifecycle::InProgress),
                        None,
                    )
                },
            ],
            problems: vec![],
        }),
        serde_json::to_value(Listing::WorkflowsOff {
            path: "/h/.config/piton/config.toml".into(),
        }),
        serde_json::to_value(Listing::NoTracker(crate::config::RoleOff::Absent)),
        serde_json::to_value(Listing::NoTracker(crate::config::RoleOff::Disabled {
            path: "/r/.piton/config.toml".into(),
        })),
        serde_json::to_value(Listing::Ready {
            provider: Some(Provider::Linear),
            items: vec![item(
                Some("ALE-7"),
                ItemKind::Task {
                    parent: Parent::Epic {
                        reference: None,
                        title: "Probes".into(),
                    },
                },
                Some(OpenLifecycle::InReview),
                Some("Urgent"),
            )],
            problems: vec![RoleProblem {
                role: ListedRole::Forge,
                message: "GITHUB_TOKEN isn't set in the environment of a session in /r".into(),
            }],
        }),
        // A forge alone: its pull requests, and no tracker provider.
        serde_json::to_value(Listing::Ready {
            provider: None,
            items: vec![item(Some("#78"), ItemKind::PullRequest, None, None)],
            problems: vec![],
        }),
    ];
    let content = replies
        .into_iter()
        .map(|v| v.unwrap().to_string())
        .collect::<Vec<_>>()
        .join("\n")
        + "\n";
    let path =
        std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("../apps/packages/PitonKit/Tests/Fixtures/tracker.jsonl");
    if std::env::var_os("PITON_WRITE_FIXTURES").is_some() {
        std::fs::write(&path, &content).unwrap();
    }
    assert_eq!(
        std::fs::read_to_string(&path).unwrap_or_default(),
        content,
        "stale tracker fixture: run `PITON_WRITE_FIXTURES=1 cargo test tracker_fixture` in cli/"
    );
}

#[test]
fn replies_carry_their_state() {
    let off = serde_json::to_value(Listing::WorkflowsOff {
        path: "/g/config.toml".into(),
    })
    .unwrap();
    assert_eq!(off, json!({"state": "workflows_off", "path": "/g/config.toml"}));
    let absent = serde_json::to_value(Listing::NoTracker(crate::config::RoleOff::Absent)).unwrap();
    assert_eq!(absent, json!({"state": "no_tracker", "reason": "absent"}));
    let disabled = serde_json::to_value(Listing::NoTracker(crate::config::RoleOff::Disabled {
        path: "/r/.piton/config.toml".into(),
    }))
    .unwrap();
    assert_eq!(
        disabled,
        json!({"state": "no_tracker", "reason": "disabled", "path": "/r/.piton/config.toml"})
    );
    let ready = serde_json::to_value(Listing::Ready {
        provider: Some(Provider::Github),
        items: vec![item("#1", "2026-01-01")],
        problems: vec![],
    })
    .unwrap();
    assert_eq!(
        ready,
        json!({
            "state": "ready",
            "provider": "github",
            "items": [{
                "id": "#1", "reference": "#1", "title": "#1", "url": "",
                "kind": {"kind": "epic"},
                "status": {"state": "set", "name": "Todo", "lifecycle": "todo"},
                "created_at": "2026-01-01",
                "prompt": "/epic #1 #1 ",
            }],
        })
    );
    let task = serde_json::to_value(ItemKind::Task {
        parent: Parent::Epic {
            reference: Some("#208".into()),
            title: "S".into(),
        },
    })
    .unwrap();
    assert_eq!(
        task,
        json!({"kind": "task", "parent": {"kind": "epic", "reference": "#208", "title": "S"}})
    );
}

/// Workflows off and no tracker answer before any credential or request: a scratch repository and global tier, with
/// trust that has nothing to decide.
#[tokio::test]
async fn workspaces_without_a_tracker_read_nothing() {
    let dir = tempfile::tempdir().unwrap();
    let root = std::fs::canonicalize(dir.path()).unwrap();
    let repo = root.join("repo");
    std::fs::create_dir_all(repo.join(".git")).unwrap();
    std::fs::create_dir_all(repo.join(".piton")).unwrap();
    let mut config = crate::config::DaemonConfig::for_tests();
    config.paths.home = root.clone();
    config.paths.global = root.join("global");
    std::fs::create_dir_all(&config.paths.global).unwrap();
    let integrations = crate::integrations::Integrations::resolve(
        &crate::config::DaemonConfig::from_host_toml(
            "[integrations.mise]\nenabled = false\n[integrations.fnox]\nenabled = false\n[integrations.tailscale]\nenabled = false\n",
        ),
        &crate::launch::Env::new(),
    );
    let base_env = crate::launch::Env::new();
    let trust = |_: &crate::project::Workspace| Ok(crate::trust::TrustState::NothingToTrust);
    let workers = |_: &std::path::Path| Vec::new();
    let context = Context {
        config: &config,
        integrations: &integrations,
        base_env: &base_env,
        trust: &trust,
        workers: &workers,
    };

    let (absent, timings) = list(&context, &repo, List::Priority).await;
    assert_eq!(absent.unwrap(), Listing::NoTracker(crate::config::RoleOff::Absent));
    assert!(timings.config.is_some() && timings.credential.is_none() && timings.tracker.is_none());
    assert_eq!(
        role_servers(&context, &repo).unwrap(),
        Vec::<String>::new(),
        "no role, no server"
    );

    // The servers a write may change the context through: the forge's when only it is on.
    std::fs::write(
        repo.join(".piton/config.toml"),
        "[tracker]\nprovider = \"none\"\n[forge]\nprovider = \"github\"\nmcp_server = \"gh-work\"\nrepository = { owner = \"o\", repo = \"r\" }\n",
    )
    .unwrap();
    assert_eq!(role_servers(&context, &repo).unwrap(), vec!["gh-work".to_string()]);

    std::fs::write(repo.join(".piton/config.toml"), "[tracker]\nprovider = \"none\"\n").unwrap();
    assert_eq!(
        search(&context, &repo, "x").await.0.unwrap(),
        Listing::NoTracker(crate::config::RoleOff::Disabled {
            path: repo.join(".piton/config.toml")
        })
    );

    let global = config.paths.global.join("config.toml");
    std::fs::write(&global, "[workflows]\nenabled = false\n").unwrap();
    assert_eq!(
        list(&context, &repo, List::Recent).await.0.unwrap(),
        Listing::WorkflowsOff { path: global }
    );

    std::fs::write(repo.join(".piton/config.toml"), "[workflows]\nenabled = \"no\"\n").unwrap();
    assert!(matches!(
        list(&context, &repo, List::Priority).await.0,
        Err(TrackerError::Config(_))
    ));
}

/// A GraphQL server on localhost: each request's `Authorization` header and body are recorded, and `answer` picks the
/// status and body from them.
async fn graphql_server(
    answer: impl Fn(&str, &Value) -> (u16, Value) + Send + Sync + 'static,
) -> (String, std::sync::Arc<std::sync::Mutex<Vec<(String, Value)>>>) {
    use tokio::io::{AsyncReadExt, AsyncWriteExt};
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let url = format!("http://{}/graphql", listener.local_addr().unwrap());
    let seen = std::sync::Arc::new(std::sync::Mutex::new(Vec::new()));
    let answer = std::sync::Arc::new(answer);
    tokio::spawn({
        let seen = seen.clone();
        async move {
            loop {
                let Ok((mut stream, _)) = listener.accept().await else {
                    return;
                };
                let seen = seen.clone();
                let answer = answer.clone();
                tokio::spawn(async move {
                    let mut buf = Vec::new();
                    let mut chunk = [0u8; 8192];
                    // One request per connection: read the head, then the body by its length.
                    let (head, body) = loop {
                        let n = stream.read(&mut chunk).await.unwrap_or(0);
                        if n == 0 {
                            return;
                        }
                        buf.extend_from_slice(&chunk[..n]);
                        let Some(end) = buf.windows(4).position(|w| w == b"\r\n\r\n") else {
                            continue;
                        };
                        let head = String::from_utf8_lossy(&buf[..end]).to_string();
                        let length = head
                            .lines()
                            .find_map(|l| {
                                l.to_ascii_lowercase()
                                    .strip_prefix("content-length:")
                                    .map(|v| v.trim().to_string())
                            })
                            .and_then(|v| v.parse::<usize>().ok())
                            .unwrap_or(0);
                        if buf.len() >= end + 4 + length {
                            break (head, buf[end + 4..end + 4 + length].to_vec());
                        }
                    };
                    let authorization = head
                        .lines()
                        .find_map(|l| {
                            l.strip_prefix("authorization: ")
                                .or_else(|| l.strip_prefix("Authorization: "))
                        })
                        .unwrap_or("")
                        .to_string();
                    // A REST read has no body: the handler sees its request line (`GET /users/…`) as `{"get": path}`.
                    let body: Value = match head.lines().next().and_then(|l| l.strip_prefix("GET ")) {
                        Some(rest) => json!({"get": rest.split(' ').next().unwrap_or("")}),
                        None => serde_json::from_slice(&body).unwrap_or(Value::Null),
                    };
                    let (status, reply) = answer(&authorization, &body);
                    seen.lock().unwrap().push((authorization, body));
                    let reply = reply.to_string();
                    let response = format!(
                        "HTTP/1.1 {status} X\r\ncontent-type: application/json\r\ncontent-length: {}\r\nconnection: close\r\n\r\n{reply}",
                        reply.len()
                    );
                    let _ = stream.write_all(response.as_bytes()).await;
                });
            }
        }
    });
    (url, seen)
}

fn client(github: &str, linear: &str) -> http::Client {
    http::Client::new(
        credential::Secret::for_tests("lin_api_x"),
        http::Endpoints {
            github: github.into(),
            // The test server answers every path; a REST read goes to its root.
            github_rest: github.trim_end_matches("/graphql").into(),
            linear: linear.into(),
        },
    )
    .unwrap()
}

/// The real trackers, read-only, from a host shell: the tracker of each project in `PITON_TRACKER_WORKSPACES`
/// (`:`-separated paths), with the credential a session there would send (through fnox when it's used): both lists, a
/// search for the first listed item's reference, and a text search for its title's first word, each with its step
/// timings. Real projects only: a scratch one wouldn't have the project's credential setup. Prints counts and
/// references only. Run it only when the tracker reader's requests change; it resolves real secrets.
/// `PITON_TRACKER_WORKSPACES=<repo>:<repo> cargo test -- --ignored real_tracker --nocapture`.
#[tokio::test]
#[ignore = "host only: reads the user's trackers with their credentials"]
async fn real_tracker() {
    let config = crate::config::DaemonConfig::for_tests();
    let base_env = crate::launch::login_shell_env()
        .await
        .expect("the login shell's environment");
    let integrations = crate::integrations::Integrations::resolve(&config, &base_env);
    let trust = |_: &crate::project::Workspace| Ok(crate::trust::TrustState::NothingToTrust);
    let workers = |_: &std::path::Path| Vec::new();
    let context = Context {
        config: &config,
        integrations: &integrations,
        base_env: &base_env,
        trust: &trust,
        workers: &workers,
    };
    let items =
        |what: &str, started: std::time::Instant, (result, timings): (Result<Listing, TrackerError>, Timings)| {
            match result.unwrap_or_else(|e| panic!("{what}: {e}")) {
                Listing::Ready { items, .. } => {
                    let shown: Vec<_> = items
                        .iter()
                        .map(|i| i.reference.clone().unwrap_or_else(|| i.title.clone()))
                        .collect();
                    eprintln!("  {what} in {}ms ({timings}): {shown:?}", started.elapsed().as_millis());
                    items
                }
                other @ (Listing::WorkflowsOff { .. } | Listing::NoTracker(_)) => panic!("{what}: {other:?}"),
            }
        };
    let workspaces = std::env::var("PITON_TRACKER_WORKSPACES").unwrap_or_default();
    for workspace in workspaces
        .split(':')
        .filter(|w| !w.is_empty())
        .map(std::path::PathBuf::from)
    {
        eprintln!("{}", workspace.display());
        let started = std::time::Instant::now();
        let priority = items("priority", started, list(&context, &workspace, List::Priority).await);
        let started = std::time::Instant::now();
        let recent = items("recent", started, list(&context, &workspace, List::Recent).await);
        let Some(first) = priority.into_iter().chain(recent).next() else {
            continue;
        };
        let word = first.title.split_whitespace().next().unwrap_or_default().to_string();
        for query in first.reference.iter().cloned().chain([word]) {
            let started = std::time::Instant::now();
            items(
                &format!("search {query:?}"),
                started,
                search(&context, &workspace, &query).await,
            );
        }
    }
}

fn linear_project(id: &str, priority: u64, created: &str) -> Value {
    let labels = ["No priority", "Urgent", "High", "Medium", "Low"];
    json!({"id": id, "name": format!("Project {id}"), "url": "u", "priority": priority,
           "priorityLabel": labels[priority as usize], "createdAt": created,
           "status": {"name": "Backlog", "type": "backlog"}})
}

/// Linear: one request per list, the key form first and `Bearer` after a 401, with the server doing the filtering
/// (team by key or name, open states, worker items left out) and sorting; the two pages merged by Priority.
#[tokio::test]
async fn linear_lists_in_one_round_trip() {
    let (url, seen) = graphql_server(|authorization, body| {
        if authorization != "Bearer lin_api_x" {
            return (401, json!({"errors": [{"message": "Authentication required"}]}));
        }
        let issues = [
            linear_issue(
                "ALE-1",
                ("Todo", "unstarted"),
                1,
                0.0,
                "2026-01-01T00:00:00Z",
                Value::Null,
            ),
            linear_issue(
                "ALE-2",
                ("Todo", "unstarted"),
                0,
                0.0,
                "2026-01-02T00:00:00Z",
                Value::Null,
            ),
        ];
        let projects = [linear_project("p1", 2, "2026-01-03T00:00:00Z")];
        let _ = body;
        (
            200,
            json!({"data": {"projects": {"nodes": projects}, "issues": {"nodes": issues}}}),
        )
    })
    .await;
    let active = ["linear:issue:gone".to_string()];
    let items = linear::list(
        &client("http://unused", &url),
        &linear_config(),
        List::Priority,
        &active,
    )
    .await
    .unwrap();
    let ids: Vec<_> = items
        .iter()
        .map(|i| i.reference.clone().unwrap_or_else(|| i.title.clone()))
        .collect();
    assert_eq!(ids, ["ALE-1", "Project p1", "ALE-2"]);
    let seen = seen.lock().unwrap();
    assert_eq!(seen.len(), 2, "one request, retried once with Bearer");
    assert_eq!(seen[0].0, "lin_api_x", "the key form goes first");
    assert_eq!(seen[1].0, "Bearer lin_api_x");
    let variables = &seen[1].1["variables"];
    assert_eq!(variables["first"], json!(LIST_LIMIT));
    assert_eq!(variables["issues"]["id"], json!({"nin": ["gone"]}));
    assert_eq!(variables["issues"]["team"], linear::team_filter("ALE"));
    assert_eq!(variables["issueSort"][0]["priority"]["order"], json!("Descending"));
    assert_eq!(variables["projectSort"][0]["priority"]["noPriorityFirst"], json!(false));
}

/// GitHub: the by-Priority groups are requested in parallel, one page each, and concatenated in Priority order, worker
/// items dropped and each page asked for that many more; a missing Project is a not-found error, a refusal an HTTP error
/// with GitHub's message.
#[tokio::test]
async fn github_lists_by_priority_in_parallel_and_fail_typed() {
    let (url, seen) = graphql_server(|_, body| {
        let node = |n: u64, p: &str| github_node(n, "Todo", Some(p), "2026-01-01T00:00:00Z", &[], Value::Null);
        let filter = body["variables"]["filter"].as_str().unwrap_or("");
        let nodes = if filter.ends_with(r#""Priority":"Urgent""#) {
            json!([node(1, "Urgent")])
        } else if filter.ends_with(r#""Priority":"High""#) {
            json!([node(2, "High"), node(3, "High")])
        } else if filter.ends_with(r#""Priority":"Low""#) {
            json!([node(4, "Low")])
        } else if filter.ends_with(r#"no:"Priority""#) {
            json!([github_node(5, "Todo", None, "2026-01-01T00:00:00Z", &[], Value::Null)])
        } else {
            json!([])
        };
        (
            200,
            json!({"data": {"owner": {"projectV2": {"items": {"nodes": nodes}}}}}),
        )
    })
    .await;
    let active = ["github:O/R#2".to_string(), "github:o/other#9".to_string()];
    let items = github::list(
        &client(&url, "http://unused"),
        &github_config(true),
        List::Priority,
        &active,
    )
    .await
    .unwrap();
    let refs: Vec<_> = items.iter().map(|i| i.reference.clone().unwrap()).collect();
    assert_eq!(refs, ["#1", "#3", "#4", "#5"], "#2 has a worker");
    let requests = seen.lock().unwrap().clone();
    assert_eq!(requests.len(), 5, "one per configured Priority, and one for none");
    assert!(
        requests
            .iter()
            .all(|(_, body)| body["variables"]["first"] == json!(LIST_LIMIT + 1)),
        "one more for this repository's worker item"
    );

    let (missing, _) = graphql_server(|_, _| (200, json!({"data": {"owner": {"projectV2": null}}}))).await;
    let error = github::list(
        &client(&missing, "http://unused"),
        &github_config(true),
        List::Priority,
        &[],
    )
    .await
    .unwrap_err();
    assert!(
        matches!(&error, TrackerError::NotFound(m) if m.contains("o/2")),
        "{error}"
    );

    let (refused, _) = graphql_server(|_, _| (401, json!({"message": "Bad credentials"}))).await;
    let error = github::search(&client(&refused, "http://unused"), &github_config(true), "x", &[])
        .await
        .unwrap_err();
    assert!(
        matches!(&error, TrackerError::Http(http::HttpError::Status { status: 401, message, .. }) if message == "Bad credentials"),
        "{error}"
    );
    assert!(
        !error.to_string().contains("lin_api_x"),
        "errors never carry the credential"
    );
}

/// GitHub's recent list reads another page only while dropped items leave it short, at most three.
#[tokio::test]
async fn github_recent_reads_more_only_when_short() {
    let (url, seen) = graphql_server(|_, body| {
        let after = body["variables"]["after"].as_str().unwrap_or("");
        let issue = |n: u64, status: &str| {
            json!({"number": n, "title": "T", "url": "u", "state": "OPEN", "createdAt": "2026-01-01T00:00:00Z",
                   "repository": {"nameWithOwner": "o/r"}, "labels": {"nodes": []}, "parent": null,
                   "projectItems": {"nodes": [{"project": {"number": 2, "owner": {"login": "o"}},
                                               "status": {"name": status}, "priority": null}]}})
        };
        let (nodes, next) = match after {
            "" => ((1..=11).map(|n| issue(n, if n % 2 == 0 { "Done" } else { "Todo" })).collect::<Vec<_>>(), Some("c1")),
            _ => ((20..=30).map(|n| issue(n, "Todo")).collect(), None),
        };
        (200, json!({"data": {"search": {"nodes": nodes, "pageInfo": {"hasNextPage": next.is_some(), "endCursor": next}}}}))
    })
    .await;
    let items = github::list(&client(&url, "http://unused"), &github_config(true), List::Recent, &[])
        .await
        .unwrap();
    assert_eq!(items.len(), LIST_LIMIT);
    assert_eq!(
        seen.lock().unwrap().len(),
        2,
        "5 of the first 11 are Done on the board: one more page"
    );
}

/// The forge's incoming pull requests come from its own repository, newest first, without the viewer's own; a search
/// for a reference keeps only the one it names.
#[tokio::test]
async fn the_forge_lists_incoming_pull_requests() {
    let (url, seen) = graphql_server(|_, body| {
        let q = body.pointer("/variables/q").and_then(Value::as_str).unwrap_or("").to_string();
        let mut nodes = vec![
            json!({"number": 9, "title": "Add x", "url": "u9", "createdAt": "2026-11-30T00:00:00Z", "author": {"login": "them"}}),
            json!({"number": 8, "title": "Mine", "url": "u8", "createdAt": "2026-11-29T00:00:00Z", "author": {"login": "me"}}),
        ];
        if q.contains(" 19") {
            nodes.insert(0, json!({"number": 19, "title": "Mentions 9", "url": "u19", "createdAt": "2026-11-28T00:00:00Z", "author": {"login": "them"}}));
        }
        (200, json!({"data": {"viewer": {"login": "me"}, "search": {"nodes": nodes}}}))
    })
    .await;
    let forge: crate::config::tables::forge::GitHubForge = toml::from_str(
        "provider = \"github\"\nmcp_server = \"github\"\nrepository = { owner = \"o\", repo = \"r\" }\n",
    )
    .unwrap();
    let recent = forge::recent(&client(&url, "http://unused"), &forge, None)
        .await
        .unwrap();
    assert_eq!(
        recent.iter().map(|i| i.reference.clone().unwrap()).collect::<Vec<_>>(),
        ["#9"]
    );
    assert_eq!(recent[0].prompt, "/pr #9 Add x ");
    let q = seen.lock().unwrap()[0]
        .1
        .pointer("/variables/q")
        .and_then(Value::as_str)
        .unwrap()
        .to_string();
    assert!(q.starts_with("repo:o/r is:pr is:open"), "{q}");
    let named = forge::search(&client(&url, "http://unused"), &forge, None, "#19")
        .await
        .unwrap();
    assert_eq!(
        named.iter().map(|i| i.reference.clone().unwrap()).collect::<Vec<_>>(),
        ["#19"]
    );
}

/// Each role is read on its own: one that fails is a problem next to the other's items; both failing is an error.
#[tokio::test]
async fn one_role_failing_leaves_the_other() {
    let forge: crate::config::tables::forge::GitHubForge = toml::from_str(
        "provider = \"github\"\nmcp_server = \"github\"\nrepository = { owner = \"o\", repo = \"r\" }\n",
    )
    .unwrap();
    let connection = || Connection {
        tracker: crate::config::tables::tracker::TrackerProvider::Linear(Box::new(linear_config())),
        client: client("http://unused", "http://unused"),
        active: vec![],
    };
    let forge_connection = || ForgeConnection {
        forge: forge.clone(),
        board: None,
        client: client("http://unused", "http://unused"),
    };
    let failed = || TrackerError::NotFound("gone".into());
    let pr = || Item {
        kind: ItemKind::PullRequest,
        ..item("#9", "2026-11-30")
    };
    let mut timings = Timings::default();
    // The tracker fails, the forge reads: its items and the tracker's problem.
    let read = read_roles(
        Some(Ok(connection())),
        Some(Ok(forge_connection())),
        &mut timings,
        async |_: &Connection| Err(failed()),
        async |_: &ForgeConnection| Ok(vec![pr()]),
    )
    .await
    .unwrap();
    let Listing::Ready {
        provider,
        items,
        problems,
    } = read
    else {
        panic!("{read:?}")
    };
    assert_eq!(provider, Some(Provider::Linear));
    assert_eq!(items, vec![pr()]);
    assert_eq!(
        problems.iter().map(|p| p.role).collect::<Vec<_>>(),
        [ListedRole::Tracker]
    );
    // The reverse.
    let read = read_roles(
        Some(Ok(connection())),
        Some(Err(failed())),
        &mut timings,
        async |_: &Connection| Ok(vec![item("ALE-1", "2026-11-30")]),
        async |_: &ForgeConnection| Ok(vec![]),
    )
    .await
    .unwrap();
    let Listing::Ready { items, problems, .. } = read else {
        panic!("{read:?}")
    };
    assert_eq!(items.len(), 1);
    assert_eq!(problems.iter().map(|p| p.role).collect::<Vec<_>>(), [ListedRole::Forge]);
    // Both fail: the tracker's error.
    let both = read_roles(
        Some(Ok(connection())),
        Some(Ok(forge_connection())),
        &mut timings,
        async |_: &Connection| Err(failed()),
        async |_: &ForgeConnection| Err(TrackerError::NotFound("also".into())),
    )
    .await;
    assert!(matches!(both, Err(TrackerError::NotFound(message)) if message == "gone"));
    // A forge alone: no tracker provider.
    let alone = read_roles(
        None,
        Some(Ok(forge_connection())),
        &mut timings,
        async |_: &Connection| Ok(vec![]),
        async |_: &ForgeConnection| Ok(vec![pr()]),
    )
    .await
    .unwrap();
    assert!(matches!(alone, Listing::Ready { provider: None, ref items, .. } if items.len() == 1));
}

/// A link goes to the role that reads its provider and repository or team: a GitHub issue to a GitHub tracker of that
/// repository, a pull request to the forge, a Project item pane to either; anything else to neither.
#[test]
fn links_go_to_the_role_that_reads_them() {
    let forge: crate::config::tables::forge::GitHubForge = toml::from_str(
        "provider = \"github\"\nmcp_server = \"github\"\nrepository = { owner = \"o\", repo = \"r\" }\n",
    )
    .unwrap();
    let github = crate::config::tables::tracker::TrackerProvider::GitHub(Box::new(github_config(false)));
    let linear = crate::config::tables::tracker::TrackerProvider::Linear(Box::new(linear_config()));
    let link = |text: &str| match query::parse(text) {
        query::Query::Link(link) => link,
        query::Query::Text(text) => panic!("{text} isn't a link"),
    };
    let issue = link("https://github.com/O/R/issues/12");
    let pull = link("https://github.com/o/r/pull/9");
    let pane = link("https://github.com/users/o/projects/2/views/1?pane=issue&issue=o%7Cr%7C12");
    let other = link("https://github.com/o/other/issues/1");
    let linear_issue = link("https://linear.app/acme/issue/ALE-7/x");
    assert!(tracker_takes(&github, &issue), "repositories compare ignoring case");
    assert!(!tracker_takes(&github, &pull) && forge_takes(&forge, &pull));
    assert!(tracker_takes(&github, &pane) && forge_takes(&forge, &pane));
    assert!(!tracker_takes(&github, &other) && !forge_takes(&forge, &other));
    assert!(tracker_takes(&linear, &linear_issue) && !tracker_takes(&github, &linear_issue));
    assert!(!tracker_takes(&linear, &issue));
    assert_eq!(other.describe(), "o/other#1");
}

/// An item found while a worker is for it names that worker; GitHub's IDs compare ignoring case.
#[test]
fn found_items_name_their_worker() {
    let listing = Listing::Ready {
        provider: Some(Provider::Github),
        items: vec![
            Item {
                id: "github:o/r#12".into(),
                ..item("#12", "2026-11-30")
            },
            item("#13", "2026-11-30"),
        ],
        problems: vec![],
    };
    let workers = [crate::project::WorkerItem {
        item_id: "github:O/R#12".into(),
        worker: "/p/r.workers/12-fix".into(),
    }];
    let Listing::Ready { items, .. } = with_workers(listing, &workers) else {
        panic!("ready")
    };
    assert_eq!(
        items[0].worker.as_deref(),
        Some(std::path::Path::new("/p/r.workers/12-fix"))
    );
    assert_eq!(items[1].worker, None);
}

/// A board item's link (the board's own, by the item's ID) reads the item through GitHub's REST API and becomes a link
/// to the issue it is; one the board doesn't have, or a draft, is none.
#[tokio::test]
async fn a_board_items_link_reads_its_issue() {
    let (url, seen) = graphql_server(|_, body| match body["get"].as_str() {
        Some("/users/o/projectsV2/2/items/77") => (
            200,
            json!({"id": 77, "content_type": "Issue", "content": {"number": 12, "html_url": "https://github.com/o/r/issues/12"}}),
        ),
        Some("/users/o/projectsV2/2/items/78") => (200, json!({"id": 78, "content_type": "DraftIssue", "content": {}})),
        Some(_) | None => (404, json!({"message": "Not Found"})),
    })
    .await;
    let client = client(&url, "http://unused");
    let item = |id: u64| query::BoardItem {
        owner_type: crate::config::tables::tracker::OwnerType::User,
        owner: "o".into(),
        project: 2,
        item_id: id,
    };
    assert_eq!(
        github::board_item(&client, &item(77)).await.unwrap(),
        Some(query::Link::GitHub {
            repository: "o/r".into(),
            number: 12,
            kind: query::GitHubKind::Issue,
        })
    );
    assert_eq!(github::board_item(&client, &item(78)).await.unwrap(), None, "a draft");
    assert_eq!(
        github::board_item(&client, &item(79)).await.unwrap(),
        None,
        "not on the board"
    );
    assert!(seen.lock().unwrap()[0].0.starts_with("Bearer "));
    // Only the configured board's items are read: another owner's or number isn't.
    let board: crate::config::tables::tracker::GitHubProject =
        toml::from_str("owner = \"O\"\nowner_type = \"user\"\nnumber = 2\n").unwrap();
    assert!(item(77).on(&board));
    assert!(!query::BoardItem { project: 3, ..item(77) }.on(&board));
}

/// A pasted Linear link to another team's issue or Project is refused, naming the team; the configured team's is
/// found; an unknown one is none. A typed reference of another team stays a quiet miss (it may be ordinary text).
#[tokio::test]
async fn linear_links_to_another_team_are_refused() {
    let (url, _) = graphql_server(|_, body| {
        let id = body.pointer("/variables/id").and_then(Value::as_str).unwrap_or("");
        let query = body["query"].as_str().unwrap_or("");
        let team = |key: &str| json!({"id": format!("t-{key}"), "key": key, "name": key});
        if query.contains("issue(id:") {
            let mut issue = linear_issue(id, ("Todo", "unstarted"), 2, 0.0, "2026-01-01T00:00:00Z", Value::Null);
            issue["team"] = match id {
                "ALE-1" => team("ALE"),
                "ENG-2" => team("ENG"),
                _ => return (200, json!({"errors": [{"message": "Entity not found"}]})),
            };
            return (200, json!({"data": {"issue": issue}}));
        }
        let mut project = linear_project(id, 2, "2026-01-01T00:00:00Z");
        project["teams"] = json!({"nodes": [team(if id == "ours" { "ALE" } else { "ENG" })]});
        (200, json!({"data": {"project": project}}))
    })
    .await;
    let client = client("http://unused", &url);
    let config = linear_config();
    assert_eq!(linear::issue(&client, &config, "ALE-1").await.unwrap().len(), 1);
    let other = linear::issue(&client, &config, "ENG-2").await.unwrap_err().to_string();
    assert!(other.contains("ENG-2 is ENG's") && other.contains("(ALE)"), "{other}");
    assert!(linear::issue(&client, &config, "ALE-9").await.unwrap().is_empty());
    assert!(
        linear::search(&client, &config, "ENG-2", &[]).await.unwrap().is_empty(),
        "typed: a quiet miss"
    );
    assert_eq!(linear::project(&client, &config, "ours").await.unwrap().len(), 1);
    let theirs = linear::project(&client, &config, "theirs")
        .await
        .unwrap_err()
        .to_string();
    assert!(theirs.contains("ENG's") && theirs.contains("(ALE)"), "{theirs}");
}

/// The widgets' live read asks for the current item and its children in one query. A child the tracker answers as
/// missing (GitHub: an error and a null alias; Linear: an error that nulls the whole answer) is left out and the others
/// are kept; the current item missing fails the read.
#[tokio::test]
async fn the_live_read_keeps_the_items_a_partial_answer_has() {
    use crate::relations::{Lifecycle, TrackerItemId, TrackerItemStatus};
    let issue = |status: &str| {
        json!({"url": "https://u", "projectItems": {"nodes": [
            {"project": {"number": 2, "owner": {"login": "o"}}, "status": {"name": status}, "phase": null}
        ]}})
    };
    // Issue #2 is gone; #1 is In Progress, #3 Done. Each alias answers by its number.
    let (url, seen) = graphql_server(move |_, body| {
        let query = body["query"].as_str().unwrap_or("");
        let mut repository = serde_json::Map::new();
        let mut errors = Vec::new();
        for (alias, number) in query
            .split(": issue(number: ")
            .zip(query.split(": issue(number: ").skip(1))
            .map(|(before, after)| {
                let alias = before.rsplit(' ').next().unwrap_or("").to_string();
                let number: u64 = after.split(')').next().unwrap_or("0").parse().unwrap_or(0);
                (alias, number)
            })
        {
            let value = match number {
                1 => issue("In Progress"),
                3 => issue("Done"),
                _ => {
                    errors.push(json!({"type": "NOT_FOUND", "path": ["repository", alias], "message": "Could not resolve to an Issue"}));
                    Value::Null
                }
            };
            repository.insert(alias, value);
        }
        (200, json!({"data": {"repository": repository}, "errors": errors}))
    })
    .await;
    let github = TrackerProvider::GitHub(Box::new(github_config(false)));
    let ids: Vec<TrackerItemId> = [
        "github:o/r#1",
        "github:o/r#2",
        "github:o/r#3",
        "github:other/r#4",
        "linear:issue:x",
    ]
    .iter()
    .map(|id| id.parse().unwrap())
    .collect();
    let states = live::item_states(&client(&url, "http://unused"), &github, &ids)
        .await
        .unwrap();
    let statuses: Vec<_> = states
        .iter()
        .map(|(id, s)| (id.to_string(), s.status.clone()))
        .collect();
    let lifecycle = |lifecycle| Some(TrackerItemStatus::Lifecycle { lifecycle });
    assert_eq!(
        statuses,
        [
            ("github:o/r#1".to_string(), lifecycle(Lifecycle::InProgress)),
            ("github:o/r#3".to_string(), lifecycle(Lifecycle::Done)),
        ]
    );
    {
        let seen = seen.lock().unwrap();
        let query = seen[0].1["query"].as_str().unwrap();
        assert_eq!(seen.len(), 1, "one query");
        assert!(
            query.contains("i0: issue(number: 1)") && query.contains("i2: issue(number: 3)"),
            "{query}"
        );
        assert!(
            !query.contains("i3:") && !query.contains("i4:"),
            "other repositories' and providers' items aren't asked"
        );
    }

    // The current item missing fails the read.
    let first = live::item_states(&client(&url, "http://unused"), &github, &ids[1..2]).await;
    assert!(matches!(first, Err(TrackerError::NotFound(_))), "{first:?}");

    // Linear nulls the whole answer for a missing issue: asked again without it.
    let (url, seen) = graphql_server(|_, body| {
        let query = body["query"].as_str().unwrap_or("");
        match query.contains("i1:") {
            true => (
                200,
                json!({"data": null, "errors": [{"path": ["i1"], "message": "Entity not found: Issue"}]}),
            ),
            false => (
                200,
                json!({"data": {"i0": {"url": "https://l", "state": {"name": "In Review"}}}}),
            ),
        }
    })
    .await;
    let linear = TrackerProvider::Linear(Box::new(linear_config()));
    let ids: Vec<TrackerItemId> = ["linear:issue:a", "linear:issue:gone"]
        .iter()
        .map(|id| id.parse().unwrap())
        .collect();
    let states = live::item_states(&client("http://unused", &url), &linear, &ids)
        .await
        .unwrap();
    assert_eq!(
        states
            .iter()
            .map(|(id, s)| (id.to_string(), s.status.clone()))
            .collect::<Vec<_>>(),
        [("linear:issue:a".to_string(), lifecycle(Lifecycle::InReview))]
    );
    assert_eq!(
        seen.lock().unwrap().len(),
        2,
        "asked, then asked again without the missing issue"
    );
}

/// The widgets' live read asks the forge, in one query under the tracker's repository, for each issue's timeline: a part
/// is a PR in the forge's repository whose body has the exact `Part of` line for it (`#N` in its own repository,
/// `owner/repo#N` from another), each once, finished ones first in the order they closed, then open ones. An issue the
/// forge can't see is left out.
#[tokio::test]
async fn the_live_read_finds_an_issues_part_prs() {
    use crate::{
        relations::{Repository, TrackerItemId},
        session::context::{Checks, PullState},
    };
    let pr = |number: u64, repository: &str, body: &str, state: &str, closed: Option<&str>| {
        json!({"source": {
            "__typename": "PullRequest", "number": number, "url": format!("https://github.com/{repository}/pull/{number}"),
            "title": format!("Part {number}"), "body": body, "state": state, "isDraft": false,
            "headRefName": format!("7-part-{number}"), "baseRefName": "main",
            "mergedAt": closed, "closedAt": closed, "repository": {"nameWithOwner": repository},
            "commits": {"nodes": [{"commit": {"statusCheckRollup": {"state": "SUCCESS"}}}]}
        }})
    };
    let (url, seen) = graphql_server(move |_, _| {
        let timeline = json!({"timelineItems": {"nodes": [
            // Open, so last.
            pr(13, "o/r", "Does c.\n\nPart of #7", "OPEN", None),
            // Merged after #11, so after it.
            pr(12, "O/R", "Does b.\r\n  Part of #7  ", "MERGED", Some("2026-12-02T00:00:00Z")),
            pr(11, "o/r", "Part of #7", "CLOSED", Some("2026-12-01T00:00:00Z")),
            // The same PR twice: once.
            pr(11, "o/r", "Part of #7", "CLOSED", Some("2026-12-01T00:00:00Z")),
            // Not parts: it closes the issue, names another, sits in another repository, or is an issue.
            pr(20, "o/r", "Closes #7", "MERGED", Some("2026-12-03T00:00:00Z")),
            pr(21, "o/r", "Part of #70", "OPEN", None),
            pr(22, "o/other", "Part of #7", "OPEN", None),
            pr(23, "o/r", "See: Part of #7", "OPEN", None),
            {"source": {"__typename": "Issue"}},
        ]}});
        (
            200,
            json!({
                "data": {"repository": {"i0": timeline, "i1": null}},
                "errors": [{"path": ["repository", "i1"], "message": "Could not resolve to an Issue"}]
            }),
        )
    })
    .await;
    let forge = Repository::try_from("o/r".to_string()).unwrap();
    let issues = live::Issues {
        repository: ("o".into(), "r".into()),
        items: vec!["github:o/r#7".parse().unwrap(), "github:o/r#8".parse().unwrap()],
    };
    let parts = live::issue_parts(&client(&url, "http://unused"), &forge, &issues)
        .await
        .unwrap();
    assert_eq!(parts.len(), 1, "the issue the forge can't see is left out");
    let (item, found) = &parts[0];
    assert_eq!(*item, "github:o/r#7".parse::<TrackerItemId>().unwrap());
    assert_eq!(
        found
            .iter()
            .map(|p| (p.number, p.state, p.title.as_str(), p.head.as_str(), p.target.as_str()))
            .collect::<Vec<_>>(),
        [
            (11, PullState::Closed, "Part 11", "7-part-11", "main"),
            (12, PullState::Merged, "Part 12", "7-part-12", "main"),
            (13, PullState::Open, "Part 13", "7-part-13", "main"),
        ]
    );
    assert!(
        found
            .iter()
            .all(|p| p.checks == Some(Checks::Passing) && p.repository == forge)
    );
    let query = seen.lock().unwrap()[0].1.clone();
    assert_eq!(
        query["variables"],
        json!({"owner": "o", "repo": "r"}),
        "the tracker's repository"
    );
    let text = query["query"].as_str().unwrap();
    assert!(
        text.contains("i0: issue(number: 7)") && text.contains("i1: issue(number: 8)"),
        "{text}"
    );
    assert!(text.contains("CROSS_REFERENCED_EVENT"), "{text}");

    // A tracker in another repository: its parts say `Part of owner/repo#N`.
    let (url, _) = graphql_server(move |_, _| {
        let timeline = json!({"timelineItems": {"nodes": [
            // The workflow writes the tracker's names as configured.
            pr(5, "o/r", "Part of Plan/Board#7", "OPEN", None),
            pr(6, "o/r", "Part of #7", "OPEN", None),
            // The line is matched exactly, as restore matches it.
            pr(7, "o/r", "Part of plan/board#7", "OPEN", None),
        ]}});
        (200, json!({"data": {"repository": {"i0": timeline}}}))
    })
    .await;
    let issues = live::Issues {
        repository: ("Plan".into(), "Board".into()),
        items: vec!["github:plan/board#7".parse().unwrap()],
    };
    let parts = live::issue_parts(&client(&url, "http://unused"), &forge, &issues)
        .await
        .unwrap();
    assert_eq!(
        parts[0].1.iter().map(|p| p.number).collect::<Vec<_>>(),
        [5],
        "only the cross-repository form"
    );
}
