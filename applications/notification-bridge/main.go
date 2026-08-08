package main

import (
	"log"
	"net/http"
	"os"
	"strings"
)

func notifyPendingInput(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		http.Error(w, "method not allowed", http.StatusMethodNotAllowed)
		return
	}

	url := os.Getenv("NTFY_URL")
	if url == "" {
		http.Error(w, "NTFY_URL not configured", http.StatusInternalServerError)
		return
	}

	req, err := http.NewRequest(http.MethodPost, url, strings.NewReader("I am waiting for your input!"))
	if err != nil {
		log.Printf("error building notification request: %v", err)
		http.Error(w, "failed to send notification", http.StatusInternalServerError)
		return
	}
	req.Header.Set("Title", "Ready")
	req.Header.Set("Priority", "default")
	req.Header.Set("Tags", "agent")

	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		log.Printf("error sending notification: %v", err)
		http.Error(w, "failed to send notification", http.StatusBadGateway)
		return
	}
	defer resp.Body.Close()

	w.WriteHeader(http.StatusOK)
}

func main() {
	http.HandleFunc("/notifyPendingInput", notifyPendingInput)
	port := os.Getenv("PORT")
	if port == "" {
		port = "3033"
	}
	addr := ":" + port
	log.Printf("listening on %s", addr)
	log.Fatal(http.ListenAndServe(addr, nil))
}
