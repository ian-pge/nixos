// quickshell-agenda reads Google Calendar events and Google Tasks for the
// Quickshell calendar panel. It is read-only and uses its own OAuth client.
//
//	quickshell-agenda                       print one JSON report line
//	quickshell-agenda login --client FILE   authorize once in the browser
//	quickshell-agenda logout                forget the saved authorization
package main

import (
	"context"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"io"
	"os"
	"os/signal"
	"syscall"
	"time"
)

func main() {
	ctx, stop := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	defer stop()
	if err := run(ctx, os.Args[1:], os.Stdout, os.Stderr); err != nil {
		fmt.Fprintln(os.Stderr, "quickshell-agenda:", err)
		os.Exit(1)
	}
}

func run(ctx context.Context, args []string, stdout, stderr io.Writer) error {
	store := secretToolStore{}
	if len(args) == 0 {
		report := refresh(ctx, newGoogleAPI(store), cachePath(), time.Now())
		return json.NewEncoder(stdout).Encode(report)
	}
	switch args[0] {
	case "login":
		flags := flag.NewFlagSet("login", flag.ContinueOnError)
		flags.SetOutput(stderr)
		client := flags.String("client", "", "OAuth client JSON downloaded from Google Cloud (Desktop app)")
		if err := flags.Parse(args[1:]); err != nil {
			return err
		}
		return login(ctx, store, *client, stderr)
	case "logout":
		if err := store.Clear(ctx); err != nil {
			return err
		}
		_ = os.Remove(cachePath())
		fmt.Fprintln(stderr, "Autorisation Google supprimée du trousseau.")
		return nil
	case "-h", "--help", "help":
		fmt.Fprintln(stdout, "usage: quickshell-agenda [login --client FILE | logout]")
		return nil
	}
	return errors.New("unknown command " + args[0])
}
