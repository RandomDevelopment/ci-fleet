// Portions of this file follow the actions/scaleset Docker example.
// See NOTICE and THIRD_PARTY_NOTICES.md for attribution.
package main

import (
	"context"
	"errors"
	"fmt"
	"log/slog"
	"os"
	"os/signal"
	"regexp"
	"runtime"
	"strings"

	"github.com/docker/docker/api/types/image"
	"syscall"
	"time"

	"github.com/actions/scaleset"
	"github.com/actions/scaleset/listener"
	dockerclient "github.com/docker/docker/client"
)

var (
	version   = "dev"
	commitSHA = "unknown"
)

func main() {
	ctx, cancel := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	defer cancel()
	var err error
	switch {
	case len(os.Args) == 1:
		err = run(ctx)
	case len(os.Args) == 2 && os.Args[1] == "--delete-idle-scale-set":
		err = deleteIdleScaleSet(ctx)
	case len(os.Args) == 2 && os.Args[1] == "--docker-socket-proxy":
		err = runDockerSocketProxy(ctx)
	case len(os.Args) == 2 && os.Args[1] == "--check-docker-socket-proxy":
		err = checkDockerSocketProxy(ctx)
	default:
		err = fmt.Errorf("unsupported arguments")
	}
	if err != nil {
		fmt.Fprintln(os.Stderr, err)
		os.Exit(1)
	}
}

func run(ctx context.Context) error {
	logger := slog.New(slog.NewJSONHandler(os.Stdout, &slog.HandlerOptions{Level: slog.LevelInfo}))
	diagnostics := startDiagnostics(jobPrivateDirectory, diagnosticsParent, strings.TrimSpace(os.Getenv("CI_FLEET_INSTANCE")), logger)
	defer diagnostics.stop()
	cfg, err := configFromEnv()
	if err != nil {
		if errors.Is(err, errGitHubKey) {
			diagnostics.record(authConfiguration)
		}
		return fmt.Errorf("configuration: %w", err)
	}
	client, err := cfg.scaleSetClient()
	if err != nil {
		diagnostics.record(authConfiguration)
		return fmt.Errorf("create scale-set client: %w", err)
	}
	set, err := ensureScaleSet(ctx, cfg, client)
	if err != nil {
		if ctx.Err() == nil {
			diagnostics.record(githubFailure(err))
		}
		return err
	}
	matchedAt := time.Now().Unix()
	client.SetSystemInfo(systemInfo(set.ID))
	stoppedNormally := false
	defer func() {
		if !stoppedNormally {
			return
		}
		if err := client.DeleteRunnerScaleSet(context.WithoutCancel(ctx), set.ID); err != nil {
			logger.Error("delete runner scale set", "scaleSetID", set.ID, "error", err)
		}
	}()

	docker, err := dockerclient.NewClientWithOpts(dockerclient.FromEnv, dockerclient.WithAPIVersionNegotiation())
	if err != nil {
		if ctx.Err() == nil {
			diagnostics.record(dockerUnavailable)
		}
		return fmt.Errorf("create Docker client: %w", err)
	}
	defer docker.Close()
	if _, err := docker.Ping(ctx); err != nil {
		if ctx.Err() == nil {
			diagnostics.record(dockerUnavailable)
		}
		return fmt.Errorf("ping Docker: %w", err)
	}
	runnerImage, err := docker.ImageInspect(ctx, cfg.RunnerImage)
	if err != nil {
		if ctx.Err() == nil {
			diagnostics.record(imageUnverified)
		}
		return fmt.Errorf("inspect runner image %q (build it before starting the controller): %w", cfg.RunnerImage, err)
	}

	if err := verifiedRunnerImage(cfg.RunnerImage, runnerImage, commitSHA, runtime.GOARCH); err != nil {
		diagnostics.record(imageUnverified)
		return err
	}

	disk := newDiskAdmission(cfg.FleetInstance)
	scaler := &Scaler{disk: disk, diagnostics: diagnostics, runners: newRunnerState(), dockerClient: docker, scalesetClient: client, logger: logger, config: cfg, scaleSetID: set.ID}
	hostname, err := os.Hostname()
	if err != nil {
		return fmt.Errorf("get hostname: %w", err)
	}
	session, err := client.MessageSessionClient(ctx, set.ID, cfg.FleetInstance+"@"+hostname)
	if err != nil {
		if ctx.Err() == nil {
			diagnostics.record(githubFailure(err))
		}
		return fmt.Errorf("create message session: %w", err)
	}
	defer session.Close(context.Background())
	scaler.messageClient = session
	scaler.enrollment = &controllerEnrollment{
		ConfigCommit: os.Getenv("CI_FLEET_CONFIG_REF"), ScaleSetName: set.Name, RoutingLabels: cfg.Labels,
		MatchedAt: matchedAt, SessionOpenedAt: time.Now().Unix(),
	}
	l, err := listener.New(diskAwareSession{Client: session, disk: disk, diagnostics: diagnostics, pollAt: &scaler.listenerPollAt}, listener.Config{ScaleSetID: set.ID, MaxRunners: cfg.MaxRunners, Logger: logger.WithGroup("listener")})
	if err != nil {
		return fmt.Errorf("create listener: %w", err)
	}
	scaler.jobs = startJobObserver(ctx, jobPrivateDirectory, cfg.FleetInstance, set.Name, logger)
	if err := scaler.recoverRunners(ctx); err != nil {
		scaler.jobs.stop(false)
		return err
	}
	disk.check()
	scaler.writeStatus()
	statusTicker := time.NewTicker(time.Minute)
	defer statusTicker.Stop()
	go scaler.publishStatus(ctx, statusTicker.C)
	logger.Info("controller ready", "scaleSet", cfg.ScaleSetName, "minRunners", cfg.MinRunners, "maxRunners", cfg.MaxRunners)
	err = l.Run(ctx, scaler)
	scaler.jobs.stop(ctx.Err() != nil && (err == nil || errors.Is(err, context.Canceled)))
	if err != nil && !errors.Is(err, context.Canceled) {
		if ctx.Err() == nil && errors.Is(err, scaleset.UnauthorizedError) {
			diagnostics.record(authRejected)
		}
		return fmt.Errorf("listener: %w", err)
	}
	scaler.shutdown(context.WithoutCancel(ctx))
	stoppedNormally = true
	return nil
}

// The installer proves content once. Startup only checks that immutable target.
func verifiedRunnerImage(reference string, inspected image.InspectResponse, revision, architecture string) error {
	if !regexp.MustCompile(`^sha256:[0-9a-f]{64}$`).MatchString(reference) || inspected.ID != reference {
		return fmt.Errorf("runner image must resolve to its verified immutable runtime ID")
	}
	if inspected.Config == nil || inspected.Config.Labels["org.opencontainers.image.revision"] != revision ||
		inspected.Os != "linux" || inspected.Architecture != architecture {
		return fmt.Errorf("runner image source or platform differs from the verified runtime")
	}
	return nil
}
