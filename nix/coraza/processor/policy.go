package main

import (
	"bufio"
	"bytes"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"io/fs"
	"log/slog"
	"maps"
	"net/netip"
	"os"
	"path"
	"reflect"
	"regexp"
	"runtime"
	"slices"
	"strings"
	"sync"
	"testing/fstest"

	corazaconf "github.com/corazawaf/coraza-coreruleset/coraza/v3"
	crs "github.com/corazawaf/coraza-coreruleset/crs/v4"
	"github.com/corazawaf/coraza/v3"
	"github.com/corazawaf/coraza/v3/types"
)

const bodyLimit = 1 << 20

type policy struct {
	Mode                    string   `json:"mode"`
	CRS                     bool     `json:"crs"`
	BeforeCRS               []string `json:"beforeCRS"`
	AfterCRS                []string `json:"afterCRS"`
	RequestBody             bool     `json:"requestBody"`
	ResponseBody            bool     `json:"responseBody"`
	RequestBodyLimit        int      `json:"requestBodyLimit,omitempty"`
	ResponseBodyLimit       int      `json:"responseBodyLimit,omitempty"`
	RequestBodyLimitAction  string   `json:"requestBodyLimitAction,omitempty"`
	ResponseBodyLimitAction string   `json:"responseBodyLimitAction,omitempty"`
	// The policy's files by name, each a path in the Nix store.
	Files map[string]string `json:"files,omitempty"`
}

// The most of a body that the policy inspects.
func (p policy) limit(response bool) int {
	limit := p.RequestBodyLimit
	if response {
		limit = p.ResponseBodyLimit
	}
	if limit == 0 {
		return bodyLimit
	}
	return limit
}

// Whether a body above the limit is refused, rather than inspected in part.
func (p policy) rejects(response bool) bool {
	action := p.RequestBodyLimitAction
	if response {
		action = p.ResponseBodyLimitAction
	}
	if action == "" {
		return p.Mode == "block"
	}
	return action == "Reject"
}

type manifest struct {
	Policies     map[string]policy            `json:"policies"`
	CallerGroups map[string]map[string]string `json:"callerGroups"`
}

type compiledPolicy struct {
	settings policy
	waf      coraza.WAF
	// Coraza installs an error callback per WAF. Its transaction ID identifies
	// the gateway and direction of the stream on which a rule matched.
	loggers *sync.Map
}

type caller struct {
	prefix netip.Prefix
	policy string
}

// A stream retains its selected policy instances for its entire lifetime.
type catalog struct {
	policies map[string]policy
	groups   map[string][]caller
	hot      map[string]*compiledPolicy
	active   map[string]*compiledPolicy
	// A gateway can still be serving any one of the retained generations
	// when later deployments fail after staging their policies.
	largestManifest int
}

func emptyCatalog() *catalog {
	return &catalog{policies: map[string]policy{}, groups: map[string][]caller{}}
}

// The public settings control the proxy's processing modes as well as the WAF.
// Conflicting custom directives would otherwise make their behavior diverge.
var managedSetting = regexp.MustCompile(`(?i)^sec(ruleengine$|audit|debuglog|requestbody(access|limit|inmemorylimit)|responsebody(access|limit)|remoterules)`)
var managedControl = regexp.MustCompile(`(?i)^(ruleengine|auditengine|auditlogparts|debugloglevel|(request|response)body(access|limit))$`)

// SecRule takes a target, a double-quoted operator and an optional
// double-quoted action list. An escaped quote belongs to the operator.
var ruleActions = regexp.MustCompile(`(?s)^ *[^ ]+ +"(?:[^"\\]|\\.)*" *"(.*)" *$`)

func unquote(s string) string {
	if len(s) >= 2 && (s[0] == '"' || s[0] == '\'') && s[0] == s[len(s)-1] {
		return s[1 : len(s)-1]
	}
	return s
}

func actionList(directive, options string) string {
	switch directive {
	case "secrule":
		if match := ruleActions.FindStringSubmatch(options); match != nil {
			return match[1]
		}
	case "secaction":
		return unquote(options)
	case "secdefaultaction":
		return options
	case "secruleupdateactionbyid":
		// Coraza 3.8 reads the action list from the final field.
		if fields := strings.Fields(options); len(fields) >= 2 {
			return strings.Trim(fields[len(fields)-1], `"`)
		}
	}
	return ""
}

