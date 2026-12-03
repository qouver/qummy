// API-mix workload server: the same three endpoints as srv_api_qummy.nim,
// srv_api_go.go and srv_api_node.js, byte for byte. The JSON body is a fixed
// literal so every server answers GET /json with identical bytes.
use axum::{
    body::Bytes,
    http::header,
    response::{IntoResponse, Response},
    routing::{get, post},
    Router,
};

const HELLO_BODY: &str = "abcdefghijklmnopqrstuvwxyz";

const JSON_BODY: &str = r#"[{"id":1,"name":"Ada Lovelace","email":"ada.lovelace@example.com","active":true,"score":1137},{"id":2,"name":"Alan Turing","email":"alan.turing@example.com","active":true,"score":1274},{"id":3,"name":"Grace Hopper","email":"grace.hopper@example.com","active":false,"score":1411},{"id":4,"name":"Edsger Dijkstra","email":"edsger.dijkstra@example.com","active":true,"score":1548},{"id":5,"name":"Margaret Hamilton","email":"margaret.hamilton@example.com","active":true,"score":1685},{"id":6,"name":"Donald Knuth","email":"donald.knuth@example.com","active":false,"score":1822},{"id":7,"name":"Frances Allen","email":"frances.allen@example.com","active":true,"score":1959},{"id":8,"name":"John Backus","email":"john.backus@example.com","active":true,"score":2096},{"id":9,"name":"Radia Perlman","email":"radia.perlman@example.com","active":false,"score":2233},{"id":10,"name":"Katherine Johnson","email":"katherine.johnson@example.com","active":true,"score":2370}]"#;

async fn hello() -> Response {
    ([(header::CONTENT_TYPE, "text/plain")], HELLO_BODY).into_response()
}

async fn json() -> Response {
    ([(header::CONTENT_TYPE, "application/json")], JSON_BODY).into_response()
}

async fn echo(body: Bytes) -> Response {
    ([(header::CONTENT_TYPE, "application/json")], body).into_response()
}

#[tokio::main]
async fn main() {
    let port = std::env::var("PORT").unwrap_or_else(|_| "8090".to_string());

    let app = Router::new()
        .route("/", get(hello))
        .route("/json", get(json))
        .route("/echo", post(echo));

    let listener = tokio::net::TcpListener::bind(format!("0.0.0.0:{port}"))
        .await
        .expect("bind");
    axum::serve(listener, app).await.expect("serve");
}
