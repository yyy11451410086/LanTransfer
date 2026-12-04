//go:build darwin || linux

package main

import "os/exec"

func startProcess(path string) {
	_ = exec.Command("open", path).Start()
}
