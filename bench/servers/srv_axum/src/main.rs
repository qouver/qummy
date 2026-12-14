// One source for both workloads: BENCH_SLEEP_MS, set by bench/run.sh, is the
// sleep10 workload (10 ms per request); empty or 0 is the plain workload.
use axum::{routing::get, Router};
use std::time::Duration;

const BODY: &str = "abcdefghijklmnopqrstuvwxyz";

#[tokio::main]
async fn main() {
    let sleep_ms: u64 = std::env::var("BENCH_SLEEP_MS")
        .ok()
        .and_then(|v| v.parse().ok())
        .unwrap_or(0);
    let port = std::env::var("PORT").unwrap_or_else(|_| "8080".to_string());

    let app = Router::new().route(
        "/",
        get(move || async move {
            if sleep_ms > 0 {
                tokio::time::sleep(Duration::from_millis(sleep_ms)).await;
            }
            BODY
        }),
    );

    let listener = tokio::net::TcpListener::bind(format!("127.0.0.1:{port}"))
        .await
        .expect("bind");
    axum::serve(listener, app).await.expect("serve");
}
