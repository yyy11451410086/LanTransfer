//go:build windows

package main

import "os/exec"

func startProcess(path string) {
	_ = exec.Command("explorer", path).Start()
}
