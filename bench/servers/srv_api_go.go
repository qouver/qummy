// API-mix workload server: the same three endpoints as srv_api_qummy.nim and
// srv_api_node.js, byte for byte. The JSON body is a fixed literal so every
// server answers GET /json with identical bytes.
package main

import (
	"io"
	"log"
	"net/http"
	"os"
)

const helloBody = "abcdefghijklmnopqrstuvwxyz"

const jsonBody = `[{"id":1,"name":"Ada Lovelace","email":"ada.lovelace@example.com","active":true,"score":1137},{"id":2,"name":"Alan Turing","email":"alan.turing@example.com","active":true,"score":1274},{"id":3,"name":"Grace Hopper","email":"grace.hopper@example.com","active":false,"score":1411},{"id":4,"name":"Edsger Dijkstra","email":"edsger.dijkstra@example.com","active":true,"score":1548},{"id":5,"name":"Margaret Hamilton","email":"margaret.hamilton@example.com","active":true,"score":1685},{"id":6,"name":"Donald Knuth","email":"donald.knuth@example.com","active":false,"score":1822},{"id":7,"name":"Frances Allen","email":"frances.allen@example.com","active":true,"score":1959},{"id":8,"name":"John Backus","email":"john.backus@example.com","active":true,"score":2096},{"id":9,"name":"Radia Perlman","email":"radia.perlman@example.com","active":false,"score":2233},{"id":10,"name":"Katherine Johnson","email":"katherine.johnson@example.com","active":true,"score":2370}]`

func main() {
	mux := http.NewServeMux()

	mux.HandleFunc("/", func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path != "/" {
			http.NotFound(w, r)
			return
		}
		if r.Method != http.MethodGet {
			w.WriteHeader(http.StatusMethodNotAllowed)
			return
		}
		w.Header().Set("Content-Type", "text/plain")
		io.WriteString(w, helloBody)
	})

	mux.HandleFunc("/json", func(w http.ResponseWriter, r *http.Request) {
		if r.Method != http.MethodGet {
			w.WriteHeader(http.StatusMethodNotAllowed)
			return
		}
		w.Header().Set("Content-Type", "application/json")
		io.WriteString(w, jsonBody)
	})

	mux.HandleFunc("/echo", func(w http.ResponseWriter, r *http.Request) {
		if r.Method != http.MethodPost {
			w.WriteHeader(http.StatusMethodNotAllowed)
			return
		}
		body, err := io.ReadAll(r.Body)
		if err != nil {
			w.WriteHeader(http.StatusBadRequest)
			return
		}
		w.Header().Set("Content-Type", "application/json")
		w.Write(body)
	})

	port := os.Getenv("PORT")
	if port == "" {
		port = "8090"
	}
	log.Fatal(http.ListenAndServe("127.0.0.1:"+port, mux))
}
