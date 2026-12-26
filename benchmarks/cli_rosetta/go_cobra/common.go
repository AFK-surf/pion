package main

// The parts of relman-min (SPEC.md) both Go versions share in spirit; each
// version keeps its own copy so it builds on its own.

import (
	"bytes"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"io/fs"
	"net/http"
	"os"
	"os/exec"
	"os/signal"
	"path/filepath"
	"syscall"
	"time"
	"unicode/utf8"
)

type exitCode int

func fail(asJSON bool, msg string) exitCode {
	if asJSON {
		b, _ := json.Marshal(map[string]string{"error": msg})
		fmt.Fprintln(os.Stderr, string(b))
	} else {
		fmt.Fprintln(os.Stderr, "relman-min: "+msg)
	}
	return 1
}

// encode marshals without Go's HTML escaping of <, > and &.
func encode(v any) string {
	var buf bytes.Buffer
	e := json.NewEncoder(&buf)
	e.SetEscapeHTML(false)
	_ = e.Encode(v)
	return string(bytes.TrimRight(buf.Bytes(), "\n"))
}

func api(asJSON bool, url, token string) exitCode {
	req, err := http.NewRequest("GET", url, nil)
	if err != nil {
		return fail(asJSON, err.Error())
	}
	if token != "" {
		req.Header.Set("Authorization", "Bearer "+token)
	}
	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		return fail(asJSON, err.Error())
	}
	defer resp.Body.Close()
	body, err := io.ReadAll(resp.Body)
	if err != nil {
		return fail(asJSON, err.Error())
	}
	if asJSON {
		fmt.Println("{\"status\":" + fmt.Sprint(resp.StatusCode) + ",\"body\":" + encode(string(body)) + "}")
	} else {
		os.Stdout.Write(body)
	}
	if resp.StatusCode < 200 || resp.StatusCode > 299 {
		return 1
	}
	return 0
}

func download(asJSON bool, url, output string) exitCode {
	resp, err := http.Get(url)
	if err != nil {
		return fail(asJSON, err.Error())
	}
	defer resp.Body.Close()
	if resp.StatusCode < 200 || resp.StatusCode > 299 {
		return fail(asJSON, fmt.Sprintf("%s: HTTP %d", url, resp.StatusCode))
	}
	// A new file beside the target, created exclusively under a unique name
	// (never another file that happens to be there).
	f, err := os.CreateTemp(filepath.Dir(output), filepath.Base(output)+".*.part")
	tmp := ""
	if err == nil {
		tmp = f.Name()
		// Written and closed, not synced to disk (as std/fetch and curl).
		_, err = io.Copy(f, resp.Body)
		if cerr := f.Close(); err == nil {
			err = cerr
		}
	}
	if err == nil {
		err = os.Rename(tmp, output)
	}
	if err != nil {
		if tmp != "" {
			os.Remove(tmp)
		}
		return fail(asJSON, err.Error())
	}
	return 0
}

type pair struct{ k, v string }

func configPath() string {
	if p := os.Getenv("RELMAN_MIN_CONFIG"); p != "" {
		return p
	}
	d, _ := os.UserConfigDir()
	return filepath.Join(d, "relman-min", "config.json")
}

// load reads the flat object keeping its key order (Go maps have none).
func load(path string) ([]pair, error) {
	b, err := os.ReadFile(path)
	if errors.Is(err, fs.ErrNotExist) {
		return nil, nil // only a missing file is an empty config
	}
	if err != nil {
		return nil, err
	}
	dec := json.NewDecoder(bytes.NewReader(b))
	if t, err := dec.Token(); err != nil || t != json.Delim('{') {
		return nil, fmt.Errorf("%s: not a JSON object", path)
	}
	var out []pair
	for dec.More() {
		k, err := dec.Token()
		if err != nil {
			return nil, err
		}
		var v string
		if err := dec.Decode(&v); err != nil {
			return nil, err
		}
		out = append(out, pair{k.(string), v})
	}
	// The closing brace, then nothing but whitespace.
	if t, err := dec.Token(); err != nil || t != json.Delim('}') {
		return nil, fmt.Errorf("%s: not a JSON object", path)
	}
	if _, err := dec.Token(); err != io.EOF {
		return nil, fmt.Errorf("%s: not a JSON object", path)
	}
	return out, nil
}

func config(asJSON bool, key string, value *string) exitCode {
	path := configPath()
	doc, err := load(path)
	if err != nil {
		return fail(asJSON, err.Error())
	}
	if value == nil {
		for _, p := range doc {
			if p.k == key {
				fmt.Println(encode(p.v))
				return 0
			}
		}
		return fail(asJSON, key+": not set")
	}
	// (a command line can carry any bytes; written as JSON they would turn
	// into U+FFFD and could become another key)
	if !utf8.ValidString(key) || !utf8.ValidString(*value) {
		return fail(asJSON, "the key and the value must be valid UTF-8")
	}
	var next []pair
	for _, p := range doc {
		if p.k != key {
			next = append(next, p)
		}
	}
	next = append(next, pair{key, *value})
	var buf bytes.Buffer
	buf.WriteByte('{')
	for i, p := range next {
		if i > 0 {
			buf.WriteByte(',')
		}
		buf.WriteString(encode(p.k) + ":" + encode(p.v))
	}
	buf.WriteByte('}')
	dir := filepath.Dir(path)
	if err := os.MkdirAll(dir, 0o755); err != nil {
		return fail(asJSON, err.Error())
	}
	// Written to a new file created exclusively beside the config, then
	// renamed over it.
	f, err := os.CreateTemp(dir, ".config.json.*.tmp")
	if err != nil {
		return fail(asJSON, err.Error())
	}
	_, err = f.Write(buf.Bytes())
	if cerr := f.Close(); err == nil {
		err = cerr
	}
	if err == nil {
		err = os.Chmod(f.Name(), 0o644)
	}
	if err == nil {
		err = os.Rename(f.Name(), path)
	}
	if err != nil {
		os.Remove(f.Name())
		return fail(asJSON, err.Error())
	}
	return 0
}

func run(asJSON bool, command []string) exitCode {
	sigs := make(chan os.Signal, 1)
	signal.Notify(sigs, syscall.SIGINT, syscall.SIGTERM)
	cmd := exec.Command(command[0], command[1:]...)
	cmd.Stdin, cmd.Stdout, cmd.Stderr = os.Stdin, os.Stdout, os.Stderr
	cmd.SysProcAttr = &syscall.SysProcAttr{Setpgid: true}
	if err := cmd.Start(); err != nil {
		return fail(asJSON, err.Error())
	}
	done := make(chan error, 1)
	go func() { done <- cmd.Wait() }()
	select {
	case <-done:
		st := cmd.ProcessState.Sys().(syscall.WaitStatus)
		if st.Signaled() {
			return exitCode(128 + int(st.Signal()))
		}
		return exitCode(st.ExitStatus())
	case s := <-sigs:
		syscall.Kill(-cmd.Process.Pid, syscall.SIGTERM)
		select {
		case <-done:
		case <-time.After(5 * time.Second):
			syscall.Kill(-cmd.Process.Pid, syscall.SIGKILL)
			<-done
		}
		return exitCode(128 + int(s.(syscall.Signal)))
	}
}
