package selfupdate

import (
	"testing"

	"github.com/uvwt/agentdock/internal/buildinfo"
)

// 发行渠道和安装包身份必须一致，编译时保留既有的 Go 模块路径。
func TestForkReleaseChannel(t *testing.T) {
	const want = "https://api.github.com/repos/hx0652/AgentDock-Workbench/releases/latest"
	if defaultReleaseAPI != want {
		t.Fatalf("wrong release channel: %s", defaultReleaseAPI)
	}
	if cmp, valid := compareVersions(buildinfo.Version, "v1.1.9-hx.5"); !valid || cmp <= 0 {
		t.Fatalf("fork version %q must be newer than the original packages", buildinfo.Version)
	}
	if normalized := normalizeVersion(buildinfo.Version); normalized != "v"+buildinfo.Version {
		t.Fatalf("incompatible release tag %q", normalized)
	}
}
