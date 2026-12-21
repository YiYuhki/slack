use axum::{extract::State, Json};
use rand::Rng;
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use uuid::Uuid;

use super::required;
use crate::{
    auth::{self, AuthUser},
    error::{bad, AppError, AppResult},
    AppState,
};

#[derive(Serialize, sqlx::FromRow)]
pub struct Me {
    id: Uuid,
    email: String,
    display_name: String,
    avatar_color: i32,
    status_emoji: String,
    status_text: String,
}

const ME: &str = "id, email, display_name, avatar_color, status_emoji, status_text";

#[derive(Deserialize)]
pub struct Register {
    email: String,
    password: String,
    display_name: String,
}

pub async fn register(
    State(st): State<AppState>,
    Json(req): Json<Register>,
) -> AppResult<Json<Value>> {
    let email = required(&req.email, 254, "이메일")?;
    if !email
        .split_once('@')
        .is_some_and(|(a, b)| !a.is_empty() && b.contains('.'))
    {
        return Err(bad("올바른 이메일 주소를 입력해 주세요"));
    }
    let name = required(&req.display_name, 80, "이름")?;
    let len = req.password.chars().count();
    if !(8..=128).contains(&len) {
        return Err(bad("비밀번호는 8~128자로 입력해 주세요"));
    }
    let hash = auth::hash_password(req.password).await?;
    let color: i32 = rand::thread_rng().gen_range(0..8);
    let me: Me = sqlx::query_as(&format!(
        "INSERT INTO users (email, password_hash, display_name, avatar_color)
         VALUES ($1, $2, $3, $4) RETURNING {ME}"
    ))
    .bind(email)
    .bind(hash)
    .bind(name)
    .bind(color)
    .fetch_one(&st.db)
    .await
    .map_err(|e| match AppError::from(e) {
        AppError::Conflict(_) => AppError::Conflict("이미 가입된 이메일입니다".into()),
        other => other,
    })?;
    Ok(Json(
        json!({ "token": auth::create_token(me.id, &st.jwt_secret)?, "user": me }),
    ))
}

#[derive(Deserialize)]
pub struct Login {
    email: String,
    password: String,
}

pub async fn login(State(st): State<AppState>, Json(req): Json<Login>) -> AppResult<Json<Value>> {
    let denied = || AppError::Unauthorized("이메일 또는 비밀번호가 올바르지 않습니다".into());
    let (id, hash): (Uuid, String) =
        sqlx::query_as("SELECT id, password_hash FROM users WHERE lower(email) = lower($1)")
            .bind(req.email.trim())
            .fetch_optional(&st.db)
            .await?
            .ok_or_else(denied)?;
    if !auth::verify_password(req.password, hash).await? {
        return Err(denied());
    }
    let me = load(&st, id).await?;
    Ok(Json(
        json!({ "token": auth::create_token(id, &st.jwt_secret)?, "user": me }),
    ))
}

async fn load(st: &AppState, id: Uuid) -> AppResult<Me> {
    Ok(
        sqlx::query_as(&format!("SELECT {ME} FROM users WHERE id = $1"))
            .bind(id)
            .fetch_one(&st.db)
            .await?,
    )
}

pub async fn me(State(st): State<AppState>, AuthUser(user): AuthUser) -> AppResult<Json<Me>> {
    Ok(Json(load(&st, user).await?))
}

#[derive(Deserialize)]
pub struct UpdateMe {
    display_name: String,
    status_emoji: String,
    status_text: String,
}

pub async fn update_me(
    State(st): State<AppState>,
    AuthUser(user): AuthUser,
    Json(req): Json<UpdateMe>,
) -> AppResult<Json<Me>> {
    let name = required(&req.display_name, 80, "이름")?;
    if req.status_text.chars().count() > 100 || req.status_emoji.chars().count() > 16 {
        return Err(bad("상태 메시지가 너무 깁니다"));
    }
    let me: Me = sqlx::query_as(&format!(
        "UPDATE users SET display_name = $2, status_emoji = $3, status_text = $4
         WHERE id = $1 RETURNING {ME}"
    ))
    .bind(user)
    .bind(name)
    .bind(req.status_emoji.trim())
    .bind(req.status_text.trim())
    .fetch_one(&st.db)
    .await?;
    st.emit_peers(user, json!({ "type": "members_changed" }))
        .await?;
    Ok(Json(me))
}
