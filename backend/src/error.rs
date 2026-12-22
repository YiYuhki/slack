use axum::{
    http::StatusCode,
    response::{IntoResponse, Response},
    Json,
};
use serde_json::json;

#[derive(Debug, thiserror::Error)]
pub enum AppError {
    #[error("{0}")]
    BadRequest(String),
    #[error("{0}")]
    Unauthorized(String),
    #[error("접근 권한이 없습니다")]
    Forbidden,
    #[error("찾을 수 없습니다")]
    NotFound,
    #[error("{0}")]
    Conflict(String),
    #[error("시도가 너무 많습니다. 잠시 후 다시 시도해 주세요")]
    TooMany,
    /// An allowance is used up.
    #[error("{0}")]
    Limit(String),
    /// A service this server depends on did not deliver.
    #[error("{0}")]
    Unavailable(String),
    #[error("서버 오류가 발생했습니다")]
    Internal(#[source] anyhow::Error),
}

pub type AppResult<T> = Result<T, AppError>;

pub fn bad(msg: &str) -> AppError {
    AppError::BadRequest(msg.into())
}

impl From<sqlx::Error> for AppError {
    fn from(e: sqlx::Error) -> Self {
        match &e {
            sqlx::Error::RowNotFound => Self::NotFound,
            sqlx::Error::Database(d) if d.is_unique_violation() => {
                Self::Conflict("이미 존재합니다".into())
            }
            // PostgreSQL cannot store NUL characters.
            sqlx::Error::Database(d) if d.code().is_some_and(|c| c == "22021") => {
                bad("사용할 수 없는 문자가 있습니다")
            }
            _ => Self::Internal(e.into()),
        }
    }
}

impl From<anyhow::Error> for AppError {
    fn from(e: anyhow::Error) -> Self {
        Self::Internal(e)
    }
}

impl From<std::io::Error> for AppError {
    fn from(e: std::io::Error) -> Self {
        Self::Internal(e.into())
    }
}

impl IntoResponse for AppError {
    fn into_response(self) -> Response {
        let status = match &self {
            Self::BadRequest(_) => StatusCode::BAD_REQUEST,
            Self::Unauthorized(_) => StatusCode::UNAUTHORIZED,
            Self::Forbidden => StatusCode::FORBIDDEN,
            Self::NotFound => StatusCode::NOT_FOUND,
            Self::Conflict(_) => StatusCode::CONFLICT,
            Self::TooMany | Self::Limit(_) => StatusCode::TOO_MANY_REQUESTS,
            Self::Unavailable(_) => StatusCode::SERVICE_UNAVAILABLE,
            Self::Internal(e) => {
                tracing::error!("internal error: {e:#}");
                StatusCode::INTERNAL_SERVER_ERROR
            }
        };
        (status, Json(json!({ "error": self.to_string() }))).into_response()
    }
}
