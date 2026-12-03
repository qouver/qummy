// API-mix workload server: the same three endpoints as srv_api_qummy.nim,
// srv_api_go.go and srv_api_node.js, byte for byte. The JSON body is a fixed
// literal so every server answers GET /json with identical bytes.
const std = @import("std");
const httpz = @import("httpz");

const hello_body = "abcdefghijklmnopqrstuvwxyz";

const json_body = "[{\"id\":1,\"name\":\"Ada Lovelace\",\"email\":\"ada.lovelace@example.com\",\"active\":true,\"score\":1137},{\"id\":2,\"name\":\"Alan Turing\",\"email\":\"alan.turing@example.com\",\"active\":true,\"score\":1274},{\"id\":3,\"name\":\"Grace Hopper\",\"email\":\"grace.hopper@example.com\",\"active\":false,\"score\":1411},{\"id\":4,\"name\":\"Edsger Dijkstra\",\"email\":\"edsger.dijkstra@example.com\",\"active\":true,\"score\":1548},{\"id\":5,\"name\":\"Margaret Hamilton\",\"email\":\"margaret.hamilton@example.com\",\"active\":true,\"score\":1685},{\"id\":6,\"name\":\"Donald Knuth\",\"email\":\"donald.knuth@example.com\",\"active\":false,\"score\":1822},{\"id\":7,\"name\":\"Frances Allen\",\"email\":\"frances.allen@example.com\",\"active\":true,\"score\":1959},{\"id\":8,\"name\":\"John Backus\",\"email\":\"john.backus@example.com\",\"active\":true,\"score\":2096},{\"id\":9,\"name\":\"Radia Perlman\",\"email\":\"radia.perlman@example.com\",\"active\":false,\"score\":2233},{\"id\":10,\"name\":\"Katherine Johnson\",\"email\":\"katherine.johnson@example.com\",\"active\":true,\"score\":2370}]";

pub fn main(init: std.process.Init) !void {
    const port_str = init.environ_map.get("PORT") orelse "8090";
    const port = try std.fmt.parseInt(u16, port_str, 10);

    var server = try httpz.Server(void).init(init.io, init.gpa, .{
        .address = .localhost(port),
    }, {});
    defer server.deinit();
    defer server.stop();

    var router = try server.router(.{});
    router.get("/", hello, .{});
    router.get("/json", json, .{});
    router.post("/echo", echo, .{});

    try server.listen();
}

fn hello(_: *httpz.Request, res: *httpz.Response) !void {
    res.header("Content-Type", "text/plain");
    res.body = hello_body;
}

fn json(_: *httpz.Request, res: *httpz.Response) !void {
    res.header("Content-Type", "application/json");
    res.body = json_body;
}

fn echo(req: *httpz.Request, res: *httpz.Response) !void {
    res.header("Content-Type", "application/json");
    res.body = req.body() orelse "";
}
