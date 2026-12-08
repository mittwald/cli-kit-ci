package main

import (
	"bytes"
	"strings"
	"testing"
)

func TestRootPrintsGreeting(t *testing.T) {
	root := newRoot()
	var out bytes.Buffer
	root.SetOut(&out)
	root.SetArgs(nil)
	if err := root.Execute(); err != nil {
		t.Fatal(err)
	}
	if !strings.HasPrefix(out.String(), "hello from ") {
		t.Errorf("output = %q", out.String())
	}
}

func TestCompletionScripts(t *testing.T) {
	for _, shell := range []string{"bash", "zsh", "fish", "powershell"} {
		root := newRoot()
		var out bytes.Buffer
		root.SetOut(&out)
		root.SetArgs([]string{"completion", shell})
		if err := root.Execute(); err != nil || out.Len() == 0 {
			t.Errorf("completion %s: %v, %d bytes", shell, err, out.Len())
		}
	}
}
