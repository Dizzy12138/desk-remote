//go:build !android

package deskmesh

// Non-Android builds exist only to compile and test this package on a
// workstation or CI runner without the NDK.

func setProtect(Platform) {}

func updateDefaultRoute(string, string) {}
