package main

import (
	"fmt"
	"net/http"
	"os"
	"time"
)

func main() {
	responseBody := "abcdefghijklmnopqrstuvwxyz"

	http.HandleFunc("/", func (w http.ResponseWriter, r *http.Request) {
		time.Sleep(10 * time.Millisecond)
		fmt.Fprintf(w, responseBody)
	})

	port := os.Getenv("PORT")
	if port == "" {
		port = "8080"
	}
	http.ListenAndServe(":"+port, nil)
}
