// API-mix benchmark server (GET /, GET /json, POST /echo) on fasthttp.
// The JSON body is a fixed literal so every server answers GET /json
// with identical bytes. One process, no prefork.
package main

import (
	"log"
	"os"

	"github.com/valyala/fasthttp"
)

const helloBody = "abcdefghijklmnopqrstuvwxyz"

const jsonBody = `[{"id":1,"name":"Ada Lovelace","email":"ada.lovelace@example.com","active":true,"score":1137},{"id":2,"name":"Alan Turing","email":"alan.turing@example.com","active":true,"score":1274},{"id":3,"name":"Grace Hopper","email":"grace.hopper@example.com","active":false,"score":1411},{"id":4,"name":"Edsger Dijkstra","email":"edsger.dijkstra@example.com","active":true,"score":1548},{"id":5,"name":"Margaret Hamilton","email":"margaret.hamilton@example.com","active":true,"score":1685},{"id":6,"name":"Donald Knuth","email":"donald.knuth@example.com","active":false,"score":1822},{"id":7,"name":"Frances Allen","email":"frances.allen@example.com","active":true,"score":1959},{"id":8,"name":"John Backus","email":"john.backus@example.com","active":true,"score":2096},{"id":9,"name":"Radia Perlman","email":"radia.perlman@example.com","active":false,"score":2233},{"id":10,"name":"Katherine Johnson","email":"katherine.johnson@example.com","active":true,"score":2370}]`

func handler(ctx *fasthttp.RequestCtx) {
	switch string(ctx.Path()) {
	case "/":
		if !ctx.IsGet() {
			ctx.SetStatusCode(fasthttp.StatusMethodNotAllowed)
			return
		}
		ctx.SetContentType("text/plain")
		ctx.WriteString(helloBody)
	case "/json":
		if !ctx.IsGet() {
			ctx.SetStatusCode(fasthttp.StatusMethodNotAllowed)
			return
		}
		ctx.SetContentType("application/json")
		ctx.WriteString(jsonBody)
	case "/echo":
		if !ctx.IsPost() {
			ctx.SetStatusCode(fasthttp.StatusMethodNotAllowed)
			return
		}
		ctx.SetContentType("application/json")
		ctx.Write(ctx.PostBody())
	default:
		ctx.SetStatusCode(fasthttp.StatusNotFound)
	}
}

func main() {
	port := os.Getenv("PORT")
	if port == "" {
		port = "8090"
	}
	log.Fatal(fasthttp.ListenAndServe("127.0.0.1:"+port, handler))
}
