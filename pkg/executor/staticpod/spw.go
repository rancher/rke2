package staticpod

import (
	"cmp"
	"context"
	"os"
	"path/filepath"
	"slices"
	"time"

	"github.com/k3s-io/k3s/pkg/agent/config"
	"github.com/k3s-io/k3s/pkg/agent/cri"
	"github.com/k3s-io/k3s/pkg/util/errors"
	"github.com/sirupsen/logrus"
	v1 "k8s.io/api/core/v1"
	"k8s.io/apimachinery/pkg/util/wait"
	"k8s.io/apimachinery/pkg/util/yaml"
	runtimeapi "k8s.io/cri-api/pkg/apis/runtime/v1"
	crierror "k8s.io/cri-api/pkg/errors"
	"k8s.io/klog/v2"
	kubecontainer "k8s.io/kubernetes/pkg/kubelet/container"
	runtimeutil "k8s.io/kubernetes/pkg/kubelet/kuberuntime/util"
	netutils "k8s.io/utils/net"
)

const (
	ContainerdSock = "/run/k3s/containerd/containerd.sock"
)

type ProfileMode int

const (
	ProfileModeNone ProfileMode = iota
	ProfileModeCIS
	ProfileModeETCD
)

func (c ProfileMode) isAnyMode() bool {
	return c != ProfileModeNone
}

func (c ProfileMode) isCISMode() bool {
	return c == ProfileModeCIS
}

type containerInfo struct {
	Config *runtimeapi.ContainerConfig `json:"config,omitempty"`
}

func PodManifestsDir(dataDir string) string {
	return filepath.Join(dataDir, "agent", config.DefaultPodManifestPath)
}

// reconcileStaticPods validates that the running pods for etcd and kube-apiserver match the static pod
// manifests provided in /var/lib/rancher/rke2/agent/pod-manifests. If any old pods are found, they are
// manually terminated, as the kubelet cannot be relied upon to terminate old pod when the apiserver is
// not available.
func reconcileStaticPods(ctx context.Context, containerRuntimeEndpoint, dataDir string) {
	if err := wait.PollUntilContextTimeout(ctx, 20*time.Second, 30*time.Minute, true, func(ctx context.Context) (bool, error) {
		if containerRuntimeEndpoint == "" {
			containerRuntimeEndpoint = ContainerdSock
		}
		conn, err := cri.Connection(ctx, containerRuntimeEndpoint)
		if err != nil {
			logrus.Infof("Waiting for cri connection: %v", err)
			return false, nil
		}
		cRuntime := runtimeapi.NewRuntimeServiceClient(conn)
		defer conn.Close()

		manifestDir := PodManifestsDir(dataDir)

		var unsyncedPods bool
		for _, pod := range []string{"etcd", "kube-apiserver"} {
			manifestFile := filepath.Join(manifestDir, pod+".yaml")
			if err := checkManifestDeployed(ctx, cRuntime, manifestFile); err != nil {
				if errors.Is(err, os.ErrNotExist) {
					// Since split-role servers exist, we don't care if no manifest is found
					continue
				}
				logrus.Infof("Pod for %s not synced (%v), retrying", pod, err)
				unsyncedPods = true
			} else {
				logrus.Infof("Pod for %s is synced", pod)
			}
		}
		return !unsyncedPods, nil
	}); err != nil && !errors.Is(err, context.Canceled) {
		logrus.Fatalf("Failed waiting for static pods to sync: %v", err)
	}
}

