// Portions of this file follow the actions/scaleset Docker example.
// See NOTICE and THIRD_PARTY_NOTICES.md for attribution.
package main

import (
	"context"
	"encoding/hex"
	"errors"
	"fmt"
	"log/slog"
	"os"
	"strings"
	"sync/atomic"
	"time"

	"github.com/actions/scaleset"
	"github.com/actions/scaleset/listener"
	"github.com/docker/docker/api/types/container"
	"github.com/docker/docker/api/types/filters"
	dockerclient "github.com/docker/docker/client"
	"github.com/docker/docker/errdefs"
	"github.com/google/uuid"
)

const labelPrefix = "io.randomdevelopment.ci-fleet."

type Scaler struct {
	disk           *diskAdmission
	diagnostics    *diagnostics
	enrollment     *controllerEnrollment
	listenerPollAt atomic.Int64
	jobs           *jobObserver
	runners        runnerState
	dockerClient   *dockerclient.Client
	scalesetClient interface {
		GenerateJitRunnerConfig(context.Context, *scaleset.RunnerScaleSetJitRunnerSetting, int) (*scaleset.RunnerScaleSetJitRunnerConfig, error)
	}
	messageClient interface {
		AcquireJobs(context.Context, []int64) ([]int64, error)
	}
	assignedJobs        int
	logger              *slog.Logger
	config              Config
	scaleSetID          int
	maintenanceLockPath string
}

func (s *Scaler) HandleDesiredRunnerCount(ctx context.Context, count int) (int, error) {
	defer s.writeStatus()
	current := s.runners.count()
	target := min(s.config.MaxRunners, s.config.MinRunners+count)
	if target > current && !s.checkDisk() {
		return current, nil
	}
	if target > current && s.config.DockerNetworksPerRunner > 0 {
		available, err := s.availableNetworkRunnerSlots(ctx)
		if err != nil {
			if ctx.Err() == nil {
				s.diagnostics.record(networkUnknown)
			}
			s.logger.Error("runner creation blocked by Docker network headroom inspection", "error", err)
			return current, nil
		}
		// ponytail: double-count current job networks until ownership labels make attribution safe.
		target = min(target, available)
		if target <= current {
			if available > 0 {
				s.diagnostics.record(subnetReserve)
			}
			s.logger.Warn("runner creation blocked by Docker network low water")
		}
	}
	if target > current {
		lock, err := s.lockRunnerCreation()
		if err != nil {
			return current, err
		}
		if lock == nil {
			s.diagnostics.record(creationDeferred)
			s.logger.Info("runner creation deferred during Docker maintenance")
			return current, nil
		}
		defer lock.Close()
	}
	for i := current; i < target; i++ {
		if !s.checkDisk() {
			break
		}
		if _, err := s.startRunner(ctx); err != nil {
			return s.runners.count(), fmt.Errorf("start runner: %w", err)
		}
	}
	return s.runners.count(), nil
}

func (s *Scaler) checkDisk() bool {
	return s.disk == nil || s.diagnostics.admitDisk(s.disk)
}

func (s *Scaler) HandleJobStarted(ctx context.Context, job *scaleset.JobStarted) error {
	if !s.runners.markBusy(job.RunnerName) {
		missing, err := s.missingPriorRunner(ctx, job.RunnerName)
		if err != nil {
			return err
		}
		if missing {
			s.logger.Info("ignored late job start for removed runner", "runner", job.RunnerName, "jobID", job.JobID)
			return nil
		}
		return fmt.Errorf("job started for unknown runner %q", job.RunnerName)
	}
	s.writeStatus()
	s.logger.Info("job started", "runner", job.RunnerName, "jobID", job.JobID)
	return nil
}