func changesManagedSetting(actions string) bool {
	changes := func(action string) bool {
		key, argument, ok := strings.Cut(action, ":")
		if !ok || !strings.EqualFold(strings.TrimSpace(key), "ctl") {
			return false
		}
		setting, _, ok := strings.Cut(unquote(strings.TrimSpace(argument)), "=")
		return ok && managedControl.MatchString(strings.TrimSpace(setting))
	}
	// Coraza separates actions at unescaped commas outside single-quoted
	// arguments. An immediately preceding backslash escapes a comma or quote.
	start, quoted := 0, false
	for i := 1; i < len(actions); i++ {
		if actions[i-1] == '\\' {
			continue
		}
		switch actions[i] {
		case '\'':
			quoted = !quoted
		case ',':
			if !quoted {
				if changes(actions[start:i]) {
					return true
				}
				start = i + 1
			}
		}
	}
	return changes(actions[start:])
}

func customDirectives(fragments []string) (string, error) {
	lines := strings.Split(strings.Join(fragments, "\n"), "\n")
	var logical strings.Builder
	start, backticks := 0, false
	for i, physical := range lines {
		// Coraza's SecLang scanner uses this bound. Report an oversized line
		// explicitly so validation never silently stops before the last rule.
		if len(physical) >= bufio.MaxScanTokenSize {
			return "", errors.New("SecLang line exceeds parser limit")
		}
		line := strings.TrimSpace(physical)
		if line == "" || strings.HasPrefix(line, "#") {
			continue
		}
		if logical.Len() == 0 {
			start = i
		}
		// Coraza treats a backtick-delimited dataset as one directive.
		if !backticks && strings.HasSuffix(line, "`") {
			backticks = true
		} else if backticks && strings.HasPrefix(line, "`") {
			backticks = false
		}
		if backticks {
			logical.WriteString(line)
			logical.WriteByte('\n')
			continue
		}
		if part, continued := strings.CutSuffix(line, "\\"); continued {
			logical.WriteString(part)
			continue
		}
		logical.WriteString(line)
		line = logical.String()
		logical.Reset()
		name, options, _ := strings.Cut(line, " ")
		if managedSetting.MatchString(name) {
			return "", fmt.Errorf("directive %s conflicts with the processor policy", name)
		}
		// The directive reader strips outer double quotes before dispatch.
		if len(options) >= 3 && options[0] == '"' && options[len(options)-1] == '"' {
			options = strings.Trim(options, `"`)
		}
		directive := strings.ToLower(name)
		if changesManagedSetting(actionList(directive, options)) {
			return "", errors.New("ctl action changes a processor-managed setting")
		}
		// A rule file is read here as well, which its name tells from data.
		// Coraza matches a pattern from the root, where no policy's files are.
		if target := unquote(strings.TrimSpace(options)); directive == "include" && !strings.HasPrefix(target, "@") {
			if !strings.HasSuffix(target, ".conf") {
				return "", errors.New("Include takes rule files, which are named *.conf")
			}
			if strings.ContainsAny(target, "*?[") {
				return "", errors.New("Include names one of the policy's files, not a pattern")
			}
		}
		if directive == "secresponsebodymimetype" {
			// HTTP media types are case-insensitive. Preserve parameters and
			// keep the original line numbers for subsequent compilation errors.
			tokens := strings.Split(options, " ")
			for index, token := range tokens {
				mediaType, _, _ := strings.Cut(token, ";")
				if strings.Contains(mediaType, "/") && !strings.Contains(mediaType, "=") {
					tokens[index] = strings.ToLower(mediaType) + token[len(mediaType):]
				}
			}
			for j := start; j < i; j++ {
				if !strings.HasPrefix(strings.TrimSpace(lines[j]), "#") {
					lines[j] = ""
				}
			}
			lines[i] = name + " " + strings.Join(tokens, " ")
		}
	}
	if logical.Len() != 0 {
		return "", errors.New("unfinished SecLang continuation")
	}
	return strings.Join(lines, "\n"), nil
}

