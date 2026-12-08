//! The session list's groups: sessions whose work item is an Epic's Task or a parent Task's subtask, under that parent,
//! with the parent's own session when it has one. The daemon decides them from the workflow's records
//! (`project::work_parents`) and sends them with the list; the apps draw what it sends.
//!
//! Groups are a tree that mirrors the work: an Epic's group holds its Tasks' sessions, and a parent Task under it is a
//! group of its own nested in the Epic's (its own session on top, its subtasks' sessions inside). Subtasks are leaves,
//! so the tree is at most two levels deep, but the model doesn't depend on it.
//!
//! - Every session appears once: as a group's own session, or as a child of its nearest parent.
//! - A parent's own session is its latest session for the parent's item (live first, then the newest).
//! - A group exists only when it holds another session: a parent with only its own session is an ordinary card (or an
//!   ordinary child of its own parent).
//! - Groups never cross projects: a parent's records are its source checkout's.

use std::collections::BTreeMap;

use serde::Serialize;

use super::{SessionEntry, SessionKey};
use crate::project::{ParentKind, ParentRecord, same_item};

/// One group of the session list.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct SessionGroup {
    pub parent: GroupParent,
    /// The parent's own session, drawn as the group's top card; absent when the parent has none.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub session: Option<SessionKey>,
    /// What it holds: its children's sessions, and its child parents' groups (a parent Task under an Epic).
    pub children: Vec<GroupChild>,
}

/// One thing a group holds.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(tag = "kind", rename_all = "snake_case")]
pub enum GroupChild {
    Session { session: SessionKey },
    Group { group: Box<SessionGroup> },
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct GroupParent {
    pub id: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub reference: Option<String>,
    pub title: String,
    pub kind: ParentKind,
}

/// The top-level groups of `sessions`, from each project's parents (`parents` by source checkout).
pub fn groups(
    sessions: &[SessionEntry],
    parents: &BTreeMap<std::path::PathBuf, Vec<ParentRecord>>,
) -> Vec<SessionGroup> {
    let mut groups = Vec::new();
    for (project, records) in parents {
        let mut here: Vec<&SessionEntry> = sessions.iter().filter(|s| &s.project == project).collect();
        here.sort_by_key(|s| s.key);
        let tree = Tree {
            records,
            sessions: &here,
        };
        // The top: parents that no other parent lists as a child.
        for parent in records.iter().filter(|p| tree.parent_of(&p.item_id).is_none()) {
            if let Some(group) = tree.group(parent) {
                groups.push(group);
            }
        }
    }
    groups
}

/// One project's parents and sessions.
struct Tree<'a> {
    records: &'a [ParentRecord],
    sessions: &'a [&'a SessionEntry],
}

