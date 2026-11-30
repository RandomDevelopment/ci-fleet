package main

import (
	"sync"

	"github.com/actions/scaleset"
)

type runnerState struct {
	mu         sync.Mutex
	idle       map[string]string
	busy       map[string]string
	exited     map[string]string
	completing map[string]string
}

func newRunnerState() runnerState {
	return runnerState{idle: make(map[string]string), busy: make(map[string]string), exited: make(map[string]string), completing: make(map[string]string)}
}

func (r *runnerState) count() int {
	current, _ := r.counts()
	return current
}

func (r *runnerState) counts() (int, int) {
	r.mu.Lock()
	defer r.mu.Unlock()
	return len(r.idle) + len(r.busy), len(r.busy)
}

func (r *runnerState) addIdle(name, id string) {
	r.mu.Lock()
	defer r.mu.Unlock()
	r.idle[name] = id
}

func (r *runnerState) addBusy(name, id string) {
	r.mu.Lock()
	defer r.mu.Unlock()
	r.busy[name] = id
}

func (r *runnerState) addExited(name, id string) {
	r.mu.Lock()
	defer r.mu.Unlock()
	r.exited[name] = id
}

func (r *runnerState) markBusy(name string) bool {
	r.mu.Lock()
	defer r.mu.Unlock()
	id, ok := r.idle[name]
	if !ok {
		if _, ok := r.busy[name]; ok {
			return true
		}
		_, ok = r.exited[name]
		return ok
	}
	delete(r.idle, name)
	r.busy[name] = id
	return true
}

func (r *runnerState) isBusy(name string) bool {
	r.mu.Lock()
	defer r.mu.Unlock()
	_, ok := r.busy[name]
	return ok
}

func (r *runnerState) contains(name, expectedID string) bool {
	r.mu.Lock()
	defer r.mu.Unlock()
	return r.idle[name] == expectedID || r.busy[name] == expectedID || r.exited[name] == expectedID
}

func (r *runnerState) markExited(name, expectedID string) bool {
	r.mu.Lock()
	defer r.mu.Unlock()
	if id, ok := r.busy[name]; ok && id == expectedID {
		delete(r.busy, name)
		r.exited[name] = id
		return true
	}
	if id, ok := r.idle[name]; ok && id == expectedID {
		delete(r.idle, name)
		r.exited[name] = id
		return true
	}
	return false
}

func (r *runnerState) forgetExited(name, expectedID string) {
	r.mu.Lock()
	defer r.mu.Unlock()
	if r.exited[name] == expectedID {
		delete(r.exited, name)
		if r.completing[name] == expectedID {
			delete(r.completing, name)
		}
	}
}

func (r *runnerState) canObserveExit(name, id string) bool {
	r.mu.Lock()
	defer r.mu.Unlock()
	return r.completing[name] != id && (r.idle[name] == id || r.busy[name] == id)
}

// Stamp the entire authenticated batch before any callback can wait on Docker.
func (r *runnerState) observeCompletions(jobs []*scaleset.JobCompleted) {
	r.mu.Lock()
	defer r.mu.Unlock()
	for _, job := range jobs {
		if job != nil && job.RunnerName != "" {
			r.markCompletion(job.RunnerName)
		}
	}
}

func (r *runnerState) completion(name string) (string, bool, bool) {
	r.mu.Lock()
	defer r.mu.Unlock()
	return r.markCompletion(name)
}

func (r *runnerState) markCompletion(name string) (string, bool, bool) {
	if id, ok := r.busy[name]; ok {
		r.completing[name] = id
		return id, true, true
	}
	if id, ok := r.idle[name]; ok {
		r.completing[name] = id
		return id, true, true
	}
	if id, ok := r.exited[name]; ok {
		return id, false, true
	}
	return "", false, false
}

func (r *runnerState) forget(name, expectedID string) {
	r.mu.Lock()
	defer r.mu.Unlock()
	for _, runners := range []map[string]string{r.idle, r.busy, r.exited, r.completing} {
		if runners[name] == expectedID {
			delete(runners, name)
		}
	}
}

func (r *runnerState) drain() map[string]string {
	r.mu.Lock()
	defer r.mu.Unlock()
	all := make(map[string]string, len(r.idle)+len(r.busy)+len(r.exited))
	for name, id := range r.idle {
		all[name] = id
	}
	for name, id := range r.busy {
		all[name] = id
	}
	for name, id := range r.exited {
		all[name] = id
	}
	clear(r.idle)
	clear(r.busy)
	clear(r.exited)
	clear(r.completing)
	return all
}
