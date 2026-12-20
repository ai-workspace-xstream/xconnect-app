//go:build windows

package main

import (
	"os"
	"testing"

	"go_core/internal/corestatus"

	"golang.org/x/sys/windows"
)

func TestOpenParentChecksProcessGeneration(t *testing.T) {
	creation, err := corestatus.ProcessCreationTime(windows.CurrentProcess())
	if err != nil {
		t.Fatal(err)
	}
	pid := uint32(os.Getpid())
	parent, err := openParent(pid, creation)
	if err != nil {
		t.Fatal(err)
	}
	defer windows.CloseHandle(parent)
	if state, err := windows.WaitForSingleObject(parent, 0); err != nil || state != uint32(windows.WAIT_TIMEOUT) {
		t.Fatalf("parent should be alive, got state %d and error %v", state, err)
	}

	if reused, err := openParent(pid, creation+1); err == nil {
		windows.CloseHandle(reused)
		t.Fatal("accepted parent PID with a different creation time")
	}
}
