//! Views a tool declares in its result: `details.view`, tagged by `type`, the convention in the pi package's
//! `extensions/__lib/tool-view.ts`. The core validates one into a [`ToolView`] it knows and sends it on the tool item, so
//! the apps draw it in place of the tool's kind. It keys on what the result declares, never on the tool's name: any tool
//! can declare a view the core knows. A view it doesn't know, or one that doesn't match, is no view.
//!
//! A `codemode` script carries its calls' views in its own result (`details.views`, by each call's id), as pi keeps no
//! nested call's result; each of the script's calls then shows its own.
//!
//! A tool's code, not the model, writes `details`, so a view is exactly what the tool built; the check here keeps a
//! client from ever receiving one that's malformed.

use serde::{Deserialize, Serialize};
use serde_json::Value;

/// A view the apps know, matched exhaustively.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "type", rename_all = "snake_case", deny_unknown_fields)]
pub enum ToolView {
    /// A review's validated report (the `review` tool's): its findings and signoff.
    Review {
        findings: Vec<ReviewFinding>,
        signoff: Signoff,
    },
}

/// One review finding. pi's fields are camelCase; the wire's are snake_case.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct ReviewFinding {
    pub id: String,
    pub title: String,
    pub severity: Severity,
    pub problem: String,
    #[serde(alias = "useCase")]
    pub use_case: String,
    pub impact: String,
    pub resolution: String,
    /// The decision only the user can make, when there is one.
    #[serde(alias = "userDecision", default, skip_serializing_if = "Option::is_none")]
    pub user_decision: Option<String>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Severity {
    Blocking,
    Note,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Signoff {
    Approved,
    Blocked,
}

impl ToolView {
    /// The view a result's `details` declares, when it's one the core knows and it matches.
    pub fn of(details: Option<&Value>) -> Option<ToolView> {
        Self::declared(details?.get("view")?)
    }

    /// A declared view, when it's one the core knows and it matches: a result's `view`, or a script's call's in its
    /// `views`.
    pub fn declared(view: &Value) -> Option<ToolView> {
        serde_json::from_value(view.clone()).ok()
    }
}

#[cfg(test)]
mod tests {
    use serde_json::json;

    use super::*;

    fn finding() -> Value {
        json!({"id": "F1", "title": "T", "severity": "blocking", "problem": "P", "useCase": "U", "impact": "I",
            "resolution": "R", "userDecision": null})
    }

    #[test]
    fn a_review_view_is_read_from_pi_and_sent_snake_case() {
        let details = json!({"view": {"type": "review", "findings": [finding()], "signoff": "blocked"}});
        let view = ToolView::of(Some(&details)).unwrap();
        let ToolView::Review { findings, signoff } = &view;
        assert_eq!(*signoff, Signoff::Blocked);
        assert_eq!(findings[0].severity, Severity::Blocking);
        assert_eq!(findings[0].user_decision, None);
        let wire = serde_json::to_value(&view).unwrap();
        assert_eq!(wire["type"], "review");
        assert_eq!(wire["findings"][0]["use_case"], "U");
        assert!(wire["findings"][0].get("user_decision").is_none());
        let mut decided = finding();
        decided["userDecision"] = json!("Pick one");
        let details = json!({"view": {"type": "review", "findings": [decided], "signoff": "blocked"}});
        let Some(ToolView::Review { findings, .. }) = ToolView::of(Some(&details)) else {
            panic!("review")
        };
        assert_eq!(findings[0].user_decision.as_deref(), Some("Pick one"));
    }

    #[test]
    fn anything_else_is_no_view() {
        let review = |findings: Value, signoff: &str| json!({"view": {"type": "review", "findings": findings, "signoff": signoff}});
        let mut bad_severity = finding();
        bad_severity["severity"] = json!("major");
        let mut missing = finding();
        missing.as_object_mut().unwrap().remove("impact");
        let mut extra = finding();
        extra["score"] = json!(3);
        for details in [
            json!({}),
            json!({"view": null}),
            json!({"view": {"type": "chart", "points": []}}),
            review(json!([bad_severity]), "blocked"),
            review(json!([missing]), "blocked"),
            review(json!([extra]), "blocked"),
            review(json!([]), "maybe"),
            json!({"view": {"type": "review", "findings": [], "signoff": "approved", "score": 3}}),
            json!({"calls": []}),
        ] {
            assert_eq!(ToolView::of(Some(&details)), None, "{details}");
        }
        assert_eq!(ToolView::of(None), None);
    }
}
