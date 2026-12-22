//! Requests to Claude. What to ask, and about which messages, is up to `routes::ai`.
use std::time::Duration;

use anthropic::{
    types::beta::messages::{
        BetaEffortLevel, BetaFallbacksParam, BetaJsonOutputFormat, BetaMessage, BetaMessageParam,
        BetaOutputConfig, BetaStopReason, MessageCreateParams,
    },
    ApiErrorKind, CallError, Client, ClientBuilder,
};
use schemars::JsonSchema;
use serde::de::DeserializeOwned;

use crate::error::{bad, AppError, AppResult};

pub struct Ai {
    client: Client,
    model: String,
    /// Requests per person and day.
    pub daily_limit: i32,
}

/// How much thought a request deserves.
#[derive(Clone, Copy)]
pub enum Effort {
    Low,
    Medium,
}

fn unavailable(text: &str) -> AppError {
    AppError::Unavailable(text.into())
}

impl Ai {
    /// Reads `ANTHROPIC_API_KEY`.
    pub fn from_env(model: String, daily_limit: i32) -> anyhow::Result<Self> {
        let client = ClientBuilder::from_env()
            .timeout(Duration::from_secs(100))
            .max_retries(1)
            .build()?;
        Ok(Self {
            client,
            model,
            daily_limit,
        })
    }

    async fn ask(
        &self,
        system: &str,
        input: String,
        output: BetaOutputConfig,
        effort: Effort,
    ) -> AppResult<BetaMessage> {
        let effort = match effort {
            Effort::Low => BetaEffortLevel::Low,
            Effort::Medium => BetaEffortLevel::Medium,
        };
        let mut params =
            MessageCreateParams::new(self.model.as_str(), [BetaMessageParam::user(input)], 16_000)
                .system(system)
                .output_config(output.effort(effort));
        // Another model takes over when this one declines, except for Haiku, which has none.
        if !self.model.contains("haiku") {
            params = params
                .add_beta("server-side-fallback-2026-07-01")
                .fallbacks(BetaFallbacksParam::Default);
        }
        let reply = self
            .client
            .beta()
            .messages()
            .create(params)
            .await
            .map_err(|e| {
                tracing::error!("claude: {e}");
                match e {
                    CallError::Api(e) if e.kind() == ApiErrorKind::RateLimit => {
                        unavailable("지금 AI 요청이 많습니다. 잠시 후 다시 시도해 주세요")
                    }
                    CallError::Timeout(_) => unavailable("AI의 답이 너무 오래 걸립니다"),
                    _ => unavailable("AI에 연결하지 못했습니다. 잠시 후 다시 시도해 주세요"),
                }
            })?;
        match reply.stop_reason {
            Some(BetaStopReason::EndTurn) => Ok(reply),
            // From here on the request has been billed, which is why it is not `Unavailable`.
            Some(BetaStopReason::Refusal) => Err(bad("AI가 답할 수 없는 내용입니다")),
            ref other => {
                tracing::warn!("claude stopped early: {other:?}");
                Err(bad("AI가 답을 끝내지 못했습니다. 다시 시도해 주세요"))
            }
        }
    }

    pub async fn text(&self, system: &str, input: String, effort: Effort) -> AppResult<String> {
        let reply = self
            .ask(system, input, BetaOutputConfig::new(), effort)
            .await?;
        Ok(reply.text().trim().to_owned())
    }

    pub async fn json<T: DeserializeOwned + JsonSchema>(
        &self,
        system: &str,
        input: String,
        effort: Effort,
    ) -> AppResult<T> {
        let output = BetaOutputConfig::new().format(BetaJsonOutputFormat::for_type::<T>());
        let reply = self.ask(system, input, output, effort).await?;
        reply.parse_output().map_err(|e| {
            tracing::warn!("claude output: {e}");
            bad("AI가 답을 끝내지 못했습니다. 다시 시도해 주세요")
        })
    }
}
