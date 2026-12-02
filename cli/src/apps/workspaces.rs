//! Workspaces the native apps can find and start sessions in: git checkouts under the configured roots (a root is a
//! tree of grouping folders with repositories at varying depth), listed as one tree.

use std::path::{Path, PathBuf};

use serde::Serialize;

use crate::config::{expand_home, home};

/// One node of the roots' tree.
#[derive(Debug, Clone, Serialize, PartialEq, Eq)]
#[serde(tag = "kind", rename_all = "snake_case")]
pub enum Node {
    /// A folder without `.git` that holds projects, somewhere below it.
    Group {
        name: String,
        path: PathBuf,
        children: Vec<Node>,
    },
    /// A project (a git checkout that isn't a worker): start sessions here.
    Workspace { name: String, path: PathBuf },
}

/// The roots' tree: every project under them, in their folders. `truncated` when the walk stopped at `MAX_FOLDERS`
/// (a root as wide as the home folder): what was found by then is listed.
#[derive(Debug, Clone, Serialize, PartialEq, Eq)]
pub struct Tree {
    pub roots: Vec<Node>,
    pub truncated: bool,
}

/// The most folders one walk reads: a root like `~` holds far more than projects.
const MAX_FOLDERS: usize = 20_000;

/// What a folder under a root is.
enum Kind {
    Workspace,
    Group,
    /// A worker, or a project's workers folder: not listed (a worker is chosen once the project is).
    Skipped,
}

#[derive(Debug, Clone, PartialEq, Eq, thiserror::Error)]
pub enum WorkspaceError {
    /// The config lists no roots (or none of them exists), so the apps can't browse or start sessions anywhere.
    #[error("no workspace roots configured: set `roots` in Piton's config.toml")]
    NoRoots,
    #[error("{0} isn't under a configured root")]
    OutsideRoots(PathBuf),
    #[error("{0} isn't a folder")]
    NotAFolder(PathBuf),
    #[error("{0} isn't a git checkout")]
    NotACheckout(PathBuf),
}

/// The configured roots, canonical; roots that don't exist are left out.
pub fn roots(configured: &[String]) -> Vec<PathBuf> {
    configured
        .iter()
        .filter_map(|r| std::fs::canonicalize(expand_home(r, &home())).ok())
        .filter(|p| p.is_dir())
        .collect()
}

/// `path` (canonical) is a root or inside one.
fn within(roots: &[PathBuf], path: &Path) -> bool {
    roots.iter().any(|root| path.starts_with(root))
}

/// Every project under the roots, in their folders: groups that hold none are left out, as are hidden folders, workers,
/// and the folders that hold a project's workers (`<repo>.workers`): sessions start in a project, and a worker is
/// chosen there. A checkout isn't descended into; symlinked folders aren't followed. In each folder, groups come first,
/// then projects, by name.
pub fn tree(roots: &[PathBuf]) -> Result<Tree, WorkspaceError> {
    if roots.is_empty() {
        return Err(WorkspaceError::NoRoots);
    }
    let mut budget = MAX_FOLDERS;
    let nodes = roots.iter().filter_map(|root| node(root, &mut budget)).collect();
    Ok(Tree {
        roots: nodes,
        truncated: budget == 0,
    })
}

/// `path` as a node with everything below it, or `None` when it holds no project. Each folder read spends one of
/// `budget`; at zero the walk stops where it is.
fn node(path: &Path, budget: &mut usize) -> Option<Node> {
    let name = name(path);
    match kind(path, &name) {
        Kind::Workspace => Some(Node::Workspace {
            name,
            path: path.into(),
        }),
        Kind::Skipped => None,
        Kind::Group => {
            if *budget == 0 {
                return None;
            }
            *budget -= 1;
            let mut folders: Vec<PathBuf> = std::fs::read_dir(path)
                .ok()?
                .flatten()
                .filter(|e| !e.file_name().to_string_lossy().starts_with('.'))
                // A symlink's file type isn't a folder: links aren't followed, so the walk can't loop.
                .filter(|e| e.file_type().map(|t| t.is_dir()).unwrap_or(false))
                .map(|e| e.path())
                .collect();
            folders.sort();
            let mut children: Vec<Node> = folders.iter().filter_map(|f| node(f, budget)).collect();
            children.sort_by_key(sort_key);
            (!children.is_empty()).then_some(Node::Group {
                name,
                path: path.into(),
                children,
            })
        }
    }
}

/// Checks that a native app may start a session in `path`: a checkout under a root. Returns it as given, so the launch
/// sees any symlink on it (a sandboxed launch refuses one that leads out of its checkout).
pub fn check_start(roots: &[PathBuf], path: &Path) -> Result<PathBuf, WorkspaceError> {
    if roots.is_empty() {
        return Err(WorkspaceError::NoRoots);
    }
    let canonical = std::fs::canonicalize(path).map_err(|_| WorkspaceError::NotAFolder(path.into()))?;
    if !within(roots, &canonical) {
        return Err(WorkspaceError::OutsideRoots(canonical));
    }
    if !canonical.join(".git").exists() {
        return Err(WorkspaceError::NotACheckout(canonical));
    }
    Ok(path.to_path_buf())
}

