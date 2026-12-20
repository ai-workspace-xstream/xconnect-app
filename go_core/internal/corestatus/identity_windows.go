package corestatus

import "golang.org/x/sys/windows"

// ProcessCreationTime identifies a generation of a Windows PID in FILETIME ticks.
func ProcessCreationTime(process windows.Handle) (uint64, error) {
	var creation, exit, kernel, user windows.Filetime
	if err := windows.GetProcessTimes(process, &creation, &exit, &kernel, &user); err != nil {
		return 0, err
	}
	return uint64(creation.HighDateTime)<<32 | uint64(creation.LowDateTime), nil
}
