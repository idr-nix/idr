// Kubernetes checks quantities and resolves the CPU reservation after CRI
// startup. Check the same inputs before selecting a worker generation.
package main

import (
	"encoding/json"
	"flag"
	"fmt"
	"log"
	"os"
	"path/filepath"
	"sort"
	"strings"

	jsonpatch "gopkg.in/evanphx/json-patch.v4"
	"k8s.io/apimachinery/pkg/api/resource"
	utilfeature "k8s.io/apiserver/pkg/util/feature"
	cliflag "k8s.io/component-base/cli/flag"
	logsapi "k8s.io/component-base/logs/api/v1"
	metricsfeatures "k8s.io/component-base/metrics/features"
	kubelet "k8s.io/kubelet/config/v1beta1"
	"k8s.io/kubernetes/pkg/kubelet/cm/cpumanager"
	"k8s.io/kubernetes/pkg/kubelet/cm/topologymanager"
	"k8s.io/kubernetes/pkg/kubelet/eviction"
	evictionapi "k8s.io/kubernetes/pkg/kubelet/eviction/api"
	kjson "sigs.k8s.io/json"
)

func merge(base, data []byte, staticCPU bool) ([]byte, error) {
	var patch map[string]any
	if problems, err := kjson.UnmarshalStrict(data, &patch); err != nil {
		return nil, err
	} else if len(problems) != 0 {
		return nil, problems[0]
	}
	if patch["apiVersion"] != "kubelet.config.k8s.io/v1beta1" || patch["kind"] != "KubeletConfiguration" {
		return nil, fmt.Errorf("expected a v1beta1 KubeletConfiguration")
	}
	for field, value := range patch {
		switch field {
		case "apiVersion", "kind", "maxPods", "podPidsLimit":
		case "systemReserved", "kubeReserved":
			if staticCPU {
				// A null map deletes even a CPU reservation from the base.
				resources, ok := value.(map[string]any)
				if _, cpu := resources["cpu"]; !ok || cpu {
					return nil, fmt.Errorf("declare static CPU reservations in settings so changes require a drain")
				}
			}
		default:
			return nil, fmt.Errorf("unsupported budget override %q", field)
		}
	}
	return jsonpatch.MergePatch(base, data)
}

func cpuOptions(cfg *kubelet.KubeletConfiguration) error {
	gates := utilfeature.DefaultMutableFeatureGate
	if err := logsapi.AddFeatureGates(gates); err != nil {
		return err
	}
	if err := metricsfeatures.AddFeatureGates(gates); err != nil {
		return err
	}
	if err := gates.SetFromMap(cfg.FeatureGates); err != nil {
		return err
	}
	options, err := cpumanager.NewStaticPolicyOptions(cfg.CPUManagerPolicyOptions)
	if err != nil {
		return err
	}
	// ValidateStaticPolicyOptions also needs the real socket and NUMA counts.
	if options.AlignBySocket && cfg.TopologyManagerPolicy == topologymanager.PolicySingleNumaNode {
		return fmt.Errorf("align-by-socket is incompatible with single-numa-node")
	}
	return nil
}

type overrides struct {
	hard                           map[string]string
	ignoreEviction, partial, print bool
	maxPodsLimit                   int
	addCPU, addMemory              int64
}

// The value of --system-reserved, which replaces the configured map.
func (o overrides) systemReserved(cfg *kubelet.KubeletConfiguration) string {
	reserved := map[string]resource.Quantity{}
	for name, value := range cfg.SystemReserved {
		reserved[name] = resource.MustParse(value)
	}
	for name, q := range map[string]*resource.Quantity{
		"cpu":    resource.NewMilliQuantity(o.addCPU, resource.DecimalSI),
		"memory": resource.NewQuantity(o.addMemory, resource.BinarySI),
	} {
		if !q.IsZero() {
			sum := reserved[name]
			sum.Add(*q)
			reserved[name] = sum
		}
	}
	names := make([]string, 0, len(reserved))
	for name := range reserved {
		names = append(names, name)
	}
	sort.Strings(names)
	pairs := make([]string, len(names))
	for i, name := range names {
		q := reserved[name]
		pairs[i] = name + "=" + q.String()
	}
	return strings.Join(pairs, ",")
}

func (o overrides) memory(cfg *kubelet.KubeletConfiguration, expected resource.Quantity, configDir bool) error {
	// mergeKubeletConfigurations round-trips the typed base through JSON
	// only with --config-dir. This can make 1.5Gi convertible as 1536Mi.
	// Budget files cannot override reservedMemory.
	if configDir {
		data, err := json.Marshal(cfg.ReservedMemory)
		if err != nil {
			return err
		}
		cfg.ReservedMemory = nil
		if err := json.Unmarshal(data, &cfg.ReservedMemory); err != nil {
			return err
		}
	}
	var numa resource.Quantity
	for _, reservation := range cfg.ReservedMemory {
		for name, q := range reservation.Limits {
			// parseResourceList cannot reserve huge pages for Node Allocatable.
			if name != "memory" && !q.IsZero() {
				return fmt.Errorf("reservedMemory cannot reserve %s on NUMA node %d", name, reservation.NumaNode)
			}
			if _, ok := q.AsInt64(); !ok {
				return fmt.Errorf("reservedMemory on NUMA node %d cannot convert %s to int64 bytes", reservation.NumaNode, name)
			}
			numa.Add(q)
		}
	}
	if o.partial {
		return nil
	}
	if !o.ignoreEviction {
		hard := cfg.EvictionHard
		if o.hard != nil {
			hard = o.hard
		} else if hard == nil {
			hard = eviction.DefaultEvictionHard
		} else if cfg.MergeDefaultEvictionSettings != nil && *cfg.MergeDefaultEvictionSettings {
			for key, value := range eviction.DefaultEvictionHard {
				if _, ok := hard[key]; !ok {
					hard[key] = value
				}
			}
		}
		thresholds, err := eviction.ParseThresholdConfig(nil, hard, nil, nil, nil)
		if err != nil {
			return err
		}
		for _, threshold := range thresholds {
			if threshold.Signal == evictionapi.SignalMemoryAvailable {
				if threshold.Value.Quantity == nil {
					return nil // Percentages depend on the target's capacity.
				}
				expected.Add(*threshold.Value.Quantity)
			}
		}
	}
	if !numa.Equal(expected) {
		return fmt.Errorf("reservedMemory totals %s, expected %s for system, kube and hard eviction reservations", numa.String(), expected.String())
	}
	return nil
}

