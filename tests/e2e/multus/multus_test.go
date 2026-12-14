package multus

import (
	"flag"
	"fmt"

	"os"
	"strings"
	"testing"

	. "github.com/onsi/ginkgo/v2"
	. "github.com/onsi/gomega"
	"github.com/rancher/rke2/tests/e2e"
)

// Valid nodeOS: bento/ubuntu-26.04, opensuse/Leap-15.6.x86_64
var nodeOS = flag.String("nodeOS", "bento/ubuntu-26.04", "VM operating system")
var serverCount = flag.Int("serverCount", 1, "number of server nodes")
var agentCount = flag.Int("agentCount", 1, "number of agent nodes")
var ci = flag.Bool("ci", false, "running on CI")
var local = flag.Bool("local", false, "deploy a locally built RKE2")

// Environment Variables Info:
// E2E_RELEASE_VERSION=v1.23.1+rke2r1 or nil for latest commit from master

const (
	mnpServerSecondaryIP = "10.1.2.10"
	mnpServerURL         = "http://" + mnpServerSecondaryIP + ":8080/"
	mnpExpectedBody      = "mnp-ok"
)

func Test_E2Emultus(t *testing.T) {
	flag.Parse()
	RegisterFailHandler(Fail)
	suiteConfig, reporterConfig := GinkgoConfiguration()
	RunSpecs(t, "Validate multus Test Suite", suiteConfig, reporterConfig)
}

var tc *e2e.TestConfig
var _ = ReportAfterEach(e2e.GenReport)

// wget runs a short-timeout HTTP request from the given client pod.
func wget(pod, url string) (string, error) {
	cmd := "kubectl exec " + pod + " --kubeconfig=" + tc.KubeconfigFile + " -- wget -q -T 3 -O - " + url
	return e2e.RunCommand(cmd)
}