func (s *Scaler) HandleJobCompleted(ctx context.Context, job *scaleset.JobCompleted) error {
	s.logger.Info("job completion received", "runner", job.RunnerName, "runnerID", job.RunnerID,
		"result", job.Result, "runnerAssignTime", job.RunnerAssignTime, "jobID", job.JobID,
		"runnerRequestID", job.RunnerRequestID, "workflowRunID", job.WorkflowRunID)
	// The pinned SDK documents cancellation of an assignment before a runner acquires it.
	if job.RunnerName == "" && job.Result == "canceled" && job.RunnerID == 0 && job.RunnerAssignTime.IsZero() &&
		job.JobID != "" && (job.RunnerRequestID > 0 || (job.RunnerRequestID == 0 && job.WorkflowRunID > 0)) {
		s.logger.Info("ignored unassigned canceled job completion", "jobID", job.JobID, "runnerRequestID", job.RunnerRequestID)
		return nil
	}
	id, cleanup, ok := s.runners.completion(job.RunnerName)
	if !ok {
		missing, err := s.missingPriorRunner(ctx, job.RunnerName)
		if err != nil {
			return err
		}
		if missing {
			s.logger.Info("ignored late job completion for removed runner", "runner", job.RunnerName, "jobID", job.JobID)
			return nil
		}
		return fmt.Errorf("job completed for unknown runner %q", job.RunnerName)
	}
	s.logger.Info("job completed", "runner", job.RunnerName, "jobID", job.JobID)
	if cleanup {
		if err := s.logAndRemove(ctx, job.RunnerName, id, true); err != nil {
			return err
		}
	}
	s.runners.forget(job.RunnerName, id)
	s.writeStatus()
	return nil
}

// The selected scale-set session can report runners removed before this controller started.
func (s *Scaler) missingPriorRunner(ctx context.Context, name string) (bool, error) {
	suffix, owned := strings.CutPrefix(name, "ci-fleet-"+s.config.FleetInstance+"-")
	if !owned || len(suffix) != 8 {
		return false, nil
	}
	if _, err := hex.DecodeString(suffix); err != nil {
		return false, nil
	}
	_, err := s.dockerClient.ContainerInspect(ctx, name)
	if errdefs.IsNotFound(err) {
		return true, nil
	}
	if err != nil {
		return false, fmt.Errorf("inspect untracked runner %q: %w", name, err)
	}
	return false, nil
}

func (s *Scaler) startRunner(ctx context.Context) (string, error) {
	name := fmt.Sprintf("ci-fleet-%s-%s", s.config.FleetInstance, uuid.NewString()[:8])
	jit, err := s.scalesetClient.GenerateJitRunnerConfig(ctx, &scaleset.RunnerScaleSetJitRunnerSetting{Name: name}, s.scaleSetID)
	if err != nil {
		if errors.Is(err, scaleset.UnauthorizedError) {
			s.diagnostics.record(authRejected)
		}
		return "", fmt.Errorf("generate JIT config: %w", err)
	}
	now := time.Now().UTC()
	environment := []string{"ACTIONS_RUNNER_INPUT_JITCONFIG=" + jit.EncodedJITConfig, "DOCKER_HOST=unix:///run/ci-fleet/locks/docker.sock"}
	if s.config.APTHTTPProxy != "" {
		environment = append(environment, "CI_FLEET_APT_CONFIG="+runnerAPTConfig)
	}
	labels := map[string]string{
		labelPrefix + "managed":    "true",
		labelPrefix + "kind":       "runner",
		labelPrefix + "instance":   s.config.FleetInstance,
		labelPrefix + "scale-set":  s.config.ScaleSetName,
		labelPrefix + "created-at": fmt.Sprint(now.Unix()),
		labelPrefix + "expires-at": fmt.Sprint(now.Add(s.config.RunnerTTL).Unix()),
	}
	created, err := s.dockerClient.ContainerCreate(ctx,
		&container.Config{
			Image: s.config.RunnerImage, User: "runner", Cmd: []string{"/home/runner/run.sh"},
			Env: environment, Labels: labels,
		},
		&container.HostConfig{
			Binds:       []string{"/run/lock/ci-fleet:/run/ci-fleet/locks", hostDockerProxySocket + ":/var/run/docker.sock"},
			GroupAdd:    []string{s.config.DockerGID},
			Resources:   container.Resources{Memory: s.config.RunnerMemory, NanoCPUs: s.config.RunnerCPUs * 1_000_000_000},
			LogConfig:   container.LogConfig{Type: "json-file", Config: map[string]string{"max-size": "10m", "max-file": "3"}},
			SecurityOpt: []string{"no-new-privileges=true"},
		}, nil, nil, name)
	if err != nil {
		return "", fmt.Errorf("create runner container: %w", err)
	}
	if err := s.configureRunnerAPT(ctx, created.ID); err != nil {
		if err := s.dockerClient.ContainerRemove(context.WithoutCancel(ctx), created.ID, container.RemoveOptions{Force: true}); err != nil && !errdefs.IsNotFound(err) {
			s.diagnostics.record(runnerCleanupFailed)
		}
		return "", err
	}
	if err := s.dockerClient.ContainerStart(ctx, created.ID, container.StartOptions{}); err != nil {
		if err := s.dockerClient.ContainerRemove(context.WithoutCancel(ctx), created.ID, container.RemoveOptions{Force: true}); err != nil && !errdefs.IsNotFound(err) {
			s.diagnostics.record(runnerCleanupFailed)
		}
		return "", fmt.Errorf("start runner container: %w", err)
	}
	s.runners.addIdle(name, created.ID)
	go s.watchRunner(context.WithoutCancel(ctx), name, created.ID)
	s.logger.Info("runner started", "runner", name, "containerID", created.ID)
	return name, nil
}

