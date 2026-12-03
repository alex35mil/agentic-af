//! GraphQL over HTTPS for the tracker readers: one POST per query, the credential in the `Authorization` header, a
//! timeout per request. The daemon talks to the API directly (no proxy from the environment).

use std::time::Duration;

use serde_json::Value;

use super::credential::Secret;

/// How long one request may take.
pub const TIMEOUT: Duration = Duration::from_secs(20);

#[derive(Debug, thiserror::Error)]
pub enum HttpError {
    #[error("can't set up the HTTP client: {0}")]
    Client(String),
    #[error("request to {url} failed: {message}")]
    Request { url: String, message: String },
    #[error("{url} didn't answer within {}s", TIMEOUT.as_secs())]
    TimedOut { url: String },
    #[error("{url} refused the request (HTTP {status}): {message}")]
    Status { url: String, status: u16, message: String },
    #[error("{url} returned errors: {message}")]
    GraphQl { url: String, message: String },
    #[error("{url} returned an unexpected response: {message}")]
    Shape { url: String, message: String },
}

/// How the credential goes in the header.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Authorization {
    /// `Bearer <value>`: GitHub, and Linear OAuth tokens.
    Bearer,
    /// The value as is: Linear API keys.
    Key,
}

pub struct Client {
    http: reqwest::Client,
    secret: Secret,
    /// The API's GraphQL endpoint, by provider: the real ones, or a test server's.
    endpoints: Endpoints,
}

/// Where each provider's API is: the GraphQL endpoints, and GitHub's REST root (for the reads GraphQL has no field
/// for).
#[derive(Debug, Clone)]
pub struct Endpoints {
    pub github: String,
    pub github_rest: String,
    pub linear: String,
}

impl Default for Endpoints {
    fn default() -> Self {
        Self {
            github: format!("https://{}/graphql", super::github::HOST),
            github_rest: format!("https://{}", super::github::HOST),
            linear: format!("https://{}/graphql", super::linear::HOST),
        }
    }
}

/// A POST's outcome before GraphQL errors are read: Linear's key form is retried on 400 and 401.
#[derive(Debug)]
pub enum Posted {
    Ok(Value),
    Unauthorized { status: u16, message: String },
}

impl Client {
    pub fn new(secret: Secret, endpoints: Endpoints) -> Result<Self, HttpError> {
        let http = reqwest::Client::builder()
            .timeout(TIMEOUT)
            .no_proxy()
            .user_agent(concat!("piton/", env!("CARGO_PKG_VERSION")))
            .build()
            .map_err(|e| HttpError::Client(e.to_string()))?;
        Ok(Self {
            http,
            secret,
            endpoints,
        })
    }

    pub fn endpoints(&self) -> &Endpoints {
        &self.endpoints
    }

    /// POSTs `query` with `variables` to `url`; HTTP 400 and 401 come back as [`Posted::Unauthorized`] so the caller
    /// can try another header form. Every other failure, including GraphQL errors, is an error.
    pub async fn post(
        &self,
        url: &str,
        authorization: Authorization,
        query: &str,
        variables: Value,
    ) -> Result<Posted, HttpError> {
        let header = match authorization {
            Authorization::Bearer => format!("Bearer {}", self.secret.expose()),
            Authorization::Key => self.secret.expose().to_string(),
        };
        let response = self
            .http
            .post(url)
            .header(reqwest::header::AUTHORIZATION, header)
            .json(&serde_json::json!({"query": query, "variables": variables}))
            .send()
            .await
            .map_err(|e| match e.is_timeout() {
                true => HttpError::TimedOut { url: url.into() },
                // Without the URL's own text: reqwest's message names it again.
                false => HttpError::Request {
                    url: url.into(),
                    message: e.without_url().to_string(),
                },
            })?;
        let status = response.status().as_u16();
        let body: Value = match response.bytes().await {
            Ok(bytes) => serde_json::from_slice(&bytes).unwrap_or_else(|_| Value::String(text_of(&bytes))),
            Err(e) => {
                return Err(match e.is_timeout() {
                    true => HttpError::TimedOut { url: url.into() },
                    false => HttpError::Request {
                        url: url.into(),
                        message: e.without_url().to_string(),
                    },
                });
            }
        };
        read(url, status, body)
    }

    /// Like [`Client::post`], with an unauthorized reply as an error: the `data` of a successful response.
    pub async fn data(
        &self,
        url: &str,
        authorization: Authorization,
        query: &str,
        variables: Value,
    ) -> Result<Value, HttpError> {
        match self.post(url, authorization, query, variables).await? {
            Posted::Ok(data) => Ok(data),
            Posted::Unauthorized { status, message } => Err(HttpError::Status {
                url: url.into(),
                status,
                message,
            }),
        }
    }
}