func (o overrides) check(base, dir string, required []string) error {
	data, err := os.ReadFile(base)
	if err != nil {
		return err
	}
	var policy struct {
		CPUManagerPolicy   string
		ReservedSystemCPUs string
	}
	if err := json.Unmarshal(data, &policy); err != nil {
		return err
	}
	staticCPU := policy.CPUManagerPolicy == "static"
	if dir != "" {
		// Like kubelet's WalkDir, use lexical order and never follow a
		// directory symlink. Reject entries kubelet would silently skip.
		if fi, err := os.Lstat(dir); err != nil || !fi.IsDir() {
			return fmt.Errorf("expected a real budget directory at %s", dir)
		}
		files, err := os.ReadDir(dir)
		if err != nil {
			return err
		}
		if len(files) == 0 {
			return fmt.Errorf("missing worker budget in %s", dir)
		}
		for _, f := range files {
			file := filepath.Join(dir, f.Name())
			if !f.Type().IsRegular() || filepath.Ext(file) != ".conf" {
				return fmt.Errorf("expected a regular .conf file at %s", file)
			}
			patch, err := os.ReadFile(file)
			if err != nil {
				return err
			}
			data, err = merge(data, patch, staticCPU)
			if err != nil {
				return fmt.Errorf("%s: %w", file, err)
			}
		}
	}

	var effective kubelet.KubeletConfiguration
	if err := json.Unmarshal(data, &effective); err != nil {
		return err
	}
	if effective.MaxPods < 0 {
		return fmt.Errorf("maxPods must not be negative")
	}
	// Kubelet defaults an unset maxPods to 110.
	if pods := effective.MaxPods; o.maxPodsLimit > 0 && !o.partial && (pods > int32(o.maxPodsLimit) || (pods == 0 && o.maxPodsLimit < 110)) {
		return fmt.Errorf("maxPods exceeds the %d Pods that the worker can run", o.maxPodsLimit)
	}
	if staticCPU {
		if err := cpuOptions(&effective); err != nil {
			return err
		}
		required = append(required, "cpu")
	}
	var memory resource.Quantity
	positive := map[string]bool{"cpu": policy.ReservedSystemCPUs != "" || o.addCPU > 0, "memory": o.addMemory > 0}
	for _, reservations := range []map[string]string{effective.SystemReserved, effective.KubeReserved} {
		for name, value := range reservations {
			switch name {
			case "cpu", "memory", "ephemeral-storage", "pid":
			default:
				return fmt.Errorf("cannot reserve %q", name)
			}
			q, err := resource.ParseQuantity(value)
			if err != nil || q.Sign() < 0 {
				return fmt.Errorf("invalid %s reservation %q", name, value)
			}
			if name == "cpu" {
				// cmd/kubelet/app/server.go: parseResourceList rounds each
				// CPU quantity to millicores before adding the reservations.
				q.SetMilli((q.ScaledValue(resource.Micro) + 500) / 1000)
			} else if name == "memory" {
				memory.Add(q)
			}
			positive[name] = positive[name] || q.Sign() > 0
		}
	}
	for _, name := range required {
		if !positive[name] {
			return fmt.Errorf("worker needs a positive %s reservation", name)
		}
	}
	if effective.MemoryManagerPolicy == "Static" {
		if err := o.memory(&effective, memory, o.partial || dir != ""); err != nil {
			return err
		}
	}
	if o.print {
		fmt.Println(o.systemReserved(&effective))
	}
	return nil
}

func main() {
	log.SetFlags(0)
	var opts overrides
	flag.BoolVar(&opts.partial, "partial", false, "the base still needs a budget")
	flag.IntVar(&opts.maxPodsLimit, "max-pods-limit", 0, "reject an effective maxPods above this number of Pods")
	flag.BoolVar(&opts.ignoreEviction, "experimental-allocatable-ignore-eviction", false, "exclude hard eviction reservations")
	flag.Var(cliflag.NewLangleSeparatedMapStringString(&opts.hard), "eviction-hard", "override hard eviction thresholds")
	flag.Int64Var(&opts.addCPU, "add-cpu-millis", 0, "CPU to reserve for the system beyond the configuration, in millicores")
	flag.Int64Var(&opts.addMemory, "add-memory-bytes", 0, "memory to reserve for the system beyond the configuration")
	flag.BoolVar(&opts.print, "print-system-reserved", false, "print the effective system reservation with the additions")
	flag.Parse()
	if flag.NArg() < 2 {
		log.Fatal("expected base configuration, budget directory and optional required resources")
	}
	if err := opts.check(flag.Arg(0), flag.Arg(1), flag.Args()[2:]); err != nil {
		log.Fatal(err)
	}
}
