package main

import (
	stdjson "encoding/json"
	"fmt"
	"log"
	"os"
	"path/filepath"
	"slices"
	"strings"

	v1 "k8s.io/api/core/v1"
	utilfeature "k8s.io/apiserver/pkg/util/feature"
	logsapi "k8s.io/component-base/logs/api/v1"
	metricsfeatures "k8s.io/component-base/metrics/features"
	"k8s.io/kubernetes/pkg/kubelet/config"
	kubetypes "k8s.io/kubernetes/pkg/kubelet/types"
	"k8s.io/kubernetes/pkg/securitycontext"
	"sigs.k8s.io/json"
)

type settings struct {
	Node string `json:"node"`
	// The directory that kubelet reads the manifests from.
	Source string   `json:"source"`
	Images []string `json:"images"`
	// File owner by host path.
	Secrets      map[string]int64 `json:"secrets"`
	FeatureGates map[string]bool  `json:"featureGates"`
}

type plan struct {
	Name    string   `json:"name"`
	UID     string   `json:"uid"`
	Secrets []string `json:"secrets"`
}

func check(s settings, path string) (*plan, error) {
	data, err := os.ReadFile(path)
	if err != nil {
		return nil, err
	}
	var raw v1.Pod
	if issues, err := json.UnmarshalStrict(data, &raw); err != nil {
		return nil, err
	} else if len(issues) != 0 {
		return nil, issues[0]
	}
	if raw.APIVersion != "v1" || raw.Kind != "Pod" || raw.Name != strings.TrimSuffix(filepath.Base(path), ".json") || raw.UID != "" || raw.Spec.NodeName != "" {
		return nil, fmt.Errorf("expected a v1 Pod named after its file without uid or nodeName")
	}
	if kubetypes.IsMirrorPod(&raw) {
		return nil, fmt.Errorf("remove the mirror Pod annotation %s from the local manifest", v1.MirrorPodAnnotationKey)
	}
	pod, err := config.DecodeLocalPod(s.Node, filepath.Join(s.Source, filepath.Base(path)), data)
	if err != nil {
		return nil, err
	}
	spec := pod.Spec
	if !spec.HostNetwork || spec.HostPID || spec.HostIPC || spec.DNSPolicy != v1.DNSDefault {
		return nil, fmt.Errorf("use hostNetwork and dnsPolicy Default in the private namespace without hostPID or hostIPC")
	}
	result := &plan{Name: raw.Name, UID: string(pod.UID), Secrets: []string{}}
	secretVolumes := map[string]string{}
	for _, v := range spec.Volumes {
		if v.EmptyDir != nil {
			continue
		}
		if v.HostPath != nil && v.HostPath.Type != nil {
			if *v.HostPath.Type == v1.HostPathDirectory && v.HostPath.Path == "/var/lib/idr-local-data/"+s.Node {
				continue
			}
			if _, declared := s.Secrets[v.HostPath.Path]; *v.HostPath.Type == v1.HostPathFile && declared {
				secretVolumes[v.Name] = v.HostPath.Path
				continue
			}
		}
		return nil, fmt.Errorf("volume %s needs emptyDir, a hostPath of type Directory with the local data directory, or one of type File with the path of a declared secret", v.Name)
	}
	for _, c := range slices.Concat(spec.InitContainers, spec.Containers) {
		if c.ImagePullPolicy != v1.PullNever || !slices.Contains(s.Images, c.Image) {
			return nil, fmt.Errorf("container %s needs a declared local image with imagePullPolicy Never", c.Name)
		}
		sc := c.SecurityContext
		if sc == nil || sc.AllowPrivilegeEscalation == nil || *sc.AllowPrivilegeEscalation ||
			(sc.Privileged != nil && *sc.Privileged) || sc.Capabilities == nil ||
			len(sc.Capabilities.Add) != 0 || !slices.Contains(sc.Capabilities.Drop, "ALL") {
			return nil, fmt.Errorf("container %s must drop ALL capabilities and disable privilege escalation", c.Name)
		}
		if c.Lifecycle != nil && c.Lifecycle.PreStop != nil {
			return nil, fmt.Errorf("container %s: handle the stop signal in place of the preStop hook, which does not run when a deployment replaces the Pod", c.Name)
		}
		for _, m := range c.VolumeMounts {
			path, secret := secretVolumes[m.Name]
			if !secret {
				continue
			}
			if !m.ReadOnly {
				return nil, fmt.Errorf("container %s: mount the secret volume %s with readOnly = true", c.Name, m.Name)
			}
			if uid, explicit := securitycontext.DetermineEffectiveRunAsUser(pod, &c); explicit && *uid != s.Secrets[path] {
				return nil, fmt.Errorf("container %s runs as user %d but only user %d can read secret %s", c.Name, *uid, s.Secrets[path], filepath.Base(path))
			}
			result.Secrets = append(result.Secrets, filepath.Base(path))
		}
	}
	slices.Sort(result.Secrets)
	result.Secrets = slices.Compact(result.Secrets)
	return result, nil
}

func main() {
	log.SetFlags(0)
	data, err := os.ReadFile(os.Args[1])
	if err != nil {
		log.Fatal(err)
	}
	var s settings
	if err := stdjson.Unmarshal(data, &s); err != nil {
		log.Fatal(err)
	}
	// Gates change the defaults of a manifest, and with them its UID. Kubelet
	// registers these two sets outside the packages that this program links.
	if err := logsapi.AddFeatureGates(utilfeature.DefaultMutableFeatureGate); err != nil {
		log.Fatal(err)
	}
	if err := metricsfeatures.AddFeatureGates(utilfeature.DefaultMutableFeatureGate); err != nil {
		log.Fatal(err)
	}
	if err := utilfeature.DefaultMutableFeatureGate.SetFromMap(s.FeatureGates); err != nil {
		log.Fatal(err)
	}
	dir := os.Args[2]
	files, err := os.ReadDir(dir)
	if err != nil {
		log.Fatal(err)
	}
	plans := []*plan{}
	for _, file := range files {
		pod, err := check(s, filepath.Join(dir, file.Name()))
		if err != nil {
			log.Fatalf("%s: %v", file.Name(), err)
		}
		plans = append(plans, pod)
	}
	if err := stdjson.NewEncoder(os.Stdout).Encode(plans); err != nil {
		log.Fatal(err)
	}
}
