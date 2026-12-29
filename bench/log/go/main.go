package main

import (
	"context"
	"log/slog"
	"os"
	"strconv"
	"sync"
	"time"

	"github.com/phuslu/log"
	"github.com/rs/zerolog"
	"github.com/sirupsen/logrus"
	"go.uber.org/zap"
	"go.uber.org/zap/zapcore"
)

const layout = "2006-01-02T15:04:05.000Z"
const path = "/items"

func main() {
	row := os.Args[2]
	n, err := strconv.Atoi(os.Args[3])
	if err != nil {
		panic(err)
	}
	var run func(int, int)
	switch os.Args[1] {
	case "logrus":
		l := logrus.New()
		l.SetFormatter(&logrus.JSONFormatter{TimestampFormat: layout, DisableHTMLEscape: true})
		l.SetNoLock() // One writer.
		level := logrus.InfoLevel
		if row == "skip" {
			level = logrus.DebugLevel
		}
		run = func(start, end int) {
			for id := start; id < end; id++ {
				l.WithFields(logrus.Fields{"path": path, "id": id, "ms": float64(id) + 0.25}).Log(level, "served")
			}
		}
	case "phuslu":
		l := log.Logger{Level: log.InfoLevel, TimeLocation: time.UTC}
		if row == "shared" {
			l.Context = log.NewContext(nil).Str("service", "api").Int("shard", 7).Value()
		}
		if row == "text" {
			l.Writer = &log.ConsoleWriter{Writer: os.Stderr}
		}
		run = func(start, end int) {
			for id := start; id < end; id++ {
				var e *log.Entry
				if row == "skip" {
					e = l.Debug()
				} else {
					e = l.Info()
				}
				e.Str("path", path).Int("id", id).Float64("ms", float64(id)+0.25).Msg("served")
			}
		}
	case "zerolog":
		zerolog.TimeFieldFormat = layout
		l := zerolog.New(os.Stderr).Level(zerolog.InfoLevel).With().Timestamp().Logger()
		if row == "shared" {
			l = l.With().Str("service", "api").Int("shard", 7).Logger()
		}
		if row == "text" {
			l = l.Output(zerolog.ConsoleWriter{Out: os.Stderr, NoColor: true, TimeFormat: layout, TimeLocation: time.UTC})
		}
		run = func(start, end int) {
			for id := start; id < end; id++ {
				var e *zerolog.Event
				if row == "skip" {
					e = l.Debug()
				} else {
					e = l.Info()
				}
				e.Str("path", path).Int("id", id).Float64("ms", float64(id)+0.25).Msg("served")
			}
		}
	case "zap":
		cfg := zap.NewProductionEncoderConfig()
		cfg.TimeKey = "time"
		cfg.MessageKey = "message"
		cfg.EncodeTime = zapcore.TimeEncoderOfLayout(layout)
		enc := zapcore.NewJSONEncoder(cfg)
		if row == "text" {
			enc = zapcore.NewConsoleEncoder(cfg)
		}
		l := zap.New(zapcore.NewCore(enc, zapcore.Lock(os.Stderr), zap.InfoLevel))
		if row == "shared" {
			l = l.With(zap.String("service", "api"), zap.Int("shard", 7))
		}
		run = func(start, end int) {
			for id := start; id < end; id++ {
				if row == "skip" {
					l.Debug("served", zap.String("path", path), zap.Int("id", id), zap.Float64("ms", float64(id)+0.25))
				} else {
					l.Info("served", zap.String("path", path), zap.Int("id", id), zap.Float64("ms", float64(id)+0.25))
				}
			}
		}
	case "slog":
		var h slog.Handler
		if row == "text" {
			h = slog.NewTextHandler(os.Stderr, nil)
		} else {
			h = slog.NewJSONHandler(os.Stderr, &slog.HandlerOptions{ReplaceAttr: func(groups []string, a slog.Attr) slog.Attr {
				if a.Key == slog.TimeKey {
					return slog.String(a.Key, a.Value.Time().Format(layout))
				}
				return a
			}})
		}
		l := slog.New(h)
		if row == "shared" {
			l = l.With("service", "api", "shard", 7)
		}
		level := slog.LevelInfo
		if row == "skip" {
			level = slog.LevelDebug
		}
		run = func(start, end int) {
			for id := start; id < end; id++ {
				l.LogAttrs(context.Background(), level, "served", slog.String("path", path), slog.Int("id", id), slog.Float64("ms", float64(id)+0.25))
			}
		}
	}
	if row == "many" {
		var wg sync.WaitGroup
		for i := range 8 {
			wg.Go(func() { run(i*n/8, (i+1)*n/8) })
		}
		wg.Wait()
	} else {
		run(0, n)
	}
}
