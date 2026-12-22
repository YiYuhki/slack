//! Accounts: sign-up, sign-in (password, email code, Google), profile and devices.
use axum::{
    extract::{Path, Query, State},
    http::StatusCode,
    response::Html,
    Json,
};
use chrono::{DateTime, Utc};
use lettre::{AsyncTransport, Message as Email};
use rand::{distributions::Alphanumeric, Rng};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use sqlx::PgConnection;
use uuid::Uuid;

use super::{calls, files, messages::limit_writes, required, workspaces};
use crate::{
    auth::{self, throttle, AuthUser, Claims, ClientIp},
    error::{bad, AppError, AppResult},
    AppState,
};

#[derive(Serialize, sqlx::FromRow)]
pub struct Me {
    id: Uuid,
    email: String,
    display_name: String,
    avatar_color: i32,
    avatar_file: Option<Uuid>,
    status_emoji: String,
    status_text: String,
    quiet_start: Option<i32>,
    quiet_end: Option<i32>,
    snooze_until: Option<DateTime<Utc>>,
    /// False for accounts that only sign in with Google.
    has_password: bool,
}

const ME: &str = "id, email, display_name, avatar_color, avatar_file, status_emoji, status_text,
    quiet_start, quiet_end, snooze_until, password_hash <> '' AS has_password";

/// Which optional services this server has, so clients can hide the rest.
pub async fn server_config(State(st): State<AppState>) -> Json<Value> {
    Json(json!({
        "email": st.cfg.mail.is_some(),
        "google": st.cfg.google.is_some(),
        "calls": st.cfg.livekit.is_some(),
        "push": st.cfg.push.is_some(),
        "ai": st.cfg.ai.is_some(),
    }))
}

pub fn random_token(len: usize) -> String {
    let rng = rand::thread_rng();
    rng.sample_iter(&Alphanumeric)
        .take(len)
        .map(char::from)
        .collect()
}

fn random_code() -> String {
    format!("{:08}", rand::thread_rng().gen_range(0..100_000_000))
}

