// One source for both workloads: BENCH_SLEEP_MS, set by bench/run.sh, is the
// sleep10 workload (10 ms per request); empty or 0 is the plain workload.
package main

import (
	"fmt"
	"net/http"
	"os"
	"strconv"
	"time"
)

const body = "abcdefghijklmnopqrstuvwxyz"

func main() {
	sleepMs, _ := strconv.Atoi(os.Getenv("BENCH_SLEEP_MS"))

	http.HandleFunc("/", func(w http.ResponseWriter, r *http.Request) {
		if sleepMs > 0 {
			time.Sleep(time.Duration(sleepMs) * time.Millisecond)
		}
		fmt.Fprint(w, body)
	})

	port := os.Getenv("PORT")
	if port == "" {
		port = "8080"
	}
	http.ListenAndServe(":"+port, nil)
}
