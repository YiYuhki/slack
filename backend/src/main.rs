mod ai;
mod auth;
mod clock;
mod config;
mod drain;
mod error;
mod jobs;
mod live;
mod net;
mod push;
mod routes;

use std::{net::SocketAddr, sync::Arc};

use anyhow::Context;
use sqlx::{
    postgres::{PgListener, PgPoolOptions},
    PgPool,
};
use tower_http::{cors::CorsLayer, trace::TraceLayer};

#[derive(Clone)]
pub struct AppState {
    pub db: PgPool,
    pub hub: Arc<live::Hub>,
    pub cfg: Arc<config::Config>,
    /// For addresses users supply; see `net`.
    pub untrusted_http: reqwest::Client,
}

#[tokio::main]
async fn main() -> anyhow::Result<()> {
    dotenvy::dotenv().ok();
    tracing_subscriber::fmt()
        .with_env_filter(
            tracing_subscriber::EnvFilter::try_from_default_env()
                .unwrap_or_else(|_| "info,tower_http=info".into()),
        )
        .init();

    let database_url = std::env::var("DATABASE_URL").context("DATABASE_URL is required")?;
    let bind = std::env::var("BIND_ADDR").unwrap_or_else(|_| "0.0.0.0:8080".into());
    let cfg = config::Config::from_env()?;
    tokio::fs::create_dir_all(cfg.upload_dir.join("incoming")).await?;

    let db = PgPoolOptions::new()
        .max_connections(20)
        .connect(&database_url)
        .await
        .context("connecting to PostgreSQL")?;
    sqlx::migrate!().run(&db).await?;

    let state = AppState {
        hub: Arc::default(),
        untrusted_http: net::client(cfg.allow_private_urls)?,
        cfg: Arc::new(cfg),
        db,
    };
    state.heartbeat().await?;
    let mut listener = PgListener::connect(&database_url).await?;
    listener.listen("live").await?;
    tokio::spawn(live::listen(state.clone(), listener));
    tokio::spawn(live::announce_presence(state.clone()));
    tokio::spawn(jobs::run(state.clone()));
    tokio::spawn(jobs::clean_up(state.clone()));
    tokio::spawn(routes::calls::guard(state.clone()));

    // Auth uses a bearer header, never cookies, so a permissive CORS policy is safe.
    let app = routes::router()
        .layer(CorsLayer::permissive())
        .layer(axum::middleware::from_fn(drain::read_to_end)) // around all that answers
        .layer(TraceLayer::new_for_http())
        .with_state(state.clone())
        .into_make_service_with_connect_info::<SocketAddr>();

    let listener = std::net::TcpListener::bind(&bind)?;
    // Only 128 may wait to be accepted by default. When everybody reconnects at once, the system
    // drops the others, some after they were told that they are connected.
    let listener = socket2::Socket::from(listener);
    listener.listen(4096)?;
    listener.set_nonblocking(true)?;
    let listener = tokio::net::TcpListener::from_std(listener.into())?;
    tracing::info!("listening on {bind}");
    tokio::select! {
        r = axum::serve(listener, app) => r?,
        _ = shutdown() => {}
    }
    state.sign_off().await;
    Ok(())
}

/// Ctrl-C, or the SIGTERM that `docker stop` sends.
async fn shutdown() {
    #[cfg(unix)]
    {
        use tokio::signal::unix::{signal, SignalKind};
        let mut term = signal(SignalKind::terminate()).expect("installing SIGTERM handler");
        tokio::select! {
            _ = tokio::signal::ctrl_c() => {}
            _ = term.recv() => {}
        }
    }
    #[cfg(not(unix))]
    tokio::signal::ctrl_c().await.ok();
}
