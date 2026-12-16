// Upstream runc shim with two changes during task creation on workers in a
// user namespace of their own:
//   - In a Pod with a user namespace of its own, the root file system and the
//     volumes that the host mounted come from mounts that the host mapped to
//     the Pod's IDs, since neither the worker nor runc may map them.
//   - A host network container in the worker's user namespace inherits the
//     worker's network namespace and sees its /sys, read-only.
//
// On the host only Nix handlers use it. There it passes the Pod's mappings
// to the overlay mount and to runc for the read-only store mounts.
package main

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"time"
	"unsafe"

	task "github.com/containerd/containerd/api/runtime/task/v3"
	"github.com/containerd/containerd/v2/cmd/containerd-shim-runc-v2/manager"
	_ "github.com/containerd/containerd/v2/cmd/containerd-shim-runc-v2/task/plugin"
	"github.com/containerd/containerd/v2/internal/userns"
	"github.com/containerd/containerd/v2/pkg/shim"
	"github.com/containerd/containerd/v2/plugins"
	"github.com/containerd/log"
	"github.com/containerd/plugin"
	"github.com/containerd/plugin/registry"
	"github.com/containerd/ttrpc"
	specs "github.com/opencontainers/runtime-spec/specs-go"
	"golang.org/x/sys/unix"
)

const (
	configPath = "/run/idr-worker/views.json"
	slotSize   = 65536
	// Kubelet's first Pod slot in worker coordinates: the worker keeps 0–65535.
	firstSlot = 65536
	// Storage replaces a placeholder once kubelet has assigned the slot.
	placeholderWait = 10 * time.Second
)

type view struct {
	Name     string `json:"name"`
	Path     string `json:"path"`
	Writable bool   `json:"writable"`
	Mapping  string `json:"mapping"`
}

type config struct {
	Version int    `json:"version"`
	Root    string `json:"root"`
	Views   []view `json:"views"`
}

type adapter struct{}

func main() {
	registry.Register(&plugin.Registration{
		Type:   plugins.TTRPCPlugin,
		ID:     "idr-views",
		InitFn: func(*plugin.InitContext) (any, error) { return adapter{}, nil },
	})
	shim.RunShim(context.Background(), manager.NewShimManager("io.containerd.runc.v2"))
}

func (adapter) UnaryServerInterceptor() ttrpc.UnaryServerInterceptor {
	return func(ctx context.Context, u ttrpc.Unmarshaler, info *ttrpc.UnaryServerInfo, next ttrpc.Method) (any, error) {
		if !strings.HasSuffix(info.FullMethod, "/Create") {
			return next(ctx, u)
		}
		var cleanup []func()
		defer func() {
			for i := len(cleanup) - 1; i >= 0; i-- {
				cleanup[i]()
			}
		}()
		return next(ctx, func(v any) error {
			if err := u(v); err != nil {
				return err
			}
			req, ok := v.(*task.CreateTaskRequest)
			if !ok {
				return nil
			}
			undo, err := adapt(ctx, req)
			cleanup = append(cleanup, undo...)
			if err != nil {
				log.G(ctx).WithError(err).WithField("id", req.ID).Error("idr: cannot prepare the container's mounts")
			}
			return err
		})
	}
}

func loadConfig() (*config, error) {
	data, err := os.ReadFile(configPath)
	if errors.Is(err, os.ErrNotExist) {
		return nil, nil
	}
	if err != nil {
		return nil, err
	}
	var c config
	if err := json.Unmarshal(data, &c); err != nil {
		return nil, err
	}
	if c.Version != 1 {
		return nil, fmt.Errorf("unknown view configuration version %d", c.Version)
	}
	return &c, nil
}

