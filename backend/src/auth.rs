use argon2::{
    password_hash::{rand_core::OsRng, PasswordHash, SaltString},
    Argon2, PasswordHasher, PasswordVerifier,
};
use axum::{
    extract::{ConnectInfo, FromRequestParts},
    http::{header::AUTHORIZATION, request::Parts},
};
use jsonwebtoken::{decode, encode, DecodingKey, EncodingKey, Header, Validation};
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use std::{
    net::SocketAddr,
    sync::{Arc, LazyLock},
};
use tokio::sync::Semaphore;
use uuid::Uuid;

use crate::{
    clock::Moment,
    error::{AppError, AppResult},
    AppState,
};

const TOKEN_DAYS: i64 = 30;

/// A signed-in session, also usable as an extractor.
#[derive(Serialize, Deserialize)]
pub struct Claims {
    pub sub: Uuid,
    pub exp: i64,
    /// Identifies the session, so that signing out can revoke it.
    pub jti: Uuid,
    /// Must match `users.token_version`.
    ver: i32,
}

pub async fn create_token(st: &AppState, user: Uuid) -> AppResult<String> {
    let ver: i32 = sqlx::query_scalar("SELECT token_version FROM users WHERE id = $1")
        .bind(user)
        .fetch_one(&st.db)
        .await?;
    let exp = (Moment::now() + time::Duration::days(TOKEN_DAYS)).unix();
    let key = EncodingKey::from_secret(st.cfg.jwt_secret.as_bytes());
    encode(
        &Header::default(),
        &Claims {
            sub: user,
            exp,
            jti: Uuid::new_v4(),
            ver,
        },
        &key,
    )
    .map_err(|e| AppError::Internal(e.into()))
}

pub async fn verify_token(st: &AppState, token: &str) -> AppResult<Claims> {
    let expired = || AppError::Unauthorized("다시 로그인해 주세요".into());
    let key = DecodingKey::from_secret(st.cfg.jwt_secret.as_bytes());
    let claims = decode::<Claims>(token, &key, &Validation::default())
        .map_err(|_| expired())?
        .claims;
    let live: bool = sqlx::query_scalar(
        "SELECT EXISTS (SELECT 1 FROM users WHERE id = $1 AND token_version = $2)
            AND NOT EXISTS (SELECT 1 FROM revoked_tokens WHERE id = $3)",
    )
    .bind(claims.sub)
    .bind(claims.ver)
    .bind(claims.jti)
    .fetch_one(&st.db)
    .await?;
    live.then_some(claims).ok_or_else(expired)
}

/// Fails once `key` has been hit `max` times within the window. Records the attempt, unless it is
/// refused: a flood must not fill the table and make every further check slower.
pub async fn throttle(st: &AppState, key: &str, max: i64, minutes: i32) -> AppResult<()> {
    // Keys contain what callers send, and the index has no room for very long ones.
    let hashed = (key.len() > 500).then(|| sha256(key));
    let recent: i64 = sqlx::query_scalar(
        "WITH recent AS (SELECT count(*) AS n FROM throttle
                         WHERE key = $1 AND at > now() - make_interval(mins => $2)),
              hit AS (INSERT INTO throttle (key) SELECT $1 FROM recent WHERE n < $3)
         SELECT n FROM recent",
    )
    .bind(hashed.as_deref().unwrap_or(key))
    .bind(minutes)
    .bind(max)
    .fetch_one(&st.db)
    .await?;
    if recent >= max {
        return Err(AppError::TooMany);
    }
    Ok(())
}

pub fn sha256(text: &str) -> String {
    hex::encode(Sha256::digest(text.as_bytes()))
}

/// Address of the caller, for rate limits.
pub struct ClientIp(pub String);

impl FromRequestParts<AppState> for ClientIp {
    type Rejection = AppError;

    async fn from_request_parts(parts: &mut Parts, st: &AppState) -> Result<Self, AppError> {
        let forwarded = parts.headers.get("x-real-ip").and_then(|v| v.to_str().ok());
        if let (true, Some(ip)) = (st.cfg.trust_proxy, forwarded) {
            return Ok(Self(ip.into()));
        }
        let peer = parts.extensions.get::<ConnectInfo<SocketAddr>>();
        Ok(Self(peer.map(|p| p.0.ip().to_string()).unwrap_or_default()))
    }
}

/// Argon2 deliberately takes time and 19 MB of memory. It runs off the async workers, and only as
/// often at once as there are cores: a flood of sign-ins must wait instead of using up all memory.
async fn hashing<T: Send + 'static>(
    work: impl FnOnce() -> Result<T, argon2::password_hash::Error> + Send + 'static,
) -> AppResult<T> {
    static SLOTS: LazyLock<Arc<Semaphore>> = LazyLock::new(|| {
        let cores = std::thread::available_parallelism().map_or(1, |n| n.get());
        Arc::new(Semaphore::new(cores))
    });
    let slot = SLOTS.clone().acquire_owned().await;
    let done = tokio::task::spawn_blocking(move || {
        let _slot = slot; // kept even when the caller has gone
        work()
    });
    done.await
        .map_err(|e| AppError::Internal(e.into()))?
        .map_err(|e| AppError::Internal(anyhow::anyhow!("password hash: {e}")))
}

pub async fn hash_password(password: String) -> AppResult<String> {
    hashing(move || {
        Argon2::default()
            .hash_password(password.as_bytes(), &SaltString::generate(&mut OsRng))
            .map(|h| h.to_string())
    })
    .await
}

pub async fn verify_password(password: String, hash: String) -> AppResult<bool> {
    // Accounts created through Google have no password.
    if hash.is_empty() {
        return Ok(false);
    }
    hashing(move || {
        let hash = PasswordHash::new(&hash)?;
        Ok(Argon2::default()
            .verify_password(password.as_bytes(), &hash)
            .is_ok())
    })
    .await
}

pub struct AuthUser(pub Uuid);

impl FromRequestParts<AppState> for AuthUser {
    type Rejection = AppError;

    async fn from_request_parts(parts: &mut Parts, state: &AppState) -> Result<Self, AppError> {
        let claims = Claims::from_request_parts(parts, state).await?;
        Ok(Self(claims.sub))
    }
}

impl FromRequestParts<AppState> for Claims {
    type Rejection = AppError;

    async fn from_request_parts(parts: &mut Parts, state: &AppState) -> Result<Self, AppError> {
        let token = parts
            .headers
            .get(AUTHORIZATION)
            .and_then(|v| v.to_str().ok())
            .and_then(|v| v.strip_prefix("Bearer "))
            .ok_or_else(|| AppError::Unauthorized("로그인이 필요합니다".into()))?;
        verify_token(state, token).await
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::atomic::{AtomicUsize, Ordering::SeqCst};

    #[tokio::test]
    async fn few_passwords_are_hashed_at_once() {
        static NOW: AtomicUsize = AtomicUsize::new(0);
        static MOST: AtomicUsize = AtomicUsize::new(0);
        let cores = std::thread::available_parallelism().unwrap().get();
        let all = (0..cores * 4).map(|_| {
            hashing(|| {
                MOST.fetch_max(NOW.fetch_add(1, SeqCst) + 1, SeqCst);
                std::thread::sleep(std::time::Duration::from_millis(20));
                NOW.fetch_sub(1, SeqCst);
                Ok(())
            })
        });
        futures_util::future::try_join_all(all).await.unwrap();
        assert!(MOST.load(SeqCst) <= cores);
    }
}
