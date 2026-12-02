package sshcore

import (
	"context"
	"errors"
	"fmt"
	"path"
	"regexp"
	"strconv"
	"strings"
	"unicode"
)

func (t Target) Check(ctx context.Context, timeout int) error {
	_, _, err := t.run(ctx, timeout, "true")
	return err
}

type Overview struct {
	Hostname         string    `json:"hostname"`
	OS               string    `json:"os"`
	Kernel           string    `json:"kernel"`
	Arch             string    `json:"arch"`
	UptimeSeconds    float64   `json:"uptime_seconds"`
	LoadAverage      []float64 `json:"load_average"`
	CPUCores         int       `json:"cpu_cores"`
	MemoryKiB        int64     `json:"memory_total_kib"`
	RootAvailableKiB int64     `json:"root_available_kib"`
}

// Fixed-format records let the caller distinguish an unsupported OS or an
// incomplete SSH response from a machine genuinely reporting zero usage.
const overviewCommand = `set -e
export LC_ALL=C
uname -n
if [ -r /etc/os-release ]; then (. /etc/os-release; printf '%s\n' "${PRETTY_NAME:-Linux}"); else uname -s; fi
uname -r
uname -m
awk '{print $1}' /proc/uptime
awk '{print $1, $2, $3}' /proc/loadavg
getconf _NPROCESSORS_ONLN
awk '/^MemTotal:/ {print $2}' /proc/meminfo
df -Pk / | awk 'NR == 2 {print $4}'`

func (t Target) SystemOverview(ctx context.Context, timeout int) (Overview, error) {
	raw, truncated, err := t.run(ctx, timeout, overviewCommand)
	if err != nil {
		return Overview{}, err
	}
	lines := strings.Split(strings.TrimSpace(raw), "\n")
	bad := errors.New("incomplete Linux system overview")
	if len(lines) != 9 || truncated {
		return Overview{}, bad
	}
	v := Overview{Hostname: lines[0], OS: lines[1], Kernel: lines[2], Arch: lines[3]}
	if v.UptimeSeconds, err = strconv.ParseFloat(lines[4], 64); err != nil {
		return Overview{}, bad
	}
	for _, item := range strings.Fields(lines[5]) {
		load, err := strconv.ParseFloat(item, 64)
		if err != nil {
			return Overview{}, bad
		}
		v.LoadAverage = append(v.LoadAverage, load)
	}
	if len(v.LoadAverage) != 3 {
		return Overview{}, bad
	}
	if v.CPUCores, err = strconv.Atoi(lines[6]); err != nil {
		return Overview{}, bad
	}
	if v.MemoryKiB, err = strconv.ParseInt(lines[7], 10, 64); err != nil {
		return Overview{}, bad
	}
	if v.RootAvailableKiB, err = strconv.ParseInt(lines[8], 10, 64); err != nil {
		return Overview{}, bad
	}
	return v, nil
}

type Process struct {
	PID    int     `json:"pid"`
	User   string  `json:"user"`
	CPU    float64 `json:"cpu_percent"`
	Memory float64 `json:"memory_percent"`
	Name   string  `json:"name"`
}
type Processes struct {
	Items     []Process `json:"items"`
	Truncated bool      `json:"truncated"`
}

func (t Target) ProcessSnapshot(ctx context.Context, sortBy string, limit, timeout int) (Processes, error) {
	if limit < 1 || limit > 50 {
		return Processes{}, errors.New("limit must be 1..50")
	}
	order, ok := map[string]string{"cpu": "-pcpu", "memory": "-pmem"}[sortBy]
	if !ok {
		return Processes{}, errors.New("sort_by must be cpu or memory")
	}
	// comm shows the process name without arguments that might contain tokens.
	raw, cut, err := t.run(ctx, timeout, "LC_ALL=C ps -eo pid=,user=,pcpu=,pmem=,comm= --sort="+order+" | head -n "+strconv.Itoa(limit))
	if err != nil {
		return Processes{}, err
	}
	result := Processes{Items: []Process{}, Truncated: cut}
	for _, line := range strings.Split(strings.TrimSpace(raw), "\n") {
		f := strings.Fields(line)
		if len(f) < 5 {
			return Processes{}, errors.New("incomplete Linux process list (procps required)")
		}
		pid, e1 := strconv.Atoi(f[0])
		cpu, e2 := strconv.ParseFloat(f[2], 64)
		mem, e3 := strconv.ParseFloat(f[3], 64)
		if e1 != nil || e2 != nil || e3 != nil {
			return Processes{}, errors.New("invalid process statistics")
		}
		result.Items = append(result.Items, Process{pid, f[1], cpu, mem, strings.Join(f[4:], " ")})
	}
	return result, nil
}

var unitPattern = regexp.MustCompile(`^[A-Za-z0-9_][A-Za-z0-9@._:-]{0,127}$`)

func ValidLogSource(source string) bool {
	return unitPattern.MatchString(source) || (path.IsAbs(source) && path.Clean(source) == source &&
		len(source) <= 4096 && !strings.ContainsFunc(source, unicode.IsControl))
}

type Logs struct {
	Source    string   `json:"source"`
	Lines     []string `json:"lines"`
	Truncated bool     `json:"truncated"`
}

func (t Target) ServiceLogs(ctx context.Context, source string, lines int, contains string, timeout int) (Logs, error) {
	if !ValidLogSource(source) || lines < 1 || lines > 500 || len(contains) > 256 || strings.ContainsFunc(contains, unicode.IsControl) {
		return Logs{}, errors.New("invalid log source, line count or filter")
	}
	quoted := "'" + strings.ReplaceAll(source, "'", "'\\''") + "'"
	command := fmt.Sprintf("journalctl --no-pager -o short-iso -n %d -u %s", lines, quoted)
	if path.IsAbs(source) {
		command = fmt.Sprintf("tail -n %d -- %s", lines, quoted)
	}
	raw, cut, err := t.run(ctx, timeout, command)
	if err != nil {
		return Logs{}, err
	}
	result := Logs{Source: source, Lines: []string{}, Truncated: cut}
	if raw != "" {
		for _, line := range strings.Split(strings.TrimSuffix(raw, "\n"), "\n") {
			if strings.Contains(line, contains) {
				result.Lines = append(result.Lines, line)
			}
		}
	}
	return result, nil
}