func adapt(ctx context.Context, req *task.CreateTaskRequest) ([]func(), error) {
	cfg, err := loadConfig()
	if err != nil {
		return nil, err
	}
	path := filepath.Join(req.Bundle, "config.json")
	original, err := os.ReadFile(path)
	if err != nil {
		return nil, err
	}
	// Keep every field this shim does not know as it is.
	var doc map[string]json.RawMessage
	if err := json.Unmarshal(original, &doc); err != nil {
		return nil, err
	}
	var linux specs.Linux
	if raw, ok := doc["linux"]; ok {
		if err := json.Unmarshal(raw, &linux); err != nil {
			return nil, err
		}
	}
	var mounts []specs.Mount
	if raw, ok := doc["mounts"]; ok {
		if err := json.Unmarshal(raw, &mounts); err != nil {
			return nil, err
		}
	}
	var undo []func()
	changed := false
	if cfg == nil {
		if len(linux.UIDMappings) == 0 && len(linux.GIDMappings) == 0 {
			return nil, nil
		}
		store, err := hostSnapshot(req, linux)
		if err != nil || len(store) == 0 {
			return nil, err
		}
		mounts = append(store, mounts...)
		changed = true
	} else if len(linux.UIDMappings) == 0 && len(linux.GIDMappings) == 0 {
		// The container shares the worker's user namespace. Only a host
		// network sandbox needs changes: the host owns that network
		// namespace, so runc can neither join it again nor mount a new
		// sysfs for it.
		own, err := ownNetwork(linux)
		if err != nil {
			return nil, err
		}
		if own >= 0 {
			linux.Namespaces = append(linux.Namespaces[:own:own], linux.Namespaces[own+1:]...)
			if err := setRaw(doc, "linux", "namespaces", linux.Namespaces); err != nil {
				return nil, err
			}
			changed = true
		}
		if !hasNamespace(linux, specs.NetworkNamespace) {
			for i := range mounts {
				if mounts[i].Type == "sysfs" {
					mounts[i] = specs.Mount{Destination: mounts[i].Destination, Type: "bind", Source: "/sys", Options: []string{"rbind", "rro", "nosuid", "noexec", "nodev"}}
					changed = true
				}
			}
		}
	} else {
		slot, err := slotOf(linux)
		if err != nil {
			return nil, err
		}
		dir := filepath.Join(cfg.Root, fmt.Sprint(slot))
		if err := rewriteRootfs(req, cfg, dir); err != nil {
			return nil, err
		}
		for i := range mounts {
			m := &mounts[i]
			if len(m.UIDMappings) == 0 && len(m.GIDMappings) == 0 {
				continue
			}
			if !sameMapping(m.UIDMappings, linux.UIDMappings) || !sameMapping(m.GIDMappings, linux.GIDMappings) {
				return undo, fmt.Errorf("mount %s requests a mapping other than the Pod's", m.Destination)
			}
			done, keep, err := redirect(ctx, cfg, dir, m, linux.UIDMappings[0], req.Bundle, i)
			undo = append(undo, done...)
			if err != nil {
				return undo, err
			}
			if !keep {
				m.UIDMappings, m.GIDMappings = nil, nil
			}
			changed = true
		}
	}
	if !changed {
		return undo, nil
	}
	if doc["mounts"], err = json.Marshal(mounts); err != nil {
		return undo, err
	}
	updated, err := json.Marshal(doc)
	if err != nil {
		return undo, err
	}
	if err := replace(path, updated); err != nil {
		return undo, err
	}
	// The bundle keeps its original specification after creation.
	undo = append(undo, func() {
		if err := replace(path, original); err != nil {
			log.G(ctx).WithError(err).Warn("idr: cannot restore the bundle specification")
		}
	})
	return undo, nil
}

// The Nix snapshotter gives the upper layer to the Pod's root, but omits
// the mapping options for the lower layers. containerd's mount code returns
// after making a bind read-only, before applying its ID map. Let runc bind
// the packages with the Pod's IDs, before the Pod's own volume mounts.
func hostSnapshot(req *task.CreateTaskRequest, linux specs.Linux) ([]specs.Mount, error) {
	if len(req.Rootfs) == 0 {
		return nil, nil
	}
	root := req.Rootfs[0]
	if root.Type == "overlay" {
		ids := userns.IDMap{UidMap: linux.UIDMappings, GidMap: linux.GIDMappings}
		uid, gid := ids.Marshal()
		root.Options = append(root.Options, "uidmap="+uid, "gidmap="+gid)
	}
	var store []specs.Mount
	for _, m := range req.Rootfs[1:] {
		if m.Type != "bind" || m.Source != m.Target || filepath.Dir(m.Source) != "/nix/store" {
			return nil, fmt.Errorf("unexpected Nix snapshot mount %q at %q", m.Source, m.Target)
		}
		store = append(store, specs.Mount{
			Type: m.Type, Source: m.Source, Destination: m.Target, Options: m.Options,
			UIDMappings: linux.UIDMappings, GIDMappings: linux.GIDMappings,
		})
	}
	req.Rootfs = req.Rootfs[:1]
	return store, nil
}