// checkManifestDeployed verifies that a single pod for this manifest is running with the current pod uid.
// Pod sandboxes with a different uid are removed and an error returned indicating that cleanup is in progress.
func checkManifestDeployed(ctx context.Context, cRuntime runtimeapi.RuntimeServiceClient, manifestFile string) error {
	f, err := os.Open(manifestFile)
	if err != nil {
		return errors.WithMessage(err, "failed to open manifest")
	}
	defer f.Close()

	pod := &v1.Pod{}
	decoder := yaml.NewYAMLToJSONDecoder(f)
	err = decoder.Decode(pod)
	if err != nil {
		return errors.WithMessage(err, "failed to decode manifest")
	}

	filter := &runtimeapi.PodSandboxFilter{
		LabelSelector: map[string]string{
			"component":                   pod.Labels["component"],
			"io.kubernetes.pod.namespace": pod.Namespace,
			"tier":                        pod.Labels["tier"],
		},
	}
	resp, err := cRuntime.ListPodSandbox(ctx, &runtimeapi.ListPodSandboxRequest{Filter: filter})
	if err != nil {
		return errors.WithMessage(err, "failed to list pod sandboxes")
	}

	podStatus := &kubecontainer.PodStatus{
		ID:              pod.UID,
		Name:            pod.Name,
		Namespace:       pod.Namespace,
		SandboxStatuses: []*runtimeapi.PodSandboxStatus{},
	}

	// sort sandboxes; PodSandboxChanged assumes that the first pod sandbox status in the list is the newest,
	// but containerd does not return them in any specific order.
	// Ref: https://github.com/kubernetes/kubernetes/blob/v1.28.2/pkg/kubelet/kuberuntime/kuberuntime_sandbox.go#L357-L362
	slices.SortFunc(resp.Items, podSandboxByCreatedThenID)

	// Get detailed pod sandbox status for any sandboxes associated with the current pod,
	// so that we can use kubelet runtime logic to determine which is the latest.
	// Ref: https://github.com/kubernetes/kubernetes/blob/v1.28.2/pkg/kubelet/kuberuntime/kuberuntime_manager.go#L1404
	matchingPodIdx := 0
	for _, podSandbox := range resp.Items {
		if podSandbox.Labels["io.kubernetes.pod.uid"] != string(pod.UID) {
			continue
		}
		statusResp, err := cRuntime.PodSandboxStatus(ctx, &runtimeapi.PodSandboxStatusRequest{PodSandboxId: podSandbox.Id})
		if crierror.IsNotFound(err) {
			continue
		}
		if err != nil {
			return errors.WithMessage(err, "failed to get pod sandbox status")
		}
		podStatus.SandboxStatuses = append(podStatus.SandboxStatuses, statusResp.Status)
		// only get pod IP from the latest sandbox
		if matchingPodIdx == 0 && statusResp.Status.State == runtimeapi.PodSandboxState_SANDBOX_READY {
			podStatus.IPs = determinePodSandboxIPs(statusResp.Status)
		}
		matchingPodIdx++
	}

	// Use kubelet runtime logic to find the latest pod sandbox
	newSandboxNeeded, _, sandboxID, _ := runtimeutil.PodSandboxChanged(klog.FromContext(ctx), pod, podStatus)

	// Remove any pod sandboxes that are not the latest
	var sandboxRemoved bool
	for _, podSandbox := range resp.Items {
		if podSandbox.Labels["io.kubernetes.pod.uid"] != string(pod.UID) || (sandboxID != "" && sandboxID != podSandbox.Id) {
			sandboxRemoved = true
			if _, err := cRuntime.RemovePodSandbox(ctx, &runtimeapi.RemovePodSandboxRequest{PodSandboxId: podSandbox.Id}); err != nil {
				logrus.Warnf("Failed to remove old %s pod sandbox: %v", pod.Name, err)
			}
		}
	}

	if sandboxRemoved {
		return errors.New("waiting for termination of old pod sandbox")
	}
	if newSandboxNeeded {
		if sandboxID != "" {
			return errors.New("pod sandbox has changed")
		}
		return errors.New("pod sandbox not found")
	}
	return nil
}

// determinePodSandboxIP determines the IP addresses of the given pod sandbox.
// The list may be empty if the pod uses host networking.
// Ref: https://github.com/kubernetes/kubernetes/blob/v1.28.2/pkg/kubelet/kuberuntime/kuberuntime_sandbox.go#L305
func determinePodSandboxIPs(podSandbox *runtimeapi.PodSandboxStatus) []string {
	podIPs := make([]string, 0)
	if podSandbox.Network == nil {
		return podIPs
	}

	// pick primary IP
	if len(podSandbox.Network.Ip) != 0 {
		if netutils.ParseIPSloppy(podSandbox.Network.Ip) == nil {
			return nil
		}
		podIPs = append(podIPs, podSandbox.Network.Ip)
	}

	// pick additional ips, if cri reported them
	for _, podIP := range podSandbox.Network.AdditionalIps {
		if nil == netutils.ParseIPSloppy(podIP.Ip) {
			return nil
		}
		podIPs = append(podIPs, podIP.Ip)
	}

	return podIPs
}

// podSandboxByCreatedThenID compares pod sandboxes in descending order by attempt, creation time, or ID.
// This will sort newer sandboxes (more attempts or newer creation time) first.
func podSandboxByCreatedThenID(a, b *runtimeapi.PodSandbox) int {
	if a.Metadata == nil || b.Metadata == nil || (a.Metadata.Attempt == b.Metadata.Attempt) {
		if c := cmp.Compare(b.CreatedAt, a.CreatedAt); c != 0 {
			return c
		}
		return cmp.Compare(b.Id, a.Id)
	}
	return cmp.Compare(b.Metadata.Attempt, a.Metadata.Attempt)
}
