//go:build darwin

package windows

func StartService() (bool, error) {
	return false, nil
}

func MonitorProcessExit() {}
