package main

import (
	"context"
	"log/slog"
	"net/http"
)

type config struct {
	port       string
	version    string
	failHealth bool
}

func loadConfig(getenv func(string) string) (config, error) { panic("todo") }

func newHandler(cfg config, log *slog.Logger) http.Handler { panic("todo") }

func run(ctx context.Context, cfg config, log *slog.Logger) error { panic("todo") }

func main() {}
