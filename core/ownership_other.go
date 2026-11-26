//go:build !(darwin || linux) || android

package core

func checkElevatedHome(homeDir string) error { return nil }

func initOwnership(homeDir string) {}

func scheduleReclaimOwnership() {}

func reclaimDirOwnership(path string) {}