async fn signed_in(st: &AppState, user: Uuid) -> AppResult<Json<Value>> {
    let token = auth::create_token(st, user).await?;
    Ok(Json(
        json!({ "token": token, "user": load(st, user).await? }),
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

fn check_password(password: &str) -> AppResult<()> {
    if !(8..=128).contains(&password.chars().count()) {
        return Err(bad("비밀번호는 8~128자로 입력해 주세요"));
    }
    Ok(())
}

// ---- email codes ----------------------------------------------------------

async fn send_code(st: &AppState, email: &str, purpose: &str) -> AppResult<()> {
    let mail = st
        .cfg
        .mail
        .as_ref()
        .ok_or_else(|| bad("이 서버에는 메일 발송이 설정되어 있지 않습니다"))?;
    let email = email.trim().to_lowercase();
    throttle(st, &format!("mail:{email}"), 5, 30).await?;
    let known: bool =
        sqlx::query_scalar("SELECT EXISTS (SELECT 1 FROM users WHERE lower(email) = $1)")
            .bind(&email)
            .fetch_one(&st.db)
            .await?;
    // Callers answer the same either way, so this does not reveal who has an account.
    let Ok(to) = email.parse() else { return Ok(()) };
    if !known {
        return Ok(());
    }
    let code = random_code();
    sqlx::query(
        "INSERT INTO auth_codes (email, purpose, code_hash, expires_at)
         VALUES ($1, $2, $3, now() + interval '10 minutes')
         ON CONFLICT (email, purpose) DO UPDATE
         SET code_hash = excluded.code_hash, expires_at = excluded.expires_at, attempts = 0",
    )
    .bind(&email)
    .bind(purpose)
    .bind(auth::sha256(&code))
    .execute(&st.db)
    .await?;
    let what = if purpose == "reset" {
        "비밀번호 재설정"
    } else {
        "이메일 인증"
    };
    let message = Email::builder()
        .from(mail.from.clone())
        .to(to)
        .subject(format!("[마루] {what} 코드"))
        .body(format!(
            "{what} 코드는 {code} 입니다.\n\n10분 안에 입력해 주세요. 요청하지 않았다면 이 메일을 무시하세요.\n"
        ))
        .map_err(|e| AppError::Internal(e.into()))?;
    let smtp = mail.smtp.clone();
    // In the background, so response time does not reveal whether the account exists.
    tokio::spawn(async move {
        if let Err(e) = smtp.send(message).await {
            tracing::error!("sending mail: {e}");
        }
    });
    Ok(())
}

/// Uses up a code and returns the account it was sent to.
async fn redeem_code(st: &AppState, email: &str, purpose: &str, code: &str) -> AppResult<Uuid> {
    let wrong = || bad("코드가 올바르지 않거나 만료되었습니다");
    let email = email.trim().to_lowercase();
    // Counting the attempt first means parallel guesses cannot exceed the limit.
    let hash: String = sqlx::query_scalar(
        "UPDATE auth_codes SET attempts = attempts + 1
         WHERE email = $1 AND purpose = $2 AND expires_at > now() AND attempts < 5
         RETURNING code_hash",
    )
    .bind(&email)
    .bind(purpose)
    .fetch_optional(&st.db)
    .await?
    .ok_or_else(wrong)?;
    if hash != auth::sha256(code.trim()) {
        return Err(wrong());
    }
    let used =
        sqlx::query("DELETE FROM auth_codes WHERE email = $1 AND purpose = $2 AND code_hash = $3")
            .bind(&email)
            .bind(purpose)
            .bind(hash)
            .execute(&st.db)
            .await?
            .rows_affected();
    if used == 0 {
        return Err(wrong());
    }
    Ok(
        sqlx::query_scalar("SELECT id FROM users WHERE lower(email) = $1")
            .bind(&email)
            .fetch_one(&st.db)
            .await?,
    )
}

#[derive(Deserialize)]
pub struct EmailOnly {
    email: String,
}

pub async fn forgot(
    State(st): State<AppState>,
    ip: ClientIp,
    Json(req): Json<EmailOnly>,
) -> AppResult<StatusCode> {
    throttle(&st, &format!("forgot:{}", ip.0), 20, 30).await?;
    send_code(&st, &req.email, "reset").await?;
    Ok(StatusCode::NO_CONTENT)
}

#[derive(Deserialize)]
pub struct Reset {
    email: String,
    code: String,
    password: String,
}

pub async fn reset(State(st): State<AppState>, Json(req): Json<Reset>) -> AppResult<Json<Value>> {
    check_password(&req.password)?;
    let user = redeem_code(&st, &req.email, "reset", &req.code).await?;
    set_password(&st, user, req.password).await?;
    // Receiving the code proves the address as well.
    sqlx::query("UPDATE users SET email_verified = true WHERE id = $1")
        .bind(user)
        .execute(&st.db)
        .await?;
    signed_in(&st, user).await
}

/// Changes the password and signs out every device.
async fn set_password(st: &AppState, user: Uuid, password: String) -> AppResult<()> {
    let hash = auth::hash_password(password).await?;
    sqlx::query(
        "UPDATE users SET password_hash = $2, token_version = token_version + 1 WHERE id = $1",
    )
    .bind(user)
    .bind(hash)
    .execute(&st.db)
    .await?;
    forget_devices(st, user).await
}

/// Ends what a revoked session would go on receiving: pushes and live events.
async fn forget_devices(st: &AppState, user: Uuid) -> AppResult<()> {
    sqlx::query("DELETE FROM device_tokens WHERE user_id = $1")
        .bind(user)
        .execute(&st.db)
        .await?;
    st.revoke_sockets(user).await
}

#[derive(Deserialize)]
pub struct Verify {
    email: String,
    code: String,
}

pub async fn verify(State(st): State<AppState>, Json(req): Json<Verify>) -> AppResult<Json<Value>> {
    let user = redeem_code(&st, &req.email, "verify", &req.code).await?;
    sqlx::query("UPDATE users SET email_verified = true WHERE id = $1")
        .bind(user)
        .execute(&st.db)
        .await?;
    signed_in(&st, user).await
}

/// Ends this session only; the token is useless afterwards even if someone copied it.
pub async fn logout(State(st): State<AppState>, session: Claims) -> AppResult<StatusCode> {
    sqlx::query(
        "INSERT INTO revoked_tokens (id, expires_at) VALUES ($1, to_timestamp($2::bigint))
         ON CONFLICT DO NOTHING",
    )
    .bind(session.jti)
    .bind(session.exp)
    .execute(&st.db)
    .await?;
    Ok(StatusCode::NO_CONTENT)
}

// ---- password sign-in -----------------------------------------------------

#[derive(Deserialize)]
pub struct Register {
    email: String,
    password: String,
    display_name: String,
}

pub async fn register(
    State(st): State<AppState>,
    ip: ClientIp,
    Json(req): Json<Register>,
) -> AppResult<Json<Value>> {
    throttle(&st, &format!("register:{}", ip.0), 100, 60).await?;
    let email = required(&req.email, 254, "이메일")?;
    let valid = email
        .split_once('@')
        .is_some_and(|(a, b)| !a.is_empty() && b.contains('.'));
    if !valid || email.contains(char::is_whitespace) {
        return Err(bad("올바른 이메일 주소를 입력해 주세요"));
    }
    let name = required(&req.display_name, 80, "이름")?;
    check_password(&req.password)?;
    let hash = auth::hash_password(req.password).await?;
    let id = insert_user(&st, &email, &hash, &name, false).await?;
    finish_password_sign_in(&st, id, &email).await
}

async fn insert_user(
    st: &AppState,
    email: &str,
    hash: &str,
    name: &str,
    verified: bool,
) -> AppResult<Uuid> {
    let color: i32 = rand::thread_rng().gen_range(0..8);
    sqlx::query_scalar(
        "INSERT INTO users (email, password_hash, display_name, avatar_color, email_verified)
         VALUES ($1, $2, $3, $4, $5) RETURNING id",
    )
    .bind(email)
    .bind(hash)
    .bind(name)
    .bind(color)
    .bind(verified)
    .fetch_one(&st.db)
    .await
    .map_err(|e| match AppError::from(e) {
        AppError::Conflict(_) => AppError::Conflict("이미 가입된 이메일입니다".into()),
        other => other,
    })
}

/// With mail configured, an account is usable only once its address is verified.
async fn finish_password_sign_in(st: &AppState, user: Uuid, email: &str) -> AppResult<Json<Value>> {
    if st.cfg.mail.is_some() {
        let verified: bool = sqlx::query_scalar("SELECT email_verified FROM users WHERE id = $1")
            .bind(user)
            .fetch_one(&st.db)
            .await?;
        if !verified {
            send_code(st, email, "verify").await?;
            return Ok(Json(json!({ "needs_verification": true })));
        }
    }
    signed_in(st, user).await
}

#[derive(Deserialize)]
pub struct Login {
    email: String,
    password: String,
}

pub async fn login(
    State(st): State<AppState>,
    ip: ClientIp,
    Json(req): Json<Login>,
) -> AppResult<Json<Value>> {
    let email = req.email.trim().to_lowercase();
    // The tight limit is per address, so an attacker cannot lock the owner out elsewhere.
    throttle(&st, &format!("login:{email}:{}", ip.0), 10, 15).await?;
    throttle(&st, &format!("login:{email}"), 100, 15).await?;
    let denied = || AppError::Unauthorized("이메일 또는 비밀번호가 올바르지 않습니다".into());
    let (id, hash): (Uuid, String) =
        sqlx::query_as("SELECT id, password_hash FROM users WHERE lower(email) = $1")
            .bind(&email)
            .fetch_optional(&st.db)
            .await?
            .ok_or_else(denied)?;
    if !auth::verify_password(req.password, hash).await? {
        return Err(denied());
    }
    finish_password_sign_in(&st, id, &email).await
}

#[derive(Deserialize)]
pub struct ChangePassword {
    current: String,
    new: String,
}

pub async fn change_password(
    State(st): State<AppState>,
    AuthUser(user): AuthUser,
    Json(req): Json<ChangePassword>,
) -> AppResult<Json<Value>> {
    throttle(&st, &format!("password:{user}"), 10, 15).await?;
    check_password(&req.new)?;
    let hash: String = sqlx::query_scalar("SELECT password_hash FROM users WHERE id = $1")
        .bind(user)
        .fetch_one(&st.db)
        .await?;
    // A Google account has none yet and may set its first one.
    if !hash.is_empty() && !auth::verify_password(req.current, hash).await? {
        return Err(bad("현재 비밀번호가 올바르지 않습니다"));
    }
    set_password(&st, user, req.new).await?;
    signed_in(&st, user).await
}

// ---- Google ---------------------------------------------------------------
//
// One flow for every platform: the app opens the browser, Google returns to this server,
// and the page shows a code that the user types into the app. Requiring the code keeps
// someone else from completing a sign-in they tricked the user into starting.

fn google_redirect(st: &AppState) -> String {
    format!("{}/api/auth/google/callback", st.cfg.public_url)
}

pub async fn google_start(State(st): State<AppState>, ip: ClientIp) -> AppResult<Json<Value>> {
    throttle(&st, &format!("google:{}", ip.0), 60, 15).await?;
    let g = st.cfg.google.as_ref().ok_or(AppError::NotFound)?;
    let (id, state) = (Uuid::new_v4(), random_token(40));
    sqlx::query("INSERT INTO google_flows (id, state) VALUES ($1, $2)")
        .bind(id)
        .bind(&state)
        .execute(&st.db)
        .await?;
    let url = url::Url::parse_with_params(
        &g.auth_url,
        [
            ("client_id", g.client_id.as_str()),
            ("redirect_uri", &google_redirect(&st)),
            ("response_type", "code"),
            ("scope", "openid email profile"),
            ("prompt", "select_account"),
            ("state", &state),
        ],
    )
    .map_err(|e| AppError::Internal(e.into()))?;
    Ok(Json(json!({ "flow_id": id, "url": url.as_str() })))
}

#[derive(Deserialize)]
pub struct Callback {
    state: String,
    code: Option<String>,
}

pub async fn google_callback(
    State(st): State<AppState>,
    Query(q): Query<Callback>,
) -> Html<String> {
    let text = match google_exchange(&st, q).await {
        Ok(code) => format!("<p>앱으로 돌아가 이 코드를 입력하세요.</p><h1>{code}</h1>"),
        Err(e) => {
            tracing::warn!("google sign-in: {e:?}");
            "<p>로그인하지 못했습니다. 앱에서 다시 시도해 주세요.</p>".into()
        }
    };
    Html(format!(
        "<!doctype html><html lang=ko><meta charset=utf-8><meta name=viewport content='width=device-width'>
         <title>마루 로그인</title><body style='font:18px sans-serif;text-align:center;margin-top:20vh;
         background:#f5f1e8;color:#1f5c4d'>{text}"
    ))
}

async fn google_exchange(st: &AppState, q: Callback) -> AppResult<String> {
    #[derive(Deserialize)]
    struct Identity {
        email: String,
        #[serde(default)]
        email_verified: bool,
        name: Option<String>,
        aud: String,
    }
    let g = st.cfg.google.as_ref().ok_or(AppError::NotFound)?;
    let code = q.code.ok_or(AppError::Forbidden)?;
    let flow: Uuid = sqlx::query_scalar(
        "SELECT id FROM google_flows
         WHERE state = $1 AND user_id IS NULL AND created_at > now() - interval '10 minutes'",
    )
    .bind(&q.state)
    .fetch_one(&st.db)
    .await?;
    let reply: Value = async {
        st.cfg
            .http
            .post(&g.token_url)
            .form(&[
                ("grant_type", "authorization_code"),
                ("code", &code),
                ("client_id", &g.client_id),
                ("client_secret", &g.client_secret),
                ("redirect_uri", &google_redirect(st)),
            ])
            .send()
            .await?
            .error_for_status()?
            .json()
            .await
    }
    .await
    .map_err(|e: reqwest::Error| AppError::Internal(e.into()))?;
    // The token came straight from Google over TLS, so its signature needs no checking.
    let identity: Identity = reply["id_token"]
        .as_str()
        .and_then(|t| t.split('.').nth(1))
        .and_then(decode_base64url)
        .and_then(|b| serde_json::from_slice(&b).ok())
        .ok_or(AppError::Forbidden)?;
    if identity.aud != g.client_id || !identity.email_verified {
        return Err(AppError::Forbidden);
    }
    let user = google_user(st, &identity.email, identity.name.as_deref()).await?;
    let code = random_code();
    sqlx::query("UPDATE google_flows SET user_id = $2, code_hash = $3 WHERE id = $1")
        .bind(flow)
        .bind(user)
        .bind(auth::sha256(&code))
        .execute(&st.db)
        .await?;
    Ok(code)
}

fn decode_base64url(part: &str) -> Option<Vec<u8>> {
    use base64::{engine::general_purpose::URL_SAFE_NO_PAD, Engine};
    URL_SAFE_NO_PAD.decode(part).ok()
}

async fn google_user(st: &AppState, email: &str, name: Option<&str>) -> AppResult<Uuid> {
    let found: Option<(Uuid, bool)> =
        sqlx::query_as("SELECT id, email_verified FROM users WHERE lower(email) = lower($1)")
            .bind(email)
            .fetch_optional(&st.db)
            .await?;
    match found {
        Some((id, true)) => Ok(id),
        Some((id, false)) => {
            // Whoever registered this address never proved owning it: revoke their access.
            sqlx::query(
                "UPDATE users SET email_verified = true, password_hash = '',
                 token_version = token_version + 1 WHERE id = $1",
            )
            .bind(id)
            .execute(&st.db)
            .await?;
            forget_devices(st, id).await?;
            Ok(id)
        }
        None => {
            let name = name.map(str::trim).filter(|n| !n.is_empty());
            let name = name.unwrap_or_else(|| email.split('@').next().unwrap_or(email));
            let name: String = name.chars().take(80).collect();
            insert_user(st, email, "", &name, true).await
        }
    }
}

#[derive(Deserialize)]
pub struct Finish {
    flow_id: Uuid,
    code: String,
}

pub async fn google_finish(
    State(st): State<AppState>,
    Json(req): Json<Finish>,
) -> AppResult<Json<Value>> {
    let wrong = || bad("코드가 올바르지 않거나 만료되었습니다");
    let hash: String = sqlx::query_scalar(
        "UPDATE google_flows SET attempts = attempts + 1
         WHERE id = $1 AND user_id IS NOT NULL AND attempts < 5
           AND created_at > now() - interval '10 minutes'
         RETURNING code_hash",
    )
    .bind(req.flow_id)
    .fetch_optional(&st.db)
    .await?
    .ok_or_else(wrong)?;
    if hash != auth::sha256(req.code.trim()) {
        return Err(wrong());
    }
    let user: Uuid = sqlx::query_scalar("DELETE FROM google_flows WHERE id = $1 RETURNING user_id")
        .bind(req.flow_id)
        .fetch_optional(&st.db)
        .await?
        .ok_or_else(wrong)?;
    signed_in(&st, user).await
}

// ---- profile --------------------------------------------------------------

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
    limit_writes(&st, user).await?;
    let name = required(&req.display_name, 80, "이름")?;
    if req.status_text.chars().count() > 100 || req.status_emoji.chars().count() > 16 {
        return Err(bad("상태 메시지가 너무 깁니다"));
    }
    sqlx::query(
        "UPDATE users SET display_name = $2, status_emoji = $3, status_text = $4 WHERE id = $1",
    )
    .bind(user)
    .bind(name)
    .bind(req.status_emoji.trim())
    .bind(req.status_text.trim())
    .execute(&st.db)
    .await?;
    profile_changed(&st, user).await
}

async fn profile_changed(st: &AppState, user: Uuid) -> AppResult<Json<Me>> {
    let me = load(st, user).await?;
    // Carries the change itself: thousands of people must not refetch the member list for it.
    let event = json!({ "type": "profile_changed", "user": {
        "id": me.id, "display_name": me.display_name, "avatar_file": me.avatar_file,
        "status_emoji": me.status_emoji, "status_text": me.status_text,
    }});
    st.emit_peers(user, event).await?;
    Ok(Json(me))
}

#[derive(Deserialize)]
pub struct SetAvatar {
    file_id: Option<Uuid>,
}

pub async fn set_avatar(
    State(st): State<AppState>,
    AuthUser(user): AuthUser,
    Json(req): Json<SetAvatar>,
) -> AppResult<Json<Me>> {
    limit_writes(&st, user).await?;
    if let Some(file) = req.file_id {
        super::files::require_own_image(&st, file, user).await?;
    }
    sqlx::query("UPDATE users SET avatar_file = $2 WHERE id = $1")
        .bind(user)
        .bind(req.file_id)
        .execute(&st.db)
        .await?;
    profile_changed(&st, user).await
}

/// Daily quiet hours in local minutes, plus an optional one-off snooze.
#[derive(Deserialize)]
pub struct Quiet {
    start: Option<i32>,
    end: Option<i32>,
    utc_offset: i32,
    snooze_until: Option<DateTime<Utc>>,
}

pub async fn set_quiet(
    State(st): State<AppState>,
    AuthUser(user): AuthUser,
    Json(req): Json<Quiet>,
) -> AppResult<Json<Me>> {
    let valid = |m: Option<i32>| m.is_none_or(|m| (0..1440).contains(&m));
    if !valid(req.start) || !valid(req.end) || req.start.is_some() != req.end.is_some() {
        return Err(bad("시간이 올바르지 않습니다"));
    }
    sqlx::query(
        "UPDATE users SET quiet_start = $2, quiet_end = $3, utc_offset = $4, snooze_until = $5
         WHERE id = $1",
    )
    .bind(user)
    .bind(req.start)
    .bind(req.end)
    .bind(req.utc_offset.clamp(-1440, 1440))
    .bind(req.snooze_until)
    .execute(&st.db)
    .await?;
    Ok(Json(load(&st, user).await?))
}

#[derive(Deserialize)]
pub struct Device {
    token: String,
}

pub async fn add_device(
    State(st): State<AppState>,
    AuthUser(user): AuthUser,
    Json(req): Json<Device>,
) -> AppResult<StatusCode> {
    let token = required(&req.token, 4096, "기기 토큰")?;
    // A device that changes accounts moves to the new one.
    sqlx::query(
        "INSERT INTO device_tokens (token, user_id) VALUES ($1, $2)
         ON CONFLICT (token) DO UPDATE SET user_id = excluded.user_id",
    )
    .bind(token)
    .bind(user)
    .execute(&st.db)
    .await?;
    Ok(StatusCode::NO_CONTENT)
}

pub async fn remove_device(
    State(st): State<AppState>,
    AuthUser(user): AuthUser,
    Path(token): Path<String>,
) -> AppResult<StatusCode> {
    sqlx::query("DELETE FROM device_tokens WHERE token = $1 AND user_id = $2")
        .bind(token)
        .bind(user)
        .execute(&st.db)
        .await?;
    Ok(StatusCode::NO_CONTENT)
}

// ---- leaving for good -------------------------------------------------------

#[derive(Deserialize)]
pub struct DeleteAccount {
    /// The password, or the email address for an account without one.
    confirmation: String,
}

/// Erases the person. What they wrote stays, as the team's record, under a neutral name.
/// Workspaces nobody else is in are deleted.
pub async fn delete_account(
    State(st): State<AppState>,
    AuthUser(user): AuthUser,
    Json(req): Json<DeleteAccount>,
) -> AppResult<StatusCode> {
    throttle(&st, &format!("password:{user}"), 10, 15).await?;
    let (email, hash): (String, String) =
        sqlx::query_as("SELECT email, password_hash FROM users WHERE id = $1")
            .bind(user)
            .fetch_one(&st.db)
            .await?;
    let confirmed = if hash.is_empty() {
        req.confirmation.trim().eq_ignore_ascii_case(&email)
    } else {
        auth::verify_password(req.confirmation, hash).await?
    };
    if !confirmed {
        return Err(bad("입력한 내용이 올바르지 않습니다"));
    }
    let mut tx = st.db.begin().await?;
    // Locked like this, nobody can join or be made owner in between.
    let mine: Vec<(Uuid, String, String)> = sqlx::query_as(
        "SELECT w.id, w.name, m.role FROM workspaces w
         JOIN workspace_members m ON m.workspace_id = w.id
         WHERE m.user_id = $1 ORDER BY w.id FOR UPDATE",
    )
    .bind(user)
    .fetch_all(&mut *tx)
    .await?;
    let (mut left, mut channels, mut orphans) = (vec![], vec![], vec![]);
    for (ws, name, role) in mine {
        let others: bool = sqlx::query_scalar(
            "SELECT EXISTS (SELECT 1 FROM workspace_members WHERE workspace_id = $1 AND user_id <> $2)",
        )
        .bind(ws)
        .bind(user)
        .fetch_one(&mut *tx)
        .await?;
        if others && role == "owner" {
            return Err(bad(&format!(
                "먼저 \"{name}\"의 소유권을 다른 멤버에게 넘겨 주세요"
            )));
        }
        if others {
            sqlx::query("DELETE FROM workspace_members WHERE workspace_id = $1 AND user_id = $2")
                .bind(ws)
                .bind(user)
                .execute(&mut *tx)
                .await?;
            channels.extend(workspaces::clear_membership(&mut tx, ws, user).await?);
            left.push(ws);
        } else {
            orphans.extend(delete_workspace(&mut tx, ws).await?);
        }
    }
    let avatar: Option<Uuid> = sqlx::query_scalar("SELECT avatar_file FROM users WHERE id = $1")
        .bind(user)
        .fetch_one(&mut *tx)
        .await?;
    // The address is no longer one, so that it can be registered again and gets no mail.
    sqlx::query(
        "UPDATE users SET email = 'deleted ' || id, password_hash = '', email_verified = false,
             display_name = '탈퇴한 사용자', avatar_color = 0, avatar_file = NULL,
             status_emoji = '', status_text = '', quiet_start = NULL, quiet_end = NULL,
             snooze_until = NULL, token_version = token_version + 1
         WHERE id = $1",
    )
    .bind(user)
    .execute(&mut *tx)
    .await?;
    if let Some(file) = avatar {
        sqlx::query("DELETE FROM files WHERE id = $1")
            .bind(file)
            .execute(&mut *tx)
            .await?;
        orphans.push(file);
    }
    for sql in [
        "DELETE FROM device_tokens WHERE user_id = $1",
        "DELETE FROM google_flows WHERE user_id = $1",
        "DELETE FROM scheduled_messages WHERE user_id = $1",
        "DELETE FROM reminders WHERE user_id = $1",
        "DELETE FROM saved_items WHERE user_id = $1",
        "DELETE FROM ai_usage WHERE user_id = $1",
        "DELETE FROM webhooks WHERE created_by = $1",
    ] {
        sqlx::query(sql).bind(user).execute(&mut *tx).await?;
    }
    sqlx::query("DELETE FROM auth_codes WHERE email = lower($1)")
        .bind(&email)
        .execute(&mut *tx)
        .await?;
    tx.commit().await?;

    for file in orphans {
        files::remove_from_disk(&st, file).await;
    }
    calls::kick(&st, user, channels);
    st.revoke_sockets(user).await?;
    for ws in left {
        workspaces::emit_member(&st, ws, user).await?;
    }
    Ok(StatusCode::NO_CONTENT)
}

/// Returns the files to remove from disk once the transaction is through.
async fn delete_workspace(conn: &mut PgConnection, ws: Uuid) -> AppResult<Vec<Uuid>> {
    let files: Vec<Uuid> = sqlx::query_scalar(
        "DELETE FROM files WHERE id IN (
             SELECT f.id FROM files f JOIN messages m ON m.id = f.message_id
             JOIN channels c ON c.id = m.channel_id WHERE c.workspace_id = $1
             UNION ALL SELECT file_id FROM custom_emoji WHERE workspace_id = $1)
         RETURNING id",
    )
    .bind(ws)
    .fetch_all(&mut *conn)
    .await?;
    sqlx::query("DELETE FROM workspaces WHERE id = $1")
        .bind(ws)
        .execute(conn)
        .await?;
    Ok(files)
}
