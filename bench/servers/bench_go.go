// One source for both workloads: BENCH_SLEEP_MS, set by bench/run.sh, is the
// sleep10 workload (10 ms per request); empty or 0 is the plain workload.
package main

import (
	"io"
	"log"
	"net/http"
	"os"
	"strconv"
	"time"
)

const body = "abcdefghijklmnopqrstuvwxyz"

func main() {
	sleepMs, _ := strconv.Atoi(os.Getenv("BENCH_SLEEP_MS"))

	http.HandleFunc("/", func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path != "/" {
			http.NotFound(w, r)
			return
		}
		if sleepMs > 0 {
			time.Sleep(time.Duration(sleepMs) * time.Millisecond)
		}
		io.WriteString(w, body)
	})

	port := os.Getenv("PORT")
	if port == "" {
		port = "8080"
	}
	log.Fatal(http.ListenAndServe("127.0.0.1:"+port, nil))
}
