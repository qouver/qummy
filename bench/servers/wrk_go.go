package main

import (
	"fmt"
	"os"
	"net/http"
)

const body = "abcdefghijklmnopqrstuvwxyz"

func main() {
	http.HandleFunc("/", func(w http.ResponseWriter, r *http.Request) {
		fmt.Fprint(w, body)
	})
	port := os.Getenv("PORT")
	if port == "" {
		port = "8080"
	}
	http.ListenAndServe(":"+port, nil)
}
