package main

import (
	"encoding/json"
	"errors"
	"io"
	"log/slog"
	"os"
	"time"

	"github.com/actions/scaleset"
	"golang.org/x/sys/unix"
)

const diagnosticLimit = 8192
const diagnosticsParent = "/run/ci-fleet/locks"

type failureCode string

const (
	authConfiguration   failureCode = "github_auth_configuration"
	authRejected        failureCode = "github_auth_rejected"
	enrollmentFailed    failureCode = "github_enrollment_failed"
	scaleSetMismatch    failureCode = "scale_set_mismatch"
	dockerUnavailable   failureCode = "controller_docker_unavailable"
	imageUnverified     failureCode = "runner_image_unverified"
	diskBlocked         failureCode = "disk_admission_blocked"
	diskUnknown         failureCode = "disk_admission_unknown"
	networkUnknown      failureCode = "subnet_inspection_unavailable"
	subnetReserve       failureCode = "subnet_reserve"
	subnetExhausted     failureCode = "subnet_exhausted"
	creationDeferred    failureCode = "runner_creation_deferred"
	runnerExited        failureCode = "runner_exit"
	runnerCleanupFailed failureCode = "runner_cleanup_failed"
)

var failureCodes = []failureCode{authConfiguration, authRejected, enrollmentFailed, scaleSetMismatch, dockerUnavailable,
	imageUnverified, diskBlocked, diskUnknown, networkUnknown, subnetReserve, subnetExhausted,
	creationDeferred, runnerExited, runnerCleanupFailed}

type failureTimes struct {
	First int64 `json:"first_at"`
	Last  int64 `json:"last_at"`
}

type diagnosticFile struct {
	Version    int                          `json:"version"`
	Controller string                       `json:"controller"`
	Failures   map[failureCode]failureTimes `json:"failures"`
}

type diagnosticEvent struct {
	code failureCode
	at   int64
}

type diagnostics struct {
	events chan diagnosticEvent
	done   chan struct{}
	closed chan struct{}
}

func startDiagnostics(private, parent, controller string, logger *slog.Logger) *diagnostics {
	if !jobScope.MatchString(controller) {
		return nil
	}
	d := &diagnostics{make(chan diagnosticEvent, 32), make(chan struct{}), make(chan struct{})}
	go func() {
		defer close(d.done)
		observer, err := openJobDirectory(private)
		if err != nil {
			if !jobHistoryAbsent(err) {
				logger.Warn("worker diagnostics unavailable")
			}
			return
		}
		observer.Close()
		dir, err := openDiagnosticDirectory(parent)
		if err != nil {
			logger.Warn("worker diagnostics unavailable")
			return
		}
		defer dir.Close()
		failed := false
		save := func(event diagnosticEvent) {
			if err := saveDiagnostic(dir, controller, event); err != nil && !failed {
				logger.Warn("worker diagnostics write failed")
				failed = true
			}
		}
		for {
			select {
			case event := <-d.events:
				save(event)
			case <-d.closed:
				for range len(d.events) {
					save(<-d.events)
				}
				return
			}
		}
	}()
	return d
}

func (d *diagnostics) record(code failureCode) {
	if d == nil {
		return
	}
	select {
	case d.events <- diagnosticEvent{code, time.Now().Unix()}:
	default:
	}
}

func (d *diagnostics) admitDisk(disk *diskAdmission) bool {
	switch disk.checkState() {
	case "ready":
		return true
	case "unknown":
		d.record(diskUnknown)
	default:
		d.record(diskBlocked)
	}
	return false
}

func (d *diagnostics) stop() {
	if d == nil {
		return
	}
	close(d.closed)
	timer := time.NewTimer(jobStartupBudget)
	defer timer.Stop()
	select {
	case <-d.done:
	case <-timer.C:
	}
}

func githubFailure(err error) failureCode {
	switch {
	case errors.Is(err, errScaleSetMismatch):
		return scaleSetMismatch
	case errors.Is(err, scaleset.UnauthorizedError):
		return authRejected
	default:
		return enrollmentFailed
	}
}

// The existing maintenance bind survives controller replacement. Keep observations
// outside the job store so older controllers can still open it after rollback.
func openDiagnosticDirectory(parent string) (*os.File, error) {
	const flags = unix.O_DIRECTORY | unix.O_RDONLY | unix.O_CLOEXEC | unix.O_NOFOLLOW
	fd, err := unix.Open(parent, flags, 0)
	if err != nil {
		return nil, err
	}
	defer unix.Close(fd)
	var info unix.Stat_t
	if err := unix.Fstat(fd, &info); err != nil || info.Uid != 0 || info.Mode&0022 != 0 {
		return nil, errUnsafeJobHistory
	}
	if err := unix.Mkdirat(fd, "diagnostics", 0700); err != nil && !errors.Is(err, unix.EEXIST) {
		return nil, err
	}
	child, err := unix.Openat(fd, "diagnostics", flags, 0)
	if err != nil {
		return nil, err
	}
	if err := unix.Fstat(child, &info); err != nil || info.Uid != 0 ||
		info.Mode != unix.S_IFDIR|0700 || jobNoACL(child) != nil {
		unix.Close(child)
		return nil, errUnsafeJobHistory
	}
	return os.NewFile(uintptr(child), "diagnostics"), nil
}

func saveDiagnostic(dir *os.File, controller string, event diagnosticEvent) error {
	const name = "diagnostics.json"
	const staged = name + ".tmp"
	fd := int(dir.Fd())
	if err := unix.Flock(fd, unix.LOCK_EX|unix.LOCK_NB); err != nil {
		return err
	}
	defer unix.Flock(fd, unix.LOCK_UN)
	result := diagnosticFile{1, controller, make(map[failureCode]failureTimes)}
	file, err := openJobFile(dir, name, unix.O_RDONLY, diagnosticLimit)
	if err == nil {
		var previous diagnosticFile
		raw, readErr := io.ReadAll(io.LimitReader(file, diagnosticLimit+1))
		file.Close()
		if readErr != nil {
			return readErr
		}
		if json.Unmarshal(raw, &previous) == nil && previous.Version == 1 && previous.Controller == controller {
			for _, code := range failureCodes {
				times := previous.Failures[code]
				if times.First > 0 && times.First <= times.Last {
					result.Failures[code] = times
				}
			}
		}
	} else if !jobHistoryAbsent(err) {
		return err
	}
	times := result.Failures[event.code]
	if times.First == 0 {
		times.First = event.at
	}
	times.First = min(times.First, event.at)
	times.Last = max(times.Last, event.at)
	if times == result.Failures[event.code] {
		return nil
	}
	result.Failures[event.code] = times
	if err := unix.Unlinkat(fd, staged, 0); err != nil && !jobHistoryAbsent(err) {
		return err
	}
	next, err := openJobFile(dir, staged, unix.O_WRONLY|unix.O_CREAT|unix.O_EXCL, diagnosticLimit)
	if err != nil {
		return err
	}
	defer next.Close()
	defer unix.Unlinkat(fd, staged, 0)
	if err := json.NewEncoder(next).Encode(result); err != nil {
		return err
	}
	if err := next.Sync(); err != nil {
		return err
	}
	if err := unix.Renameat(fd, staged, fd, name); err != nil {
		return err
	}
	return dir.Sync()
}
