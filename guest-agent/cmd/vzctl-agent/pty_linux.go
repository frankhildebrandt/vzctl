//go:build linux

package main

import (
	"fmt"
	"os"
	"syscall"
	"unsafe"
)

func openPTY() (ptm *os.File, pts *os.File, err error) {
	ptm, err = os.OpenFile("/dev/ptmx", os.O_RDWR|syscall.O_CLOEXEC, 0)
	if err != nil {
		return nil, nil, err
	}
	if err := unlockpt(ptm); err != nil {
		_ = ptm.Close()
		return nil, nil, err
	}
	name, err := ptsname(ptm)
	if err != nil {
		_ = ptm.Close()
		return nil, nil, err
	}
	pts, err = os.OpenFile(name, os.O_RDWR|syscall.O_NOCTTY, 0)
	if err != nil {
		_ = ptm.Close()
		return nil, nil, err
	}
	return ptm, pts, nil
}

func setPTYSize(ptm *os.File, cols, rows uint16) error {
	if cols == 0 {
		cols = 80
	}
	if rows == 0 {
		rows = 24
	}
	var size struct {
		Row    uint16
		Col    uint16
		Xpixel uint16
		Ypixel uint16
	}
	size.Row = rows
	size.Col = cols
	return ptyIoctl(ptm, syscall.TIOCSWINSZ, unsafe.Pointer(&size))
}

func unlockpt(f *os.File) error {
	var unlock int32
	return ptyIoctl(f, syscall.TIOCSPTLCK, unsafe.Pointer(&unlock))
}

func ptsname(f *os.File) (string, error) {
	var n uint32
	if err := ptyIoctl(f, syscall.TIOCGPTN, unsafe.Pointer(&n)); err != nil {
		return "", err
	}
	return fmt.Sprintf("/dev/pts/%d", n), nil
}

// ptyIoctl goes through SyscallConn because File.Fd would switch the PTY to
// blocking mode, after which Close no longer interrupts a pending Read.
func ptyIoctl(f *os.File, request uintptr, arg unsafe.Pointer) error {
	conn, err := f.SyscallConn()
	if err != nil {
		return err
	}
	var errno syscall.Errno
	if err := conn.Control(func(fd uintptr) {
		_, _, errno = syscall.Syscall(syscall.SYS_IOCTL, fd, request, uintptr(arg))
	}); err != nil {
		return err
	}
	if errno != 0 {
		return errno
	}
	return nil
}