impl Client {
    /// GETs `path` under GitHub's REST root with the credential as `Bearer`: its JSON, or `None` for a 404 (nothing
    /// there, or not visible to the credential).
    pub async fn github_get(&self, path: &str) -> Result<Option<Value>, HttpError> {
        let url = format!("{}{path}", self.endpoints.github_rest);
        let response = self
            .http
            .get(&url)
            .header(
                reqwest::header::AUTHORIZATION,
                format!("Bearer {}", self.secret.expose()),
            )
            .header(reqwest::header::ACCEPT, "application/vnd.github+json")
            .send()
            .await
            .map_err(|e| match e.is_timeout() {
                true => HttpError::TimedOut { url: url.clone() },
                false => HttpError::Request {
                    url: url.clone(),
                    message: e.without_url().to_string(),
                },
            })?;
        let status = response.status().as_u16();
        let bytes = response.bytes().await.map_err(|e| HttpError::Request {
            url: url.clone(),
            message: e.without_url().to_string(),
        })?;
        let body: Value = serde_json::from_slice(&bytes).unwrap_or_else(|_| Value::String(text_of(&bytes)));
        match status {
            200 => Ok(Some(body)),
            404 => Ok(None),
            _ => Err(HttpError::Status {
                url,
                status,
                message: errors(&body),
            }),
        }
    }
}

fn text_of(bytes: &[u8]) -> String {
    let text = String::from_utf8_lossy(bytes);
    text.chars().take(300).collect()
}

/// A GraphQL response's `data`, or why there's none.
fn read(url: &str, status: u16, body: Value) -> Result<Posted, HttpError> {
    let message = errors(&body);
    match status {
        400 | 401 => return Ok(Posted::Unauthorized { status, message }),
        200 => {}
        _ => {
            return Err(HttpError::Status {
                url: url.into(),
                status,
                message,
            });
        }
    }
    if body
        .get("errors")
        .is_some_and(|e| e.as_array().is_some_and(|a| !a.is_empty()))
    {
        return Err(HttpError::GraphQl {
            url: url.into(),
            message,
        });
    }
    match body.get("data") {
        Some(data @ Value::Object(_)) => Ok(Posted::Ok(data.clone())),
        Some(_) | None => Err(HttpError::Shape {
            url: url.into(),
            message: "no data".into(),
        }),
    }
}

/// The error messages of a response, or its body's start.
fn errors(body: &Value) -> String {
    let messages: Vec<String> = body
        .get("errors")
        .and_then(Value::as_array)
        .map(|errors| {
            errors
                .iter()
                .map(|e| match e.get("message").and_then(Value::as_str) {
                    Some(m) => m.to_string(),
                    None => e.to_string(),
                })
                .collect()
        })
        .unwrap_or_default();
    match (messages.is_empty(), body) {
        (false, _) => messages.join("; "),
        (true, Value::String(text)) => text.clone(),
        (true, other) => other
            .get("message")
            .and_then(Value::as_str)
            .map_or_else(|| other.to_string().chars().take(300).collect(), str::to_string),
    }
}

/// A field of `value` along `path`, or a shape error naming the path.
pub fn at<'a>(url: &str, value: &'a Value, path: &[&str]) -> Result<&'a Value, HttpError> {
    let mut current = value;
    for key in path {
        current = current
            .get(key)
            .filter(|v| !v.is_null())
            .ok_or_else(|| HttpError::Shape {
                url: url.into(),
                message: format!("no {}", path.join(".")),
            })?;
    }
    Ok(current)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn reads_responses() {
        let url = "https://api.example.com/graphql";
        assert!(matches!(
            read(url, 200, serde_json::json!({"data": {"x": 1}})),
            Ok(Posted::Ok(data)) if data["x"] == 1
        ));
        let failed = read(
            url,
            200,
            serde_json::json!({"data": null, "errors": [{"message": "bad field"}]}),
        );
        assert!(
            matches!(&failed, Err(HttpError::GraphQl { message, .. }) if message == "bad field"),
            "{failed:?}"
        );
        assert!(matches!(
            read(url, 401, serde_json::json!({"message": "Bad credentials"})),
            Ok(Posted::Unauthorized { status: 401, message }) if message == "Bad credentials"
        ));
        assert!(matches!(
            read(url, 502, Value::String("bad gateway".into())),
            Err(HttpError::Status { status: 502, message, .. }) if message == "bad gateway"
        ));
        assert!(matches!(
            read(url, 200, serde_json::json!({})),
            Err(HttpError::Shape { .. })
        ));
    }

    #[test]
    fn paths_name_what_is_missing() {
        let value = serde_json::json!({"a": {"b": null}});
        let error = at("u", &value, &["a", "b"]).unwrap_err();
        assert_eq!(error.to_string(), "u returned an unexpected response: no a.b");
    }
}
