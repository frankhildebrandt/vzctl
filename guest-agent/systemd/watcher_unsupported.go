//go:build !linux

package systemd

import "context"

func startWatcher(context.Context, *Manager) {}
