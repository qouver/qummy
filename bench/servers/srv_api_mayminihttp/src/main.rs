// API-mix benchmark server (GET /, GET /json, POST /echo) on may_minihttp.
// The JSON body is a fixed literal so every server answers GET /json
// with identical bytes. One process; may schedules coroutines on its
// default worker threads (one per CPU), no prefork.
use std::io::{self, Read};

use may_minihttp::{HttpServer, HttpService, Request, Response};

const HELLO_BODY: &str = "abcdefghijklmnopqrstuvwxyz";

const JSON_BODY: &str = r#"[{"id":1,"name":"Ada Lovelace","email":"ada.lovelace@example.com","active":true,"score":1137},{"id":2,"name":"Alan Turing","email":"alan.turing@example.com","active":true,"score":1274},{"id":3,"name":"Grace Hopper","email":"grace.hopper@example.com","active":false,"score":1411},{"id":4,"name":"Edsger Dijkstra","email":"edsger.dijkstra@example.com","active":true,"score":1548},{"id":5,"name":"Margaret Hamilton","email":"margaret.hamilton@example.com","active":true,"score":1685},{"id":6,"name":"Donald Knuth","email":"donald.knuth@example.com","active":false,"score":1822},{"id":7,"name":"Frances Allen","email":"frances.allen@example.com","active":true,"score":1959},{"id":8,"name":"John Backus","email":"john.backus@example.com","active":true,"score":2096},{"id":9,"name":"Radia Perlman","email":"radia.perlman@example.com","active":false,"score":2233},{"id":10,"name":"Katherine Johnson","email":"katherine.johnson@example.com","active":true,"score":2370}]"#;

#[derive(Clone)]
struct Api;

impl HttpService for Api {
    fn call(&mut self, req: Request, rsp: &mut Response) -> io::Result<()> {
        let is_get = req.method() == "GET";
        let is_post = req.method() == "POST";
        match req.path() {
            "/" if is_get => {
                rsp.header("Content-Type: text/plain");
                rsp.body(HELLO_BODY);
            }
            "/json" if is_get => {
                rsp.header("Content-Type: application/json");
                rsp.body(JSON_BODY);
            }
            "/echo" if is_post => {
                let mut body = Vec::new();
                req.body().read_to_end(&mut body)?;
                rsp.header("Content-Type: application/json");
                rsp.body_vec(body);
            }
            "/" | "/json" | "/echo" => {
                rsp.status_code(405, "Method Not Allowed");
            }
            _ => {
                rsp.status_code(404, "Not Found");
            }
        }
        Ok(())
    }
}

fn main() {
    let port = std::env::var("PORT").unwrap_or_else(|_| "8090".to_string());
    let server = HttpServer(Api)
        .start(format!("127.0.0.1:{port}"))
        .expect("bind");
    server.wait();
}
