//go:build ignore

// A one-off: copy this next to ../go/server.go, without the build tag, to get a CPU profile of that server through runtime/pprof, written to go.prof on SIGTERM.
// It's the standard way to look inside a Go program, and works where ../prof.c doesn't, since Go doesn't use libc.
package main

import (
	"os"
	"os/signal"
	"runtime/pprof"
	"syscall"
)

func init() {
	file, err := os.Create("go.prof")
	if err != nil {
		panic(err)
	}
	pprof.StartCPUProfile(file)
	stop := make(chan os.Signal, 1)
	signal.Notify(stop, syscall.SIGTERM)
	go func() {
		<-stop
		pprof.StopCPUProfile()
		file.Close()
		os.Exit(0)
	}()
}
