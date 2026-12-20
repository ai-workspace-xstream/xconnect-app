//go:build windows

// xconnect-core keeps libXray and its Wintun resources in a Windows process
// separate from Flutter.
package main

import (
	"errors"
	"flag"
	"fmt"
	"os"
	"time"

	"go_core/internal/corestatus"

	"github.com/xtls/libxray/xray"
	"golang.org/x/sys/windows"
)

func main() {
	configPath := flag.String("config", "", "path to the Xray JSON configuration")
	statusPath := flag.String("startup-status", "", "path to the startup state file")
	parentPID := flag.Uint("parent-pid", 0, "desktop app process ID")
	parentCreation := flag.Uint64("parent-creation-time", 0, "desktop app process creation FILETIME")
	flag.Parse()

	err := run(*configPath, *statusPath, uint32(*parentPID), *parentCreation)
	if err != nil {
		// Full engine errors can include configuration values.
		fmt.Fprintln(os.Stderr, "desktop_core_failed")
		os.Exit(1)
	}
}

func run(configPath, statusPath string, parentPID uint32, parentCreation uint64) (err error) {
	ready := false
	defer func() {
		if err != nil && !ready && statusPath != "" {
			_ = corestatus.Write(statusPath, corestatus.Failure(err))
		}
	}()
	if configPath == "" {
		return errors.New("missing -config")
	}

	// The session launcher must identify its parent before the core can change
	// networking. Keep the handle for the lifetime of the session, so PID
	// reuse after the parent exits cannot change which process we observe.
	parent, err := openParent(parentPID, parentCreation)
	if err != nil {
		return err
	}
	defer windows.CloseHandle(parent)

	stopRequestPath := ""
	if statusPath != "" {
		creation, err := corestatus.ProcessCreationTime(windows.CurrentProcess())
		if err != nil {
			return err
		}
		stopRequestPath = corestatus.StopRequestPath(statusPath, uint32(os.Getpid()), creation)
	}

	config, err := os.ReadFile(configPath)
	if err != nil {
		return err
	}
	if state, err := windows.WaitForSingleObject(parent, 0); err != nil || state != uint32(windows.WAIT_TIMEOUT) {
		return errors.New("desktop parent exited before tunnel startup")
	}
	if err := xray.RunXray(string(config)); err != nil {
		return err
	}
	// Both the stop request and process-exit event go through the same
	// libXray cleanup, including an exit during RunXray startup.
	defer func() { err = errors.Join(err, xray.StopXray()) }()
	if state, err := windows.WaitForSingleObject(parent, 0); err != nil || state != uint32(windows.WAIT_TIMEOUT) {
		return errors.New("desktop parent exited during tunnel startup")
	}
	if statusPath != "" {
		if err := corestatus.Write(statusPath, corestatus.Status{Phase: "ready"}); err != nil {
			return err
		}
	}
	ready = true

	for {
		state, err := windows.WaitForSingleObject(parent, uint32((200 * time.Millisecond).Milliseconds()))
		if err != nil {
			return err
		}
		if state == windows.WAIT_OBJECT_0 {
			return nil
		}
		if stopRequestPath != "" {
			if err := os.Remove(stopRequestPath); err == nil {
				return nil
			}
		}
	}
}

func openParent(pid uint32, expectedCreation uint64) (windows.Handle, error) {
	if pid == 0 || expectedCreation == 0 {
		return 0, errors.New("missing desktop parent identity")
	}
	handle, err := windows.OpenProcess(windows.SYNCHRONIZE|windows.PROCESS_QUERY_LIMITED_INFORMATION, false, pid)
	if err != nil {
		return 0, err
	}
	actualCreation, err := corestatus.ProcessCreationTime(handle)
	if err != nil || actualCreation != expectedCreation {
		_ = windows.CloseHandle(handle)
		return 0, errors.New("desktop parent process identity changed")
	}
	return handle, nil
}
