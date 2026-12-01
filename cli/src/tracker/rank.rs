//! Merging one round trip's pages: Linear returns Projects and issues as two server-sorted pages, merged here into one
//! list without reordering either. Each item comes with its Priority's rank (1 the most urgent; none when unset).

use super::Item;

/// By Priority (unset last), Projects before issues of the same Priority, each page's order kept within.
pub fn by_priority(
    projects: Vec<(Item, Option<usize>)>,
    issues: Vec<(Item, Option<usize>)>,
    limit: usize,
) -> Vec<Item> {
    let rank = |r: Option<usize>| r.unwrap_or(usize::MAX);
    merge(projects, issues, limit, |project, issue| {
        rank(project.1) <= rank(issue.1)
    })
}

/// Newest first, a Project first when both were created at once. ISO 8601 in UTC from one tracker sorts as text.
pub fn recent(projects: Vec<(Item, Option<usize>)>, issues: Vec<(Item, Option<usize>)>, limit: usize) -> Vec<Item> {
    merge(projects, issues, limit, |project, issue| {
        project.0.created_at >= issue.0.created_at
    })
}

/// The first `limit` of two sorted lists, taking from `projects` while `project_first` says its head goes first.
fn merge(
    projects: Vec<(Item, Option<usize>)>,
    issues: Vec<(Item, Option<usize>)>,
    limit: usize,
    project_first: impl Fn(&(Item, Option<usize>), &(Item, Option<usize>)) -> bool,
) -> Vec<Item> {
    let mut projects = projects.into_iter().peekable();
    let mut issues = issues.into_iter().peekable();
    let mut out = Vec::new();
    while out.len() < limit {
        let next = match (projects.peek(), issues.peek()) {
            (Some(p), Some(i)) => match project_first(p, i) {
                true => projects.next(),
                false => issues.next(),
            },
            (Some(_), None) => projects.next(),
            (None, Some(_)) => issues.next(),
            (None, None) => None,
        };
        match next {
            Some((item, _)) => out.push(item),
            None => break,
        }
    }
    out
}