func (s *Scaler) watchRunner(ctx context.Context, name, id string) {
	exitObserved := false
	for {
		stopped, errors := s.dockerClient.ContainerWait(ctx, id, container.WaitConditionNotRunning)
		select {
		case err, ok := <-errors:
			if !s.runners.contains(name, id) {
				return
			}
			if !ok || !errdefs.IsNotFound(err) {
				if ok {
					s.logger.Warn("watch runner container", "runner", name, "error", err)
				}
				time.Sleep(time.Minute)
				continue
			}
		case response, ok := <-stopped:
			if !s.runners.contains(name, id) {
				return
			}
			if !ok || response.Error != nil {
				if ok {
					s.logger.Warn("watch runner container", "runner", name, "error", response.Error.Message)
				}
				time.Sleep(time.Minute)
				continue
			}
		}
		// Docker can wake a not-running waiter while the container is restarting.
		current, err := s.dockerClient.ContainerInspect(ctx, id)
		// A not-found inspection already proves this exact container is retired.
		gone := errdefs.IsNotFound(err)
		if !gone {
			if err != nil || current.State == nil {
				s.logger.Warn("inspect exited runner", "runner", name, "error", err)
				time.Sleep(time.Minute)
				continue
			}
			if current.State.Running || current.State.Restarting || current.State.Paused {
				continue
			}
		}
		if !exitObserved && s.runners.canObserveExit(name, id) {
			exitObserved = true
			if gone {
				s.jobs.runner(name, "gone")
			} else {
				s.diagnostics.record(runnerExited)
				s.jobs.runner(name, "exit")
			}
		}
		if !gone {
			if err := s.logAndRemove(ctx, name, id, false); err != nil {
				s.logger.Warn("retry exited runner cleanup", "runner", name, "error", err)
				time.Sleep(time.Minute)
				continue
			}
		}
		if !s.runners.markExited(name, id) {
			return
		}
		s.writeStatus()
		if exitObserved {
			s.logger.Warn("runner container no longer active before job completion", "runner", name)
		}
		time.AfterFunc(10*time.Minute, func() { s.runners.forgetExited(name, id) })
		return
	}
}

