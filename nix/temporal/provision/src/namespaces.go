package main

import (
	"context"
	"errors"
	"fmt"
	"maps"
	"slices"

	"go.temporal.io/api/enums/v1"
	ns "go.temporal.io/api/namespace/v1"
	op "go.temporal.io/api/operatorservice/v1"
	wf "go.temporal.io/api/workflowservice/v1"
	"go.temporal.io/server/common/primitives/timestamp"
	"go.temporal.io/server/common/searchattribute/sadefs"
	"google.golang.org/grpc/codes"
	"google.golang.org/grpc/status"
	"google.golang.org/protobuf/types/known/durationpb"
)

type namespace struct {
	create     *wf.RegisterNamespaceRequest
	attributes map[string]enums.IndexedValueType
}

func loadNamespaces(file string) (map[string]namespace, error) {
	var declarations map[string]struct {
		Retention, Description, OwnerEmail string
		Data, SearchAttributes             map[string]string
	}
	if err := readJSON(file, &declarations); err != nil {
		return nil, err
	}
	result := make(map[string]namespace, len(declarations))
	for name, cfg := range declarations {
		if name == "" {
			return nil, errors.New("empty namespace name")
		}
		request := &wf.RegisterNamespaceRequest{
			Namespace: name, Description: cfg.Description, OwnerEmail: cfg.OwnerEmail, Data: cfg.Data,
		}
		if cfg.Retention != "" {
			d, err := timestamp.ParseDuration(cfg.Retention)
			ttl := durationpb.New(d)
			if err != nil || d <= 0 || timestamp.ValidateAndCapProtoDuration(ttl) != nil || ttl.AsDuration() != d {
				return nil, fmt.Errorf("%s: invalid Temporal retention %q", name, cfg.Retention)
			}
			request.WorkflowExecutionRetentionPeriod = ttl
		}
		attributes := make(map[string]enums.IndexedValueType)
		for key, kind := range cfg.SearchAttributes {
			if key == "" || sadefs.IsReserved(key) {
				return nil, fmt.Errorf("%s: invalid or reserved search attribute %q", name, key)
			}
			t, err := enums.IndexedValueTypeFromString(kind)
			if err != nil {
				return nil, err
			}
			attributes[key] = t
		}
		result[name] = namespace{request, attributes}
	}
	return result, nil
}

func (c *controller) reconcile(ctx context.Context) error {
	// The namespace list includes the configuration and SQL search aliases.
	// Finish reading it before considering a missing namespace for creation.
	current := make(map[string]*wf.DescribeNamespaceResponse)
	list := &wf.ListNamespacesRequest{PageSize: 100, NamespaceFilter: &ns.NamespaceFilter{IncludeDeleted: true}}
	for {
		page, err := c.workflows.ListNamespaces(ctx, list)
		if err != nil {
			return err
		}
		for _, entry := range page.Namespaces {
			name := entry.GetNamespaceInfo().GetName()
			if name == "" || entry.Config == nil {
				return errors.New("incomplete Temporal namespace inventory")
			}
			if _, managed := c.namespaces[name]; managed {
				current[name] = entry
			}
		}
		list.NextPageToken = page.NextPageToken
		if len(list.NextPageToken) == 0 || len(current) == len(c.namespaces) {
			break
		}
	}
	var failures []error
	for _, name := range slices.Sorted(maps.Keys(c.namespaces)) {
		if err := c.apply(ctx, c.namespaces[name], current[name]); err != nil {
			failures = append(failures, fmt.Errorf("%s: %w", name, err))
			switch status.Code(err) {
			case codes.Aborted, codes.Unavailable, codes.DeadlineExceeded, codes.ResourceExhausted:
				return errors.Join(failures...)
			}
		}
	}
	return errors.Join(failures...)
}

func (c *controller) apply(ctx context.Context, desired namespace, current *wf.DescribeNamespaceResponse) error {
	want := desired.create
	name := want.Namespace
	retention := want.WorkflowExecutionRetentionPeriod
	if current == nil {
		if retention == nil {
			return errors.New("set retention to create this namespace")
		}
		if _, err := c.workflows.RegisterNamespace(ctx, want); err != nil {
			return err
		}
	} else {
		info := current.NamespaceInfo
		if info.State != enums.NAMESPACE_STATE_REGISTERED {
			return fmt.Errorf("namespace state is %s", info.State)
		}
		change := &ns.UpdateNamespaceInfo{Data: map[string]string{}}
		if want.Description != info.Description {
			change.Description = want.Description
		}
		if want.OwnerEmail != info.OwnerEmail {
			change.OwnerEmail = want.OwnerEmail
		}
		for key, value := range want.Data {
			if have, ok := info.Data[key]; !ok || have != value {
				change.Data[key] = value
			}
		}
		update := &wf.UpdateNamespaceRequest{Namespace: name}
		if change.Description != "" || change.OwnerEmail != "" || len(change.Data) > 0 {
			update.UpdateInfo = change
		}
		if retention != nil {
			have := current.Config.WorkflowExecutionRetentionTtl
			if have == nil || retention.AsDuration() < have.AsDuration() {
				return fmt.Errorf("refusing to replace retention %v with %s", have, retention.AsDuration())
			}
			if retention.AsDuration() > have.AsDuration() {
				update.Config = &ns.NamespaceConfig{WorkflowExecutionRetentionTtl: retention}
			}
		}
		if update.UpdateInfo != nil || update.Config != nil {
			if _, err := c.workflows.UpdateNamespace(ctx, update); err != nil {
				return err
			}
		}
	}
	missing := maps.Clone(desired.attributes)
	for field, alias := range current.GetConfig().GetCustomSearchAttributeAliases() {
		if kind, ok := missing[alias]; ok && sadefs.IsPreallocatedCSAFieldName(field, kind) {
			delete(missing, alias)
		}
	}
	if len(missing) == 0 {
		return nil
	}
	// Non-SQL visibility stores can have custom attributes without SQL aliases.
	existing, err := c.operator.ListSearchAttributes(ctx, &op.ListSearchAttributesRequest{Namespace: name})
	if err != nil {
		return err
	}
	for key, kind := range missing {
		if have, ok := existing.CustomAttributes[key]; ok {
			if have != kind {
				return fmt.Errorf("search attribute %s is %s, requested %s", key, have, kind)
			}
			delete(missing, key)
		}
	}
	if len(missing) > 0 {
		_, err = c.operator.AddSearchAttributes(ctx, &op.AddSearchAttributesRequest{Namespace: name, SearchAttributes: missing})
	}
	return err
}
