package podtemplate

import (
	"testing"

	v1 "k8s.io/api/core/v1"
)

func Test_UnitAddExtraMounts(t *testing.T) {
	tests := []struct {
		name         string
		mount        string
		wantReadOnly bool
		wantType     v1.HostPathType
		wantPath     string
		wantMount    string
	}{
		{
			name:         "read-only with explicit type",
			mount:        "/tmp/example.txt:/tmp/example.txt:ro:FileOrCreate",
			wantReadOnly: true,
			wantType:     v1.HostPathFileOrCreate,
			wantPath:     "/tmp/example.txt",
			wantMount:    "/tmp/example.txt",
		},
		{
			name:         "read-write with explicit type",
			mount:        "/tmp/example.txt:/tmp/example.txt:rw:FileOrCreate",
			wantReadOnly: false,
			wantType:     v1.HostPathFileOrCreate,
			wantPath:     "/tmp/example.txt",
			wantMount:    "/tmp/example.txt",
		},
		{
			name:         "read-only without type",
			mount:        "/nonexistent/src:/dest:ro",
			wantReadOnly: true,
			wantType:     v1.HostPathDirectoryOrCreate,
			wantPath:     "/nonexistent/src",
			wantMount:    "/dest",
		},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			p := &v1.Pod{Spec: v1.PodSpec{Containers: []v1.Container{{}}}}
			addExtraMounts(p, []string{tt.mount})
			if len(p.Spec.Volumes) != 1 || len(p.Spec.Containers[0].VolumeMounts) != 1 {
				t.Fatalf("expected 1 volume and 1 volume mount, got %d and %d", len(p.Spec.Volumes), len(p.Spec.Containers[0].VolumeMounts))
			}
			vol := p.Spec.Volumes[0]
			if vol.HostPath.Path != tt.wantPath {
				t.Errorf("HostPath.Path = %q, want %q", vol.HostPath.Path, tt.wantPath)
			}
			if *vol.HostPath.Type != tt.wantType {
				t.Errorf("HostPath.Type = %q, want %q", *vol.HostPath.Type, tt.wantType)
			}
			vm := p.Spec.Containers[0].VolumeMounts[0]
			if vm.MountPath != tt.wantMount {
				t.Errorf("MountPath = %q, want %q", vm.MountPath, tt.wantMount)
			}
			if vm.ReadOnly != tt.wantReadOnly {
				t.Errorf("ReadOnly = %v, want %v", vm.ReadOnly, tt.wantReadOnly)
			}
		})
	}
}
