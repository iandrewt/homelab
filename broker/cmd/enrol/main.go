// enrol prints rules.json's entry for the credential fido2-cred -M made, read from stdin.
package main

import (
	"encoding/base64"
	"encoding/json"
	"fmt"
	"log"
	"os"

	"github.com/iandrewt/homelab/broker/enrol"
	"github.com/iandrewt/homelab/broker/rules"
)

func main() {
	if len(os.Args) != 2 {
		fmt.Fprintln(os.Stderr, "usage: fido2-cred -M -t pin=true ... | go run ./cmd/enrol <name>")
		os.Exit(2)
	}
	r, err := rules.Load()
	if err != nil {
		log.Fatal(err)
	}
	a, err := enrol.Approver(os.Stdin, os.Args[1], r.RPID)
	if err != nil {
		log.Fatal(err)
	}
	b64 := base64.RawURLEncoding.EncodeToString
	out, err := json.MarshalIndent(map[string]string{
		"name": a.Name, "credential_id": b64(a.CredentialID), "public_key": b64(a.PublicKey),
	}, "    ", "  ")
	if err != nil {
		log.Fatal(err)
	}
	fmt.Println(string(out))
}
