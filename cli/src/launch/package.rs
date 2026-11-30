//! The pi package, and which of its parts a launch loads.
//!
//! The daemon decides what of Piton's pi package a session gets, from the workspace's configuration, and passes it on
//! pi's command line, so the package doesn't load through pi's own `packages` setting. The package ships with Piton
//! (`Piton.app/Contents/Resources/pi/`, beside the bundled binary); `[pi] package` in the host file overrides it, which
//! is how a development install points at its checkout's `pi/`.
//!
//! Each part is a pi package root with `extensions/` and `skills/` folders, loaded with one `--extension <root>`: the
//! package's own root (its general extensions and skills, declared by its `package.json`) and, when the workspace uses
//! workflows, `workflows/`.

use std::path::{Path, PathBuf};

use crate::config::{ConfigError, DaemonConfig, Workflows};

/// Where the bundled package sits relative to the binary: `Contents/MacOS/piton` → `Contents/Resources/pi`.
const BUNDLED: &str = "../Resources/pi";
/// The workflows' part, inside the package.
const WORKFLOWS: &str = "workflows";
/// What each part holds.
const PART_FOLDERS: [&str; 2] = ["extensions", "skills"];

/// Where the pi package is, decided from the host file and the running binary.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum PiPackage {
    /// `[pi] package`.
    Override(PathBuf),
    /// The copy bundled beside this binary.
    Bundled(PathBuf),
    /// Neither: `[pi] package` is unset and this binary has no bundled copy (looked for at `bundled`).
    Missing { bundled: Option<PathBuf> },
}

impl PiPackage {
    /// The package for `config`, with this binary at `exe` (`None`: unknown).
    pub fn locate(config: &DaemonConfig, exe: Option<&Path>) -> Self {
        if let Some(path) = &config.pi.package {
            return PiPackage::Override(path.clone());
        }
        let bundled = exe.and_then(Path::parent).map(|dir| normalize(&dir.join(BUNDLED)));
        match bundled {
            Some(path) if path.is_dir() => PiPackage::Bundled(path),
            Some(_) | None => PiPackage::Missing { bundled },
        }
    }

    /// The package for this daemon: `[pi] package`, else the copy beside the running binary.
    pub fn current(config: &DaemonConfig) -> Self {
        let exe = std::env::current_exe().and_then(std::fs::canonicalize).ok();
        Self::locate(config, exe.as_deref())
    }

    /// The package's folder, checked: it and its `workflows/` must each hold `extensions/` and `skills/`.
    pub fn folder(&self) -> Result<&Path, PackageError> {
        let (path, setting) = match self {
            PiPackage::Override(path) => (path, Setting::Override),
            PiPackage::Bundled(path) => (path, Setting::Bundled),
            PiPackage::Missing { bundled } => {
                return Err(PackageError::Missing {
                    bundled: bundled.clone(),
                });
            }
        };
        for part in [path.clone(), path.join(WORKFLOWS)] {
            for folder in PART_FOLDERS {
                if !part.join(folder).is_dir() {
                    return Err(PackageError::Invalid {
                        path: path.clone(),
                        setting,
                        missing: part.join(folder),
                    });
                }
            }
        }
        Ok(path)
    }
}

/// `a/b/../c` → `a/c`, without touching the file system (the binary's path is already canonical).
fn normalize(path: &Path) -> PathBuf {
    let mut out = PathBuf::new();
    for part in path.components() {
        match part {
            std::path::Component::ParentDir => {
                out.pop();
            }
            std::path::Component::CurDir => {}
            std::path::Component::Prefix(_) | std::path::Component::RootDir | std::path::Component::Normal(_) => {
                out.push(part)
            }
        }
    }
    out
}

/// Where a package folder came from, for the error.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Setting {
    Override,
    Bundled,
}

/// Why a launch can't load the pi package. Without it a session would run without the permissions extension and the
/// daemon's protected-file routing, so the launch is refused.
#[derive(Debug, Clone, PartialEq, Eq, thiserror::Error)]
pub enum PackageError {
    #[error(
        "the pi package wasn't found: set [pi] package in config.host.toml to its folder (a development install's \
         checkout `pi/`){}",
        bundled_note(.bundled)
    )]
    Missing { bundled: Option<PathBuf> },
    #[error("the pi package at {} ({}) isn't complete: {} is missing", .path.display(), setting_note(.setting), .missing.display())]
    Invalid {
        path: PathBuf,
        setting: Setting,
        missing: PathBuf,
    },
}

fn bundled_note(bundled: &Option<PathBuf>) -> String {
    match bundled {
        Some(path) => format!("; no copy is bundled at {}", path.display()),
        None => String::new(),
    }
}