// The policy's files, with the rule set's own under its @ aliases, which its
// rules also use for their data.
type ruleFS struct{ files fstest.MapFS }

func bundled(name string) bool {
	return strings.HasPrefix(name, "@") || strings.Contains(name, "/@")
}

func (r ruleFS) Open(name string) (fs.File, error) {
	if bundled(name) {
		return crs.FS.Open(name)
	}
	return r.files.Open(name)
}

func (r ruleFS) Glob(pattern string) ([]string, error) {
	if bundled(pattern) {
		return fs.Glob(crs.FS, pattern)
	}
	return fs.Glob(r.files, pattern)
}

func compile(p policy) (*compiledPolicy, error) {
	var mode string
	switch p.Mode {
	case "detect":
		mode = "DetectionOnly"
	case "block":
		mode = "On"
	default:
		return nil, fmt.Errorf("invalid Coraza mode %q", p.Mode)
	}
	before, err := customDirectives(p.BeforeCRS)
	if err != nil {
		return nil, err
	}
	after, err := customDirectives(p.AfterCRS)
	if err != nil {
		return nil, err
	}
	base, err := fs.ReadFile(corazaconf.FS, "@coraza.conf-recommended")
	if err != nil {
		return nil, err
	}
	loggers := new(sync.Map)
	matches := func(match types.MatchedRule) {
		if logger, ok := loggers.Load(match.TransactionID()); ok {
			logger.(*slog.Logger).Info("Coraza rule matched", "rule_id", match.Rule().ID(), "phase", int(match.Rule().Phase()))
		}
	}
	config := coraza.NewWAFConfig().WithErrorCallback(matches).
		WithDirectives(string(base)).
		WithDirectives("SecResponseBodyMimeType text/plain text/html text/xml application/json application/problem+json application/xml text/event-stream")
	withAfter := func(config coraza.WAFConfig) coraza.WAFConfig { return config.WithDirectives(after) }
	if len(p.Files) == 0 {
		config = config.WithRootFS(crs.FS).WithDirectives(before)
	} else {
		// Coraza keeps what an operator read from a file by the file's path:
		// revisions with a file of one name get directories of their own. The
		// custom directives are files there, which their Includes start from.
		content, err := json.Marshal(p.Files)
		if err != nil {
			return nil, err
		}
		directory := "policy-" + digest(content)
		files := make(fstest.MapFS, len(p.Files)+2)
		for name, source := range p.Files {
			if !fs.ValidPath(name) || name == "." || bundled(name) || strings.HasPrefix(name, ".idr-") {
				return nil, fmt.Errorf("invalid policy file name %q", name)
			}
			data, err := os.ReadFile(source)
			if err != nil {
				return nil, fmt.Errorf("policy file %q: %w", name, err)
			}
			if strings.HasSuffix(name, ".conf") {
				rules, err := customDirectives([]string{string(data)})
				if err != nil {
					return nil, fmt.Errorf("policy file %q: %w", name, err)
				}
				data = []byte(rules)
			}
			files[path.Join(directory, name)] = &fstest.MapFile{Data: data}
		}
		beforePath, afterPath := path.Join(directory, ".idr-before"), path.Join(directory, ".idr-after")
		files[beforePath] = &fstest.MapFile{Data: []byte(before)}
		files[afterPath] = &fstest.MapFile{Data: []byte(after)}
		config = config.WithRootFS(ruleFS{files}).WithDirectivesFromFile(beforePath)
		withAfter = func(config coraza.WAFConfig) coraza.WAFConfig { return config.WithDirectivesFromFile(afterPath) }
	}
	if p.CRS {
		config = config.WithDirectives("Include @crs-setup.conf.example\nInclude @owasp_crs/*.conf")
	}
	onOff := func(on bool) string {
		if on {
			return "On"
		}
		return "Off"
	}
	fixed := fmt.Sprintf(
		"SecRuleEngine %s\nSecAuditEngine Off\nSecRequestBodyAccess %s\nSecResponseBodyAccess %s\nSecRequestBodyLimitAction Reject\nSecResponseBodyLimitAction Reject",
		mode, onOff(p.RequestBody), onOff(p.ResponseBody),
	)
	// The connector checks length > limit. Coraza v3.8.1's write methods
	// interrupt on >= their own ceiling, so leave room for the last valid byte.
	// A request body above 1 MiB goes to the processor's temporary directory.
	// Coraza refuses a memory limit above the body's.
	config = withAfter(config).WithDirectives(fixed).
		WithRequestBodyLimit(p.limit(false) + 1).WithRequestBodyInMemoryLimit(min(bodyLimit, p.limit(false)) + 1).WithResponseBodyLimit(p.limit(true) + 1)
	waf, err := coraza.NewWAF(config)
	if err != nil {
		return nil, err
	}
	policy := &compiledPolicy{settings: p, waf: waf, loggers: loggers}
	// Coraza's process-wide cache keeps patterns and word lists until each WAF
	// that uses them is closed. A stream can outlive its policy's revision.
	runtime.AddCleanup(policy, func(waf coraza.WAF) { _ = waf.(io.Closer).Close() }, waf)
	return policy, nil
}

