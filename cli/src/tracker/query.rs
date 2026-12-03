//! What a search's text asks for: words, or a pasted link to one item. Each provider reads its own reference syntax
//! (`#12`, `ENG-12`) from the words, as a bare reference can be ordinary text for the other one (`UTF-8`); a link
//! names its provider by its host, so it's read here once.

/// A search's text.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Query<'a> {
    /// Words, or a provider's reference.
    Text(&'a str),
    /// A link to one item.
    Link(Link),
}

/// A link to one item, as a tracker's or forge's web page has it.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Link {
    /// An issue or pull request on GitHub: `github.com/<owner>/<repo>/issues/<n>`, `…/pull/<n>`, or a Project's item
    /// pane (`?issue=<owner>|<repo>|<n>`, which doesn't say which of the two it is).
    GitHub {
        /// `owner/repo`.
        repository: String,
        number: u64,
        kind: GitHubKind,
    },
    /// A GitHub Project item's pane by the board item's ID (`…/projects/<n>/…?pane=issue&itemId=<id>`, as the board's
    /// own links have it): which issue or pull request it is takes a read of the board.
    GitHubBoardItem(BoardItem),
    /// `linear.app/<workspace>/issue/<ENG-12>/<slug>`: the identifier, uppercase.
    LinearIssue(String),
    /// `linear.app/<workspace>/project/<slug>-<slug id>`: the slug ID, which Linear's `project(id:)` accepts.
    LinearProject(String),
}

/// A board item named by its board (`users` or `orgs`, the owner's login, the Project's number) and its numeric ID.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct BoardItem {
    pub owner_type: crate::config::tables::tracker::OwnerType,
    pub owner: String,
    pub project: u64,
    pub item_id: u64,
}

