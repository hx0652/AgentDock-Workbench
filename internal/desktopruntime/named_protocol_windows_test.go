//go:build windows

package desktopruntime

import (
	"context"
	"path/filepath"
	"reflect"
	"testing"
)

func TestNamedTunnelUsesHTTP2AndQuickTunnelKeepsURL(t *testing.T) {
	for _, mode := range []string{"named", "quick"} {
		t.Run(mode, func(t *testing.T) {
			root := t.TempDir()
			bin := filepath.Join(root, "cloudflared.exe")
			rt := tunnelRuntime{root: root, mode: mode, manifest: Manifest{CloudflaredBinary: bin}}
			rt.settings.Port = 8765
			want := []string{bin, "--config", filepath.Join(root, "cloudflared-isolated.yml"), "tunnel", "--no-autoupdate"}
			if mode == "named" {
				rt.files.token = filepath.Join(root, "test-token.dpapi")
				if _, err := readOrCreateProtectedText(rt.files.token, tunnelTokenEntropy, 32, "隔离测试"); err != nil {
					t.Fatal(err)
				}
				want = append(want, "--protocol", "http2", "run")
			} else {
				want = append(want, "--url", "http://127.0.0.1:8765")
			}
			cmd, err := cloudflaredCommand(context.Background(), rt)
			if err != nil {
				t.Fatal(err)
			}
			if !reflect.DeepEqual(cmd.Args, want) {
				t.Fatalf("unexpected %s tunnel argument list", mode)
			}
		})
	}
}
