package main

import (
	"encoding/json"
	"errors"
	"log/slog"
	"os"
	"path/filepath"
	"testing"

	"github.com/actions/scaleset"
	"golang.org/x/sys/unix"
)

func TestWorkerDiagnosticsSurviveControllerRestart(t *testing.T) {
	private := jobFixture(t)
	parent := t.TempDir()
	for _, event := range []diagnosticEvent{
		{runnerExited, 100}, {runnerCleanupFailed, 103}, {runnerExited, 108},
	} {
		recorder := startDiagnostics(private, parent, "example", slog.New(slog.DiscardHandler))
		recorder.events <- event
		close(recorder.closed)
		<-recorder.done
	}
	path := filepath.Join(parent, "diagnostics", "diagnostics.json")
	raw, err := os.ReadFile(path)
	if err != nil {
		t.Fatal(err)
	}
	var recorded diagnosticFile
	if err := json.Unmarshal(raw, &recorded); err != nil {
		t.Fatal(err)
	}
	if recorded.Controller != "example" || len(recorded.Failures) != 2 ||
		recorded.Failures[runnerExited] != (failureTimes{100, 108}) ||
		recorded.Failures[runnerCleanupFailed] != (failureTimes{103, 103}) {
		t.Fatalf("wrong retained evidence: %+v", recorded)
	}
	dir, err := openDiagnosticDirectory(parent)
	if err != nil {
		t.Fatal(err)
	}
	defer dir.Close()
	if err := unix.Flock(int(dir.Fd()), unix.LOCK_EX|unix.LOCK_NB); err != nil {
		t.Fatal(err)
	}
	recorder := startDiagnostics(private, parent, "example", slog.New(slog.DiscardHandler))
	recorder.record(subnetExhausted)
	close(recorder.closed)
	<-recorder.done
	after, err := os.ReadFile(path)
	if err != nil || string(after) != string(raw) {
		t.Fatal("diagnostic write contention changed the committed evidence")
	}
	history := fixtureHistory(t, private)
	history.close()

	for input, want := range map[error]failureCode{
		scaleset.UnauthorizedError:            authRejected,
		errScaleSetMismatch:                   scaleSetMismatch,
		errors.New("untrusted response body"): enrollmentFailed,
	} {
		if got := githubFailure(input); got != want {
			t.Fatalf("githubFailure(%v) = %s, want %s", input, got, want)
		}
	}
}