var _ = Describe("Verify multus Configuration", Ordered, func() {

	It("Starts up with no issues", func() {
		var err error
		if *local {
			tc, err = e2e.CreateLocalCluster(*nodeOS, *serverCount, *agentCount)
		} else {
			tc, err = e2e.CreateCluster(*nodeOS, *serverCount, *agentCount)
		}
		Expect(err).NotTo(HaveOccurred(), e2e.GetVagrantLog(err))
		By("CLUSTER CONFIG")
		By("OS: " + *nodeOS)
		By(tc.Status())
		tc.KubeconfigFile, err = e2e.GenKubeConfigFile(tc.Servers[0])
		Expect(err).NotTo(HaveOccurred())
	})

	It("Checks Node Status", func() {
		Eventually(func(g Gomega) {
			nodes, err := e2e.ParseNodes(tc.KubeconfigFile, false)
			g.Expect(err).NotTo(HaveOccurred())
			for _, node := range nodes {
				g.Expect(node.Status).Should(Equal("Ready"))
			}
		}, "620s", "5s").Should(Succeed())
		_, err := e2e.ParseNodes(tc.KubeconfigFile, true)
		Expect(err).NotTo(HaveOccurred())
	})

	It("Checks Pod Status", func() {
		Eventually(func(g Gomega) {
			pods, err := e2e.ParsePods(tc.KubeconfigFile, false)
			g.Expect(err).NotTo(HaveOccurred())
			for _, pod := range pods {
				if strings.Contains(pod.Name, "helm-install") {
					g.Expect(pod.Status).Should(Equal("Completed"), pod.Name)
				} else {
					g.Expect(pod.Status).Should(Equal("Running"), pod.Name)
				}
			}
		}, "420s", "5s").Should(Succeed())
		_, err := e2e.ParsePods(tc.KubeconfigFile, true)
		Expect(err).NotTo(HaveOccurred())
	})

	It("Verifies multus daemonset comes up", func() {
		Eventually(func() (string, error) {
			cmd := "kubectl get ds rke2-multus -n kube-system -o jsonpath='{.status.numberReady}' --kubeconfig=" + tc.KubeconfigFile
			return e2e.RunCommand(cmd)
		}, "120s", "5s").Should(ContainSubstring("2"))
	})

	It("Verifies whereabouts CRDs are installed", func() {
		for _, crd := range []string{
			"ippools.whereabouts.cni.cncf.io",
			"nodeslicepools.whereabouts.cni.cncf.io",
			"overlappingrangeipreservations.whereabouts.cni.cncf.io",
		} {
			Eventually(func() (string, error) {
				cmd := "kubectl get crd " + crd + " --kubeconfig=" + tc.KubeconfigFile
				return e2e.RunCommand(cmd)
			}, "120s", "5s").Should(ContainSubstring(crd), "whereabouts CRD not installed: "+crd)
		}
	})

	It("Verifies macvlan communication via multus is working", func() {
		_, err := tc.DeployWorkload("multus-pods.yaml")
		Expect(err).NotTo(HaveOccurred())
		cmd := "kubectl exec pod-macvlan --kubeconfig=" + tc.KubeconfigFile + " -- ping -c 1 -w 2 10.1.1.102"
		Eventually(func() (string, error) {
			return e2e.RunCommand(cmd)
		}, "20s", "3s").Should(ContainSubstring("0% packet loss"), "failed cmd: "+cmd)

	})

	It("Verifies the MultiNetworkPolicy CRD is installed", func() {
		crd := "multi-networkpolicies.k8s.cni.cncf.io"
		Eventually(func() (string, error) {
			cmd := "kubectl get crd " + crd + " --kubeconfig=" + tc.KubeconfigFile
			return e2e.RunCommand(cmd)
		}, "120s", "5s").Should(ContainSubstring(crd))
	})

	It("Verifies the multi-networkpolicy daemonset comes up on all nodes", func() {
		nodeCount := fmt.Sprint(len(tc.AllNodes()))
		Eventually(func() (string, error) {
			cmd := "kubectl get ds rke2-multus-mnp -n kube-system -o jsonpath='{.status.numberReady}' --kubeconfig=" + tc.KubeconfigFile
			res, err := e2e.RunCommand(cmd)
			return strings.TrimSpace(res), err
		}, "180s", "5s").Should(Equal(nodeCount))
	})

	It("Deploys macvlan workloads and verifies connectivity without a MultiNetworkPolicy", func() {
		_, err := tc.DeployWorkload("multinetpol-pods.yaml")
		Expect(err).NotTo(HaveOccurred())
		Eventually(func() (string, error) {
			cmd := "kubectl wait --for=condition=Ready pod/mnp-server pod/mnp-client-allowed pod/mnp-client-denied --timeout=10s --kubeconfig=" + tc.KubeconfigFile
			return e2e.RunCommand(cmd)
		}, "180s", "5s").Should(ContainSubstring("condition met"))

		for _, client := range []string{"mnp-client-allowed", "mnp-client-denied"} {
			Eventually(func() (string, error) {
				return wget(client, mnpServerURL)
			}, "60s", "5s").Should(ContainSubstring(mnpExpectedBody), client+" cannot reach server on secondary network")
		}
	})

	It("Applies a MultiNetworkPolicy and verifies only selected clients are allowed", func() {
		_, err := tc.DeployWorkload("multinetpol-policy.yaml")
		Expect(err).NotTo(HaveOccurred())

		Eventually(func() error {
			_, err := wget("mnp-client-denied", mnpServerURL)
			return err
		}, "120s", "5s").Should(HaveOccurred(), "mnp-client-denied still reaches server on secondary network")
		Consistently(func() error {
			_, err := wget("mnp-client-denied", mnpServerURL)
			return err
		}, "20s", "5s").Should(HaveOccurred(), "mnp-client-denied intermittently reaches server on secondary network")

		Eventually(func() (string, error) {
			return wget("mnp-client-allowed", mnpServerURL)
		}, "60s", "5s").Should(ContainSubstring(mnpExpectedBody), "mnp-client-allowed blocked on secondary network")
	})

	It("Verifies the primary network is not affected by the MultiNetworkPolicy", func() {
		cmd := "kubectl get pod mnp-server -o jsonpath='{.status.podIP}' --kubeconfig=" + tc.KubeconfigFile
		podIP, err := e2e.RunCommand(cmd)
		Expect(err).NotTo(HaveOccurred())
		podIP = strings.TrimSpace(podIP)
		Expect(podIP).NotTo(BeEmpty())
		Eventually(func() (string, error) {
			return wget("mnp-client-denied", "http://"+podIP+":8080/")
		}, "60s", "5s").Should(ContainSubstring(mnpExpectedBody), "mnp-client-denied blocked on primary network")
	})

	It("Removes the MultiNetworkPolicy and verifies connectivity is restored", func() {
		cmd := "kubectl delete -f ../resource_files/multinetpol-policy.yaml --kubeconfig=" + tc.KubeconfigFile
		res, err := e2e.RunCommand(cmd)
		Expect(err).NotTo(HaveOccurred(), res)
		Eventually(func() (string, error) {
			return wget("mnp-client-denied", mnpServerURL)
		}, "120s", "5s").Should(ContainSubstring(mnpExpectedBody), "mnp-client-denied still blocked after policy removal")
	})
})

var failed bool
var _ = AfterEach(func() {
	failed = failed || CurrentSpecReport().Failed()
})

var _ = AfterSuite(func() {
	if failed && !*ci {
		fmt.Println("FAILED!")
	} else {
		Expect(e2e.DestroyCluster()).To(Succeed())
		Expect(os.Remove(tc.KubeconfigFile)).To(Succeed())
	}
})