impl Tree<'_> {
    /// The nearest parent listing `item` as a child: a parent Task over its Epic.
    fn parent_of(&self, item: &str) -> Option<&ParentRecord> {
        self.records
            .iter()
            .filter(|p| !same_item(&p.item_id, item))
            .filter(|p| p.children.iter().any(|child| same_item(child, item)))
            .min_by_key(|p| match p.kind {
                ParentKind::Task => 0,
                ParentKind::Epic => 1,
            })
    }

    /// The record of the parent that is `item`, when it's one.
    fn record_of(&self, item: &str) -> Option<&ParentRecord> {
        self.records.iter().find(|p| same_item(&p.item_id, item))
    }

    /// `parent`'s own session: its latest for the parent's item, live first.
    fn own_session(&self, parent: &ParentRecord) -> Option<SessionKey> {
        self.sessions
            .iter()
            .filter(|s| {
                s.item
                    .as_ref()
                    .is_some_and(|item| same_item(&item.id.to_string(), &parent.item_id))
            })
            .max_by_key(|s| (is_live(s), s.key))
            .map(|s| s.key)
    }

    /// `parent`'s group, or `None` when it holds no session but its own.
    fn group(&self, parent: &ParentRecord) -> Option<SessionGroup> {
        let own = self.own_session(parent);
        let mut children = Vec::new();
        let mut nested = std::collections::BTreeSet::new();
        for session in self.sessions {
            let Some(item) = session.item.as_ref().map(|item| item.id.to_string()) else {
                continue;
            };
            if Some(session.key) == own {
                continue;
            }
            match self.parent_of(&item) {
                Some(nearest) if same_item(&nearest.item_id, &parent.item_id) => {}
                Some(_) | None => continue,
            }
            match self.record_of(&item) {
                // A child that is a parent itself: its group, nested here, once; or, holding nothing but its own
                // session, that session as an ordinary child.
                Some(child_parent) => {
                    if !nested.insert(child_parent.item_id.clone()) {
                        continue;
                    }
                    match self.group(child_parent) {
                        Some(group) => children.push(GroupChild::Group { group: Box::new(group) }),
                        None => {
                            if let Some(key) = self.own_session(child_parent) {
                                children.push(GroupChild::Session { session: key });
                            }
                        }
                    }
                }
                None => children.push(GroupChild::Session { session: session.key }),
            }
        }
        // A child parent with no session of its own but sessions under it: its group still nests here.
        for child_parent in self.records.iter().filter(|p| {
            !nested.contains(&p.item_id)
                && self
                    .parent_of(&p.item_id)
                    .is_some_and(|nearest| same_item(&nearest.item_id, &parent.item_id))
        }) {
            if let Some(group) = self.group(child_parent) {
                children.push(GroupChild::Group { group: Box::new(group) });
            }
        }
        if children.is_empty() {
            return None;
        }
        Some(SessionGroup {
            parent: GroupParent {
                id: parent.item_id.clone(),
                reference: parent.reference.clone(),
                title: parent.title.clone(),
                kind: parent.kind,
            },
            session: own,
            children,
        })
    }
}