func replace(path string, data []byte) error {
	tmp := path + ".idr"
	if err := os.WriteFile(tmp, data, 0o600); err != nil {
		return err
	}
	return os.Rename(tmp, path)
}

// The index of a network namespace entry that names this process's own
// network namespace, or -1.
func ownNetwork(l specs.Linux) (int, error) {
	var self unix.Stat_t
	if err := unix.Stat("/proc/self/ns/net", &self); err != nil {
		return -1, err
	}
	for i, ns := range l.Namespaces {
		if ns.Type != specs.NetworkNamespace || ns.Path == "" {
			continue
		}
		var st unix.Stat_t
		if err := unix.Stat(ns.Path, &st); err != nil {
			return -1, err
		}
		if st.Dev == self.Dev && st.Ino == self.Ino {
			return i, nil
		}
	}
	return -1, nil
}

// Replaces one field of an object in the specification and keeps the
// object's other fields as they are.
func setRaw(doc map[string]json.RawMessage, object, field string, value any) error {
	fields := map[string]json.RawMessage{}
	if raw, ok := doc[object]; ok {
		if err := json.Unmarshal(raw, &fields); err != nil {
			return err
		}
	}
	encoded, err := json.Marshal(value)
	if err != nil {
		return err
	}
	fields[field] = encoded
	doc[object], err = json.Marshal(fields)
	return err
}

func hasNamespace(l specs.Linux, kind specs.LinuxNamespaceType) bool {
	for _, ns := range l.Namespaces {
		if ns.Type == kind {
			return true
		}
	}
	return false
}

func slotOf(l specs.Linux) (int, error) {
	if len(l.UIDMappings) != 1 || len(l.GIDMappings) != 1 || l.UIDMappings[0] != l.GIDMappings[0] {
		return 0, errors.New("expected one identical UID and GID mapping for the Pod")
	}
	m := l.UIDMappings[0]
	if m.ContainerID != 0 || m.Size != slotSize || m.HostID < firstSlot || m.HostID%slotSize != 0 {
		return 0, fmt.Errorf("unexpected Pod mapping %d:%d:%d", m.ContainerID, m.HostID, m.Size)
	}
	return int((m.HostID - firstSlot) / slotSize), nil
}

func sameMapping(a, b []specs.LinuxIDMapping) bool {
	if len(a) != len(b) {
		return false
	}
	for i := range a {
		if a[i] != b[i] {
			return false
		}
	}
	return true
}

// The view whose path holds a worker path, the longest one.
func viewFor(cfg *config, p string) *view {
	var best *view
	for i := range cfg.Views {
		v := &cfg.Views[i]
		if p == v.Path || strings.HasPrefix(p, v.Path+"/") {
			if best == nil || len(v.Path) > len(best.Path) {
				best = v
			}
		}
	}
	return best
}

func inView(cfg *config, dir, p string) (string, *view, bool) {
	v := viewFor(cfg, p)
	if v == nil {
		return "", nil, false
	}
	return filepath.Join(dir, v.Name, strings.TrimPrefix(p, v.Path)), v, true
}

// Snapshot layers and Nix store paths come through the slot's views. The
// runtime then mounts the root file system without its own ID mapping.
func rewriteRootfs(req *task.CreateTaskRequest, cfg *config, dir string) error {
	for _, root := range req.Rootfs {
		var opts []string
		for _, o := range root.Options {
			if strings.HasPrefix(o, "uidmap=") || strings.HasPrefix(o, "gidmap=") {
				continue
			}
			if layers, ok := strings.CutPrefix(o, "lowerdir="); ok {
				parts := strings.Split(layers, ":")
				for j, layer := range parts {
					mapped, _, ok := inView(cfg, dir, filepath.Clean(layer))
					if !ok || filepath.Clean(layer) != layer {
						return fmt.Errorf("image layer %s is outside the slot views", layer)
					}
					if err := sameFile(layer, mapped); err != nil {
						return err
					}
					parts[j] = mapped
				}
				o = "lowerdir=" + strings.Join(parts, ":")
			}
			opts = append(opts, o)
		}
		root.Options = opts
		if root.Type == "bind" {
			mapped, _, ok := inView(cfg, dir, root.Source)
			if !ok {
				return fmt.Errorf("root file system %s is outside the slot views", root.Source)
			}
			if err := sameFile(root.Source, mapped); err != nil {
				return err
			}
			root.Source = mapped
		}
	}
	return nil
}

