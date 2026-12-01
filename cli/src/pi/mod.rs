//! What Piton knows about pi itself, read from pi's installation and its files, and the one-off runs it makes with it.
//!
//! - [`catalog`]: the providers and hosts pi reaches, and the models it discovered.
//! - [`providers`]: which model a pattern names and which extension provides it.
//! - [`sessions`]: pi's own session files: where pi keeps a workspace's, and a summary of each.
//! - [`title`]: a session's title from its first prompt.

pub mod catalog;
pub mod providers;
pub mod sessions;
pub mod title;
