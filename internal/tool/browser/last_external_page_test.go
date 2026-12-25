package browser

import (
	"testing"

	"github.com/chromedp/cdproto/target"
)

func TestKeepOnlyLastOwnedExternalPage(t *testing.T) {
	owned := map[target.ID]struct{}{"owned": {}}
	mine := &target.Info{Type: "page", TargetID: "owned"}
	user := &target.Info{Type: "page", TargetID: "user"}
	worker := &target.Info{Type: "worker", TargetID: "worker"}
	if !needsExternalPage([]*target.Info{worker, mine}, owned) {
		t.Fatal("worker cannot keep browser open")
	}
	for _, tabs := range [][]*target.Info{nil, {worker}, {mine, user}, {user, mine}, {user}} {
		if needsExternalPage(tabs, owned) {
			t.Fatalf("unexpected extra tab for %v", tabs)
		}
	}
}