func sameFile(a, b string) error {
	x, err := os.Stat(a)
	if err != nil {
		return err
	}
	y, err := os.Stat(b)
	if err != nil {
		return fmt.Errorf("slot view: %w", err)
	}
	if !os.SameFile(x, y) {
		return fmt.Errorf("%s and its slot view %s differ", a, b)
	}
	return nil
}

// Decides how a mount that needs the Pod's mapping gets it. Returns
// whether runc should still apply the mapping itself.
func redirect(ctx context.Context, cfg *config, dir string, m *specs.Mount, pod specs.LinuxIDMapping, bundle string, index int) ([]func(), bool, error) {
	if !filepath.IsAbs(m.Source) || filepath.Clean(m.Source) != m.Source {
		return nil, false, fmt.Errorf("mount source %q is not canonical", m.Source)
	}
	deadline := time.Now().Add(placeholderWait)
	for {
		info, err := statmount(m.Source)
		if err != nil {
			return nil, false, fmt.Errorf("%s: %w", m.Source, err)
		}
		switch {
		case info.propagation&unix.MS_UNBINDABLE != 0 && time.Now().Before(deadline):
			// A placeholder that storage replaces once it maps the volume.
			time.Sleep(200 * time.Millisecond)
			continue
		case info.attr&unix.MOUNT_ATTR_IDMAP != 0:
			want := fmt.Sprintf("0 %d %d", pod.HostID, pod.Size)
			if len(info.uidmap) != 1 || len(info.gidmap) != 1 || info.uidmap[0] != want || info.gidmap[0] != want {
				return nil, false, fmt.Errorf("%s is mapped for another range: %v", m.Source, info.uidmap)
			}
			return nil, false, nil
		case info.propagation&unix.MS_UNBINDABLE != 0:
			return nil, false, fmt.Errorf("%s is still not mapped for this Pod", m.Source)
		}
		if target, v, ok := inView(cfg, dir, m.Source); ok {
			base, err := statmount(filepath.Join(dir, v.Name))
			if err != nil {
				return nil, false, err
			}
			// Secrets and other volumes in memory are file systems of their
			// own below the same path, which the view does not show.
			if info.dev == base.dev {
				return inSlotView(ctx, m, target, v, bundle, index, dir)
			}
		}
		if info.fsType == "tmpfs" || info.fsType == "ramfs" {
			// Mounted inside the worker: runc can map it.
			return nil, true, nil
		}
		return nil, false, fmt.Errorf("cannot map %s (%s) for the Pod: a Pod with a host path needs its account in idr.kubernetes-bootstrap.isolation.hostUsers", m.Source, info.fsType)
	}
}