impl BoardItem {
    /// Whether it's on the configured board (owners compare ignoring case, as GitHub's logins do).
    pub fn on(&self, board: &crate::config::tables::tracker::GitHubProject) -> bool {
        self.owner_type == board.owner_type
            && self.owner.eq_ignore_ascii_case(board.owner.as_str())
            && self.project == board.number.get()
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum GitHubKind {
    Issue,
    PullRequest,
    /// A Project item pane: either.
    Either,
}

impl Link {
    /// The text a reply names the item by.
    pub fn describe(&self) -> String {
        match self {
            Link::GitHub { repository, number, .. } => format!("{repository}#{number}"),
            Link::GitHubBoardItem(item) => {
                format!("item {} on {}'s Project {}", item.item_id, item.owner, item.project)
            }
            Link::LinearIssue(identifier) => identifier.clone(),
            Link::LinearProject(slug) => format!("Linear Project {slug}"),
        }
    }
}

/// Reads `text` (trimmed): a link it recognizes, else words.
pub fn parse(text: &str) -> Query<'_> {
    let text = text.trim();
    match link(text) {
        Some(link) => Query::Link(link),
        None => Query::Text(text),
    }
}

fn link(text: &str) -> Option<Link> {
    let rest = text
        .strip_prefix("https://")
        .or_else(|| text.strip_prefix("http://"))
        .unwrap_or(text);
    let rest = rest.strip_prefix("www.").unwrap_or(rest);
    let (location, query) = match rest.split_once('?') {
        Some((location, query)) => (location, Some(query.split('#').next().unwrap_or(query))),
        None => (rest.split('#').next().unwrap_or(rest), None),
    };
    let mut parts = location.split('/').filter(|p| !p.is_empty());
    match parts.next()? {
        "github.com" => github(&parts.collect::<Vec<_>>(), query),
        "linear.app" => linear(&parts.collect::<Vec<_>>()),
        _ => None,
    }
}

fn github(parts: &[&str], query: Option<&str>) -> Option<Link> {
    match parts {
        // A Project view with an item's pane open: the item rides in `issue=` (its repository and number) or
        // `itemId=` (the board item, as the board's own links have it).
        [owners @ ("orgs" | "users"), owner, "projects", project, ..] => {
            // `issue=` names the item outright, so it wins when both are there.
            let pairs: Vec<&str> = query?.split('&').collect();
            let Some(value) = pairs.iter().find_map(|pair| pair.strip_prefix("issue=")) else {
                let id = pairs.iter().find_map(|pair| pair.strip_prefix("itemId="))?;
                return Some(Link::GitHubBoardItem(BoardItem {
                    owner_type: match *owners {
                        "orgs" => crate::config::tables::tracker::OwnerType::Org,
                        _ => crate::config::tables::tracker::OwnerType::User,
                    },
                    owner: (*owner).to_string(),
                    project: project.parse().ok()?,
                    item_id: id.parse().ok()?,
                }));
            };
            let decoded = value.replace("%7C", "|").replace("%7c", "|");
            let mut fields = decoded.split('|');
            let (owner, repo, number) = (fields.next()?, fields.next()?, fields.next()?);
            (fields.next().is_none() && !owner.is_empty() && !repo.is_empty()).then_some(())?;
            Some(Link::GitHub {
                repository: format!("{owner}/{repo}"),
                number: number.parse().ok()?,
                kind: GitHubKind::Either,
            })
        }
        [owner, repo, kind @ ("issues" | "pull"), number, ..] => Some(Link::GitHub {
            repository: format!("{owner}/{repo}"),
            number: number.parse().ok()?,
            kind: match *kind {
                "issues" => GitHubKind::Issue,
                _ => GitHubKind::PullRequest,
            },
        }),
        _ => None,
    }
}

fn linear(parts: &[&str]) -> Option<Link> {
    match parts {
        [_, "issue", identifier, ..] => super::linear::reference(identifier).map(Link::LinearIssue),
        [_, "project", slug, ..] => {
            let id = slug.rsplit('-').next()?;
            (!id.is_empty() && id.bytes().all(|b| b.is_ascii_hexdigit())).then(|| Link::LinearProject(id.into()))
        }
        _ => None,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn gh(repository: &str, number: u64, kind: GitHubKind) -> Query<'static> {
        Query::Link(Link::GitHub {
            repository: repository.into(),
            number,
            kind,
        })
    }

    #[test]
    fn github_links() {
        assert_eq!(
            parse("https://github.com/alex35mil/Piton/issues/497"),
            gh("alex35mil/Piton", 497, GitHubKind::Issue)
        );
        assert_eq!(
            parse(" github.com/alex35mil/Piton/pull/510/files#diff-1 "),
            gh("alex35mil/Piton", 510, GitHubKind::PullRequest)
        );
        assert_eq!(
            parse(
                "https://github.com/users/alex35mil/projects/2/views/1?pane=issue&itemId=9&issue=alex35mil%7CPiton%7C497"
            ),
            gh("alex35mil/Piton", 497, GitHubKind::Either)
        );
        // The board's own link: the item's ID only.
        assert_eq!(
            parse("https://github.com/users/alex35mil/projects/2/views/1?pane=issue&itemId=327373390"),
            Query::Link(Link::GitHubBoardItem(BoardItem {
                owner_type: crate::config::tables::tracker::OwnerType::User,
                owner: "alex35mil".into(),
                project: 2,
                item_id: 327373390,
            }))
        );
        // A Project view without an item open, and other pages, are words.
        assert_eq!(
            parse("https://github.com/users/alex35mil/projects/2"),
            Query::Text("https://github.com/users/alex35mil/projects/2")
        );
        assert_eq!(
            parse("https://github.com/alex35mil/Piton"),
            Query::Text("https://github.com/alex35mil/Piton")
        );
    }

    #[test]
    fn linear_links() {
        assert_eq!(
            parse("https://linear.app/acme/issue/eng-12/fix-login"),
            Query::Link(Link::LinearIssue("ENG-12".into()))
        );
        assert_eq!(
            parse("https://linear.app/alex35mil/project/gig-01m3s2h283-workflow-probes-262d3431f23a/overview"),
            Query::Link(Link::LinearProject("262d3431f23a".into()))
        );
    }

    #[test]
    fn words_stay_words() {
        assert_eq!(parse("  fix login "), Query::Text("fix login"));
        assert_eq!(parse("#12"), Query::Text("#12"));
        assert_eq!(parse("UTF-8"), Query::Text("UTF-8"));
        assert_eq!(
            parse("https://example.com/issues/1"),
            Query::Text("https://example.com/issues/1")
        );
    }
}