fn is_live(session: &SessionEntry) -> bool {
    match session.state {
        super::record::ListedState::Live { .. } => true,
        super::record::ListedState::Creating { .. }
        | super::record::ListedState::Failed { .. }
        | super::record::ListedState::Stopped => false,
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{
        relations::TrackerItem,
        session::{
            Lifecycle, Placement, Record,
            lifecycle::{Run, Step},
        },
    };

    fn session(key: SessionKey, project: &str, item: Option<&str>) -> SessionEntry {
        let record = Record {
            key,
            project: project.into(),
            mode: crate::launch::LaunchMode::Sandbox,
            title: None,
            item: item.map(|id| TrackerItem {
                id: id.parse().unwrap(),
                reference: None,
                title: "t".into(),
                url: None,
            }),
            placement: Placement::Source {
                lifecycle: Lifecycle::Creating {
                    run: Run::first(Default::default()),
                    step: Step::Launch,
                },
            },
            created_at: 0,
            updated_at: 0,
            message_at: None,
        };
        SessionEntry::of(&record, None, None).unwrap()
    }

    fn parent(id: &str, kind: ParentKind, children: &[&str]) -> ParentRecord {
        ParentRecord {
            item_id: id.into(),
            reference: Some(format!("#{}", id.rsplit('#').next().unwrap())),
            title: format!("parent {id}"),
            kind,
            children: children.iter().map(|c| c.to_string()).collect(),
        }
    }

    fn app(records: Vec<ParentRecord>) -> BTreeMap<std::path::PathBuf, Vec<ParentRecord>> {
        BTreeMap::from([(std::path::PathBuf::from("/p/app"), records)])
    }

    /// Every session key in a group, own and nested, in order.
    fn keys(group: &SessionGroup) -> Vec<SessionKey> {
        let mut out: Vec<SessionKey> = group.session.into_iter().collect();
        for child in &group.children {
            match child {
                GroupChild::Session { session } => out.push(*session),
                GroupChild::Group { group } => out.extend(keys(group)),
            }
        }
        out
    }

    /// Epic #10 with Tasks #11 and #12, and #20, a parent Task with subtask #21 (the Epic's records list it as a
    /// planned Task too). The parent Task's group nests in the Epic's, with its own session on top; every session
    /// appears once. Another project's sessions and a session with no item stay out; #30 has no child session.
    #[test]
    fn a_parent_task_nests_in_its_epic_and_every_session_appears_once() {
        let sessions = [
            session(1, "/p/app", Some("github:me/app#10")),
            session(2, "/p/app", Some("github:me/app#11")),
            session(3, "/p/app", Some("github:ME/App#12")),
            session(4, "/p/app", Some("github:me/app#20")),
            session(5, "/p/app", Some("github:me/app#21")),
            session(6, "/p/app", None),
            session(7, "/p/other", Some("github:me/app#11")),
            session(8, "/p/app", Some("github:me/app#10")),
        ];
        let groups = groups(
            &sessions,
            &app(vec![
                parent(
                    "github:me/app#10",
                    ParentKind::Epic,
                    &[
                        "github:me/app#11",
                        "github:me/app#12",
                        "github:me/app#20",
                        "github:me/app#21",
                    ],
                ),
                parent("github:me/app#20", ParentKind::Task, &["github:me/app#21"]),
                parent("github:me/app#30", ParentKind::Epic, &["github:me/app#31"]),
            ]),
        );
        assert_eq!(
            groups.len(),
            1,
            "one top-level group: the parent Task is inside the Epic; #30 holds nothing"
        );
        let epic = &groups[0];
        assert_eq!(epic.session, Some(8), "the Epic's newest session");
        assert_eq!(
            epic.children,
            [
                GroupChild::Session { session: 2 },
                GroupChild::Session { session: 3 },
                GroupChild::Group {
                    group: Box::new(SessionGroup {
                        parent: GroupParent {
                            id: "github:me/app#20".into(),
                            reference: Some("#20".into()),
                            title: "parent github:me/app#20".into(),
                            kind: ParentKind::Task,
                        },
                        session: Some(4),
                        children: vec![GroupChild::Session { session: 5 }],
                    })
                },
            ]
        );
        let mut all = keys(epic);
        all.sort();
        assert_eq!(
            all,
            [2, 3, 4, 5, 8],
            "each once; session 1, the Epic's older session, is a card of its own"
        );
    }

    /// A parent Task under an Epic with no subtask session is an ordinary child of the Epic; one with subtask sessions
    /// but no session of its own still nests, as a header.
    #[test]
    fn a_parent_task_without_children_or_own_session() {
        let records = || {
            app(vec![
                parent(
                    "github:me/app#10",
                    ParentKind::Epic,
                    &["github:me/app#20", "github:me/app#11"],
                ),
                parent("github:me/app#20", ParentKind::Task, &["github:me/app#21"]),
            ])
        };
        let only_task = groups(
            &[
                session(4, "/p/app", Some("github:me/app#20")),
                session(2, "/p/app", Some("github:me/app#11")),
            ],
            &records(),
        );
        assert_eq!(
            only_task[0].children,
            [GroupChild::Session { session: 2 }, GroupChild::Session { session: 4 }]
        );
        let only_subtask = groups(&[session(5, "/p/app", Some("github:me/app#21"))], &records());
        assert_eq!(only_task.len(), 1);
        match &only_subtask[0].children[..] {
            [GroupChild::Group { group }] => {
                assert_eq!(group.session, None);
                assert_eq!(group.children, [GroupChild::Session { session: 5 }]);
            }
            other => panic!("expected the parent Task's group, got {other:?}"),
        }
    }

    #[test]
    fn the_wire_shape() {
        let groups = groups(
            &[session(2, "/p/app", Some("github:me/app#11"))],
            &app(vec![parent(
                "github:me/app#10",
                ParentKind::Epic,
                &["github:me/app#11"],
            )]),
        );
        assert_eq!(
            serde_json::to_value(&groups[0]).unwrap(),
            serde_json::json!({"parent": {"id": "github:me/app#10", "reference": "#10",
                "title": "parent github:me/app#10", "kind": "epic"},
                "children": [{"kind": "session", "session": 2}]})
        );
    }
}
