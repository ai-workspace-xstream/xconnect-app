package embedded

import "github.com/xtls/libxray/xray"

// RunXrayFromJSON keeps the byte-oriented bridge API while libXray owns the
// engine lifecycle and cleans up a partially started instance.
func RunXrayFromJSON(data []byte) error {
	return xray.RunXray(string(data))
}

func GetXrayState() bool {
	return xray.GetXrayState()
}

func StopXray() error {
	return xray.StopXray()
}