// A source on the file system behind a view. A file or directory that
// kubelet bound for a subPath is opened beneath the view and pinned, so a
// later change of the path cannot redirect the mount.
func inSlotView(ctx context.Context, m *specs.Mount, target string, v *view, bundle string, index int, dir string) ([]func(), bool, error) {
	src, err := os.Stat(m.Source)
	if err != nil {
		return nil, false, err
	}
	if !strings.Contains(m.Source, "/volume-subpaths/") {
		if err := sameFile(m.Source, target); err != nil {
			return nil, false, err
		}
		m.Source = target
		return nil, false, nil
	}
	info, err := statmount(m.Source)
	if err != nil {
		return nil, false, err
	}
	base, err := statmount(filepath.Join(dir, v.Name))
	if err != nil {
		return nil, false, err
	}
	rel, ok := strings.CutPrefix(info.root, base.root+"/")
	if !ok || info.dev != base.dev {
		return nil, false, fmt.Errorf("subPath %s is outside its volume", m.Source)
	}
	root, err := unix.Open(filepath.Join(dir, v.Name), unix.O_PATH|unix.O_DIRECTORY|unix.O_CLOEXEC, 0)
	if err != nil {
		return nil, false, err
	}
	defer unix.Close(root)
	fd, err := unix.Openat2(root, rel, &unix.OpenHow{Flags: unix.O_PATH | unix.O_CLOEXEC, Resolve: unix.RESOLVE_BENEATH | unix.RESOLVE_NO_SYMLINKS | unix.RESOLVE_NO_XDEV})
	if err != nil {
		return nil, false, err
	}
	defer unix.Close(fd)
	opened := fmt.Sprintf("/proc/self/fd/%d", fd)
	pinned, err := os.Stat(opened)
	if err != nil {
		return nil, false, err
	}
	if !os.SameFile(src, pinned) {
		return nil, false, fmt.Errorf("subPath %s changed", m.Source)
	}
	pin := filepath.Join(bundle, fmt.Sprintf("idr-subpath-%d", index))
	if pinned.IsDir() {
		err = os.Mkdir(pin, 0o700)
	} else {
		err = os.WriteFile(pin, nil, 0o600)
	}
	if err != nil {
		return nil, false, err
	}
	if err := unix.Mount(opened, pin, "", unix.MS_BIND, ""); err != nil {
		os.Remove(pin)
		return nil, false, err
	}
	m.Source = pin
	return []func(){func() {
		if err := unix.Unmount(pin, unix.MNT_DETACH); err != nil {
			log.G(ctx).WithError(err).Warn("idr: cannot release a subPath pin")
		}
		os.Remove(pin)
	}}, false, nil
}

type mountInfo struct {
	attr, propagation uint64
	dev               uint64
	fsType, root      string
	uidmap, gidmap    []string
}

const (
	statxMntIDUnique = 0x4000
	sysStatmount     = 457
	statmountSBBasic = 0x1
	statmountBasic   = 0x2
	statmountRoot    = 0x8
	statmountFSType  = 0x20
	statmountUIDMap  = 0x2000
	statmountGIDMap  = 0x4000
)

// statmount(2) for the mount that holds a path. The ID maps are reported
// as seen from this process's user namespace.
func statmount(path string) (*mountInfo, error) {
	var stx unix.Statx_t
	if err := unix.Statx(unix.AT_FDCWD, path, unix.AT_SYMLINK_NOFOLLOW, statxMntIDUnique, &stx); err != nil {
		return nil, err
	}
	if stx.Mask&statxMntIDUnique == 0 {
		return nil, errors.New("kernel lacks unique mount IDs")
	}
	req := struct {
		size  uint32
		fd    uint32
		mntID uint64
		param uint64
		nsID  uint64
	}{size: 32, mntID: stx.Mnt_id, param: statmountSBBasic | statmountBasic | statmountRoot | statmountFSType | statmountUIDMap | statmountGIDMap}
	buf := make([]byte, 64*1024)
	_, _, errno := unix.Syscall6(sysStatmount, uintptr(unsafe.Pointer(&req)), uintptr(unsafe.Pointer(&buf[0])), uintptr(len(buf)), 0, 0, 0)
	if errno != 0 {
		return nil, errno
	}
	u32 := func(off int) uint32 { return *(*uint32)(unsafe.Pointer(&buf[off])) }
	u64 := func(off int) uint64 { return *(*uint64)(unsafe.Pointer(&buf[off])) }
	mask := u64(8)
	// Linux reports ID maps only for mounts that have one.
	if u64(64)&unix.MOUNT_ATTR_IDMAP != 0 && (mask&statmountUIDMap == 0 || mask&statmountGIDMap == 0) {
		return nil, errors.New("kernel lacks statmount ID maps")
	}
	str := func(off uint32) string {
		start := 512 + int(off)
		end := start
		for end < len(buf) && buf[end] != 0 {
			end++
		}
		return string(buf[start:end])
	}
	list := func(num, off uint32) []string {
		out := make([]string, 0, num)
		pos := off
		for i := uint32(0); i < num; i++ {
			s := str(pos)
			out = append(out, s)
			pos += uint32(len(s)) + 1
		}
		return out
	}
	return &mountInfo{
		attr:        u64(64),
		propagation: u64(72),
		dev:         uint64(u32(16))<<32 | uint64(u32(20)),
		fsType:      str(u32(36)),
		root:        str(u32(104)),
		uidmap:      list(u32(152), u32(156)),
		gidmap:      list(u32(160), u32(164)),
	}, nil
}