func decodeManifest(data []byte) (manifest, error) {
	var m manifest
	decoder := json.NewDecoder(bytes.NewReader(data))
	decoder.DisallowUnknownFields()
	if err := decoder.Decode(&m); err != nil {
		return m, err
	}
	if err := decoder.Decode(new(any)); err != io.EOF {
		return m, errors.New("trailing data after manifest")
	}
	if m.Policies == nil {
		return m, errors.New("policies must be an object")
	}
	return m, nil
}

// Extend a snapshot without modifying an existing policy or caller group.
// This also makes loading the same manifest after a retry idempotent.
func (c *catalog) add(m manifest) (*catalog, error) {
	next := &catalog{
		policies:        maps.Clone(c.policies),
		groups:          maps.Clone(c.groups),
		largestManifest: max(c.largestManifest, len(m.Policies)),
	}
	for _, id := range slices.Sorted(maps.Keys(m.Policies)) {
		settings := m.Policies[id]
		if id == "" {
			return nil, errors.New("empty policy ID")
		}
		if old, ok := c.policies[id]; ok {
			if !reflect.DeepEqual(old, settings) {
				return nil, fmt.Errorf("changed definition of policy %q", id)
			}
			continue
		}
		next.policies[id] = settings
	}
	for id, members := range m.CallerGroups {
		if id == "" || len(members) == 0 {
			return nil, errors.New("caller group requires an ID and members")
		}
		var group []caller
		for _, key := range slices.Sorted(maps.Keys(members)) {
			prefix, err := netip.ParsePrefix(key)
			if err != nil || prefix != prefix.Masked() {
				return nil, fmt.Errorf("invalid caller prefix %q", key)
			}
			policyID := members[key]
			if _, ok := m.Policies[policyID]; !ok {
				return nil, fmt.Errorf("caller group %q refers to missing policy %q", id, policyID)
			}
			for _, member := range group {
				if prefix.Overlaps(member.prefix) {
					return nil, fmt.Errorf("overlapping caller prefixes %s and %s", prefix, member.prefix)
				}
			}
			group = append(group, caller{prefix, policyID})
		}
		if old, ok := c.groups[id]; ok && !slices.Equal(old, group) {
			return nil, fmt.Errorf("changed definition of caller group %q", id)
		}
		next.groups[id] = group
	}
	return next, nil
}

// Compile a candidate before publishing it. The previous generation also stays
// warm for traffic on draining connections and immediate rollback.
func (c *catalog) warm(m manifest, previous *catalog) error {
	c.hot = make(map[string]*compiledPolicy, len(m.Policies)+len(previous.active))
	maps.Copy(c.hot, previous.active)
	c.active = make(map[string]*compiledPolicy, len(m.Policies))
	for _, id := range slices.Sorted(maps.Keys(m.Policies)) {
		p := previous.hot[id]
		if p == nil {
			var err error
			p, err = compile(m.Policies[id])
			if err != nil {
				return fmt.Errorf("policy %q: %w", id, err)
			}
		}
		c.active[id], c.hot[id] = p, p
	}
	return nil
}