fn setting_note(setting: &Setting) -> &'static str {
    match setting {
        Setting::Override => "[pi] package in config.host.toml",
        Setting::Bundled => "bundled with Piton",
    }
}

/// The pi package's parts one launch loads: the general part always, the workflows' when the workspace uses them.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PackageLoad {
    folder: PathBuf,
    workflows: bool,
}

impl PackageLoad {
    /// What a launch with `package` in a workspace whose `[workflows]` resolved to `workflows` loads. An unreadable
    /// `[workflows]` loads them: the package's workflow rule then reports the error, so a typo never silently drops
    /// them.
    pub fn decide(package: &PiPackage, workflows: &Result<Workflows, ConfigError>) -> Result<Self, PackageError> {
        let folder = package.folder()?.to_path_buf();
        let workflows = match workflows {
            Ok(Workflows::On) | Err(_) => true,
            Ok(Workflows::Off { .. }) => false,
        };
        Ok(Self { folder, workflows })
    }

    /// pi's arguments: `--extension <root>` for each part, which loads its extensions and skills.
    pub fn args(&self) -> Vec<String> {
        let mut roots = vec![self.folder.clone()];
        if self.workflows {
            roots.push(self.folder.join(WORKFLOWS));
        }
        roots
            .into_iter()
            .flat_map(|root| ["--extension".to_string(), root.to_string_lossy().into_owned()])
            .collect()
    }

    /// For tests of the command line: a package at `folder`, unchecked.
    #[cfg(test)]
    pub fn for_tests(folder: &str, workflows: bool) -> Self {
        Self {
            folder: folder.into(),
            workflows,
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn package(dir: &Path) -> PathBuf {
        let pi = dir.join("pi");
        for part in ["extensions", "skills", "workflows/extensions", "workflows/skills"] {
            std::fs::create_dir_all(pi.join(part)).unwrap();
        }
        pi
    }

    #[test]
    fn the_override_wins_then_the_bundled_copy() {
        let dir = tempfile::tempdir().unwrap();
        let app = dir.path().join("Piton.app/Contents");
        std::fs::create_dir_all(app.join("MacOS")).unwrap();
        let exe = app.join("MacOS/piton");
        let mut config = DaemonConfig::for_tests();
        assert_eq!(
            PiPackage::locate(&config, Some(&exe)),
            PiPackage::Missing {
                bundled: Some(app.join("Resources/pi"))
            }
        );
        std::fs::create_dir_all(app.join("Resources/pi")).unwrap();
        assert_eq!(
            PiPackage::locate(&config, Some(&exe)),
            PiPackage::Bundled(app.join("Resources/pi"))
        );
        config.pi.package = Some("/dev/pi".into());
        assert_eq!(
            PiPackage::locate(&config, Some(&exe)),
            PiPackage::Override("/dev/pi".into())
        );
        config.pi.package = None;
        assert_eq!(PiPackage::locate(&config, None), PiPackage::Missing { bundled: None });
    }

    #[test]
    fn a_launch_without_a_usable_package_is_refused() {
        let dir = tempfile::tempdir().unwrap();
        let on = Ok(Workflows::On);
        let missing = PiPackage::Missing { bundled: None };
        let error = PackageLoad::decide(&missing, &on).unwrap_err();
        assert!(error.to_string().contains("[pi] package"), "{error}");
        let partial = dir.path().join("partial");
        for part in ["extensions", "skills", "workflows/extensions"] {
            std::fs::create_dir_all(partial.join(part)).unwrap();
        }
        assert_eq!(
            PackageLoad::decide(&PiPackage::Override(partial.clone()), &on),
            Err(PackageError::Invalid {
                path: partial.clone(),
                setting: Setting::Override,
                missing: partial.join("workflows/skills"),
            })
        );
    }

    #[test]
    fn workflows_load_unless_turned_off() {
        let dir = tempfile::tempdir().unwrap();
        let pi = package(dir.path());
        let package = PiPackage::Override(pi.clone());
        let root = pi.to_string_lossy().into_owned();
        let workflows = pi.join("workflows").to_string_lossy().into_owned();
        let general = vec!["--extension".to_string(), root];
        let with_workflows = [general.clone(), vec!["--extension".into(), workflows]].concat();
        assert_eq!(
            PackageLoad::decide(&package, &Ok(Workflows::On)).unwrap().args(),
            with_workflows
        );
        let off = Ok(Workflows::Off {
            path: "/g/config.toml".into(),
        });
        assert_eq!(PackageLoad::decide(&package, &off).unwrap().args(), general);
        let unreadable = Err(ConfigError::invalid("/g/config.toml", "bad"));
        assert_eq!(
            PackageLoad::decide(&package, &unreadable).unwrap().args(),
            with_workflows
        );
    }
}