func (s *Scaler) recoverRunners(ctx context.Context) error {
	f := filters.NewArgs(
		filters.Arg("label", labelPrefix+"managed=true"),
		filters.Arg("label", labelPrefix+"kind=runner"),
		filters.Arg("label", labelPrefix+"instance="+s.config.FleetInstance),
		filters.Arg("label", labelPrefix+"scale-set="+s.config.ScaleSetName),
	)
	containers, err := s.dockerClient.ContainerList(ctx, container.ListOptions{All: true, Filters: f})
	if err != nil {
		return fmt.Errorf("list prior runner containers: %w", err)
	}
	for _, c := range containers {
		current, err := s.dockerClient.ContainerInspect(ctx, c.ID)
		if errdefs.IsNotFound(err) {
			continue
		}
		if err != nil {
			return fmt.Errorf("inspect prior runner: %w", err)
		}
		if current.Config == nil || current.State == nil {
			return fmt.Errorf("prior runner %s has no configuration or state", c.ID)
		}
		labels := current.Config.Labels
		if labels[labelPrefix+"managed"] != "true" || labels[labelPrefix+"kind"] != "runner" ||
			labels[labelPrefix+"instance"] != s.config.FleetInstance || labels[labelPrefix+"scale-set"] != s.config.ScaleSetName {
			continue
		}
		name := strings.TrimPrefix(current.Name, "/")
		if current.State.Running || current.State.Restarting || current.State.Paused {
			if name == "" {
				return fmt.Errorf("active prior runner %s has no name", c.ID)
			}
			// A surviving runner may already have a job whose start event was acknowledged.
			s.runners.addBusy(name, c.ID)
			s.jobs.runner(name, "recover")
			go s.watchRunner(context.WithoutCancel(ctx), name, c.ID)
			s.logger.Info("recovered active runner", "runner", name, "containerID", c.ID)
			continue
		}
		s.logger.Warn("removing stale runner from prior controller lifetime", "runner", name)
		if current.State.Status == "exited" || current.State.Status == "dead" {
			s.diagnostics.record(runnerExited)
		}
		if err := s.logAndRemove(ctx, name, c.ID, false); err != nil {
			return err
		}
		if name != "" {
			s.runners.addExited(name, c.ID)
			time.AfterFunc(10*time.Minute, func() { s.runners.forgetExited(name, c.ID) })
		}
	}
	return nil
}

func (s *Scaler) logAndRemove(ctx context.Context, name, id string, force bool) (removeErr error) {
	defer func() {
		if removeErr != nil {
			s.diagnostics.record(runnerCleanupFailed)
		}
	}()
	logs, err := s.dockerClient.ContainerLogs(ctx, id, container.LogsOptions{ShowStdout: true, ShowStderr: true, Timestamps: true, Tail: "2000"})
	if err == nil {
		_, _ = fmt.Fprintf(os.Stdout, "--- runner log: %s ---\n", name)
		if err := s.copyRunnerLogs(os.Stdout, logs); err != nil {
			s.logger.Warn("runner log collection incomplete", "runner", name)
		}
		_ = logs.Close()
	} else {
		s.logger.Warn("could not collect runner logs", "runner", name, "error", err)
	}
	if err := s.dockerClient.ContainerRemove(ctx, id, container.RemoveOptions{Force: force, RemoveVolumes: true}); err != nil && !errdefs.IsNotFound(err) {
		if !errdefs.IsConflict(err) || !strings.Contains(err.Error(), "removal of container "+id+" is already in progress") {
			return fmt.Errorf("remove runner %s: %w", name, err)
		}
		// Completion and exit cleanup can overlap; confirm the other removal finishes.
		waitCtx, cancel := context.WithTimeout(ctx, 30*time.Second)
		defer cancel()
		removed, errors := s.dockerClient.ContainerWait(waitCtx, id, container.WaitConditionRemoved)
		select {
		case result := <-removed:
			if result.Error != nil {
				return fmt.Errorf("wait for runner %s removal: %s", name, result.Error.Message)
			}
		case err := <-errors:
			if !errdefs.IsNotFound(err) {
				return fmt.Errorf("wait for runner %s removal: %w", name, err)
			}
		}
	}
	return nil
}

func (s *Scaler) shutdown(ctx context.Context) {
	defer s.writeStatus()
	for name, id := range s.runners.drain() {
		if err := s.logAndRemove(ctx, name, id, true); err != nil {
			s.logger.Error("runner shutdown failed", slog.String("runner", name), slog.String("error", err.Error()))
		}
	}
}

var _ listener.Scaler = (*Scaler)(nil)
