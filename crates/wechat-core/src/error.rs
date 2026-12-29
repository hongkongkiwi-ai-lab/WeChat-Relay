use serde_json::{Map, Value};
use thiserror::Error;
use wechat_protocol::ToolResponse;

#[derive(Debug, Error)]
#[error("{message}")]
pub struct WeChatError {
    pub error_code: String,
    pub message: String,
    pub hint: Option<String>,
    pub extra: Map<String, Value>,
}

impl WeChatError {
    pub fn new(error_code: impl Into<String>, message: impl Into<String>) -> Self {
        Self {
            error_code: error_code.into(),
            message: message.into(),
            hint: None,
            extra: Map::new(),
        }
    }

    pub fn with_hint(mut self, hint: impl Into<String>) -> Self {
        self.hint = Some(hint.into());
        self
    }

    pub fn with_extra(mut self, key: impl Into<String>, value: Value) -> Self {
        self.extra.insert(key.into(), value);
        self
    }

    pub fn to_response(&self) -> ToolResponse {
        let mut resp = ToolResponse::err(self.error_code.clone(), self.message.clone());
        if let Some(h) = &self.hint {
            resp = resp.with_hint(h.clone());
        }
        for (k, v) in &self.extra {
            resp = resp.with_field(k.clone(), v.clone());
        }
        resp
    }
}

pub type Result<T> = std::result::Result<T, WeChatError>;