fn name(path: &Path) -> String {
    path.file_name()
        .map(|n| n.to_string_lossy().into_owned())
        .unwrap_or_else(|| path.display().to_string())
}

/// What the folder at `path` (named `name`) is.
fn kind(path: &Path, name: &str) -> Kind {
    if path.join(".git").exists() {
        return match crate::project::resolve(path).map(|w| w.relation) {
            Ok(crate::project::Relation::Worker { .. }) => Kind::Skipped,
            Ok(crate::project::Relation::Source) | Err(_) => Kind::Workspace,
        };
    }
    // `<repo>.workers` next to `<repo>`: only workers live there.
    let holds_workers = name
        .strip_suffix(crate::project::WORKERS_SUFFIX)
        .is_some_and(|repo| path.with_file_name(repo).join(".git").exists());
    match holds_workers {
        true => Kind::Skipped,
        false => Kind::Group,
    }
}

/// Groups first, then workspaces; by name.
fn sort_key(node: &Node) -> (u8, String) {
    match node {
        Node::Group { name, .. } => (0, name.to_lowercase()),
        Node::Workspace { name, .. } => (1, name.to_lowercase()),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn fixture() -> (tempfile::TempDir, PathBuf) {
        let dir = tempfile::tempdir().unwrap();
        let root = std::fs::canonicalize(dir.path()).unwrap().join("Projects");
        for p in [
            "personal/apps/app/.git",
            "personal/apps/app/src/deep/.git",
            "personal/libs/x/.git",
            "personal/empty/nothing",
            ".hidden/y/.git",
        ] {
            std::fs::create_dir_all(root.join(p)).unwrap();
        }
        (dir, root)
    }

    /// The tree as indented lines: `name/` for a group, `name` for a project.
    fn outline(nodes: &[Node], depth: usize, out: &mut Vec<String>) {
        for node in nodes {
            match node {
                Node::Group { name, children, .. } => {
                    out.push(format!("{}{name}/", "  ".repeat(depth)));
                    outline(children, depth + 1, out);
                }
                Node::Workspace { name, .. } => out.push(format!("{}{name}", "  ".repeat(depth))),
            }
        }
    }

    fn lines(tree: &Tree) -> Vec<String> {
        let mut out = vec![];
        outline(&tree.roots, 0, &mut out);
        out
    }

    #[test]
    fn lists_every_project_in_its_folders() {
        let (_dir, root) = fixture();
        let found = tree(std::slice::from_ref(&root)).unwrap();
        // Groups first, then projects; a checkout isn't descended into; hidden folders and groups without projects
        // are left out.
        assert_eq!(
            lines(&found),
            [
                "Projects/",
                "  personal/",
                "    apps/",
                "      app",
                "    libs/",
                "      x"
            ]
        );
        assert!(!found.truncated);
        let Node::Group { children, .. } = &found.roots[0] else {
            panic!("the root is a group")
        };
        let Node::Group { path, .. } = &children[0] else {
            panic!("personal is a group")
        };
        assert_eq!(path, &root.join("personal"));
    }

    #[test]
    fn workers_folders_are_hidden() {
        let (_dir, root) = fixture();
        std::fs::create_dir_all(root.join("personal/apps/app.workers/fix/.git")).unwrap();
        // A grouping folder that only looks like one (no repository beside it) stays.
        std::fs::create_dir_all(root.join("personal/apps/other.workers/z/.git")).unwrap();
        let found = tree(std::slice::from_ref(&root)).unwrap();
        assert!(lines(&found).contains(&"      other.workers/".to_string()));
        assert!(
            !lines(&found)
                .iter()
                .any(|l| l.contains("app.workers") || l.trim() == "fix")
        );
    }

    #[test]
    fn a_wide_root_is_cut_short() {
        let (_dir, root) = fixture();
        let mut budget = 2;
        let cut = node(&root, &mut budget);
        assert_eq!(budget, 0);
        // Projects and personal were read; nothing below them was, so no project was found.
        assert_eq!(cut, None);
    }

    #[test]
    fn refuses_outside_roots() {
        let (dir, root) = fixture();
        let roots = vec![root.clone()];
        let outside = std::fs::canonicalize(dir.path()).unwrap();
        assert!(matches!(
            check_start(&roots, &outside),
            Err(WorkspaceError::OutsideRoots(_))
        ));
        // `..` can't climb out: paths are canonicalized first.
        assert!(matches!(
            check_start(&roots, &root.join("personal/../..")),
            Err(WorkspaceError::OutsideRoots(_))
        ));
        assert!(matches!(
            check_start(&roots, &root.join("personal")),
            Err(WorkspaceError::NotACheckout(_))
        ));
        assert!(check_start(&roots, &root.join("personal/apps/app")).is_ok());
    }

    #[test]
    fn no_roots_refuses_everything() {
        let (_dir, root) = fixture();
        assert_eq!(tree(&[]), Err(WorkspaceError::NoRoots));
        assert_eq!(
            check_start(&[], &root.join("personal/apps/app")),
            Err(WorkspaceError::NoRoots)
        );
    }
}
