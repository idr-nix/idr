// Use the server's own protocol definitions to validate the declarations and
// materialize the same protobuf defaults its JSON API returns on every read.
package main

import (
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"slices"
	"strings"

	"github.com/livekit/protocol/livekit"
	"google.golang.org/protobuf/encoding/protojson"
	"google.golang.org/protobuf/proto"
)

func prepare(kind string, raw []byte) (json.RawMessage, error) {
	var value proto.Message
	switch kind {
	case "inboundTrunks":
		value = new(livekit.SIPInboundTrunkInfo)
	case "outboundTrunks":
		value = new(livekit.SIPOutboundTrunkInfo)
	case "dispatchRules":
		value = new(livekit.SIPDispatchRuleInfo)
	default:
		return nil, errors.New("unknown kind")
	}
	if err := protojson.Unmarshal(raw, value); err != nil {
		return nil, err
	}
	switch v := value.(type) {
	case *livekit.SIPInboundTrunkInfo:
		if err := (&livekit.CreateSIPInboundTrunkRequest{Trunk: v}).ValidateAddresses(); err != nil {
			return nil, err
		}
		// The server normalizes and deduplicates these on create and update.
		numbers := make([]string, 0, len(v.Numbers))
		for _, n := range v.Numbers {
			lower := strings.ToLower(n)
			if strings.Contains(n, "@") || strings.HasPrefix(lower, "sip:") || strings.HasPrefix(lower, "sips:") || strings.HasPrefix(lower, "tel:") {
				return nil, errors.New("inbound numbers must be numbers or usernames, not URIs")
			}
			n = livekit.NormalizeNumber(n)
			if !slices.Contains(numbers, n) {
				numbers = append(numbers, n)
			}
		}
		v.Numbers = numbers
	case *livekit.SIPOutboundTrunkInfo:
		if err := v.Validate(); err != nil {
			return nil, err
		}
	case *livekit.SIPDispatchRuleInfo:
		v.Upgrade()
		if err := v.Validate(); err != nil {
			return nil, err
		}
	}
	return protojson.MarshalOptions{UseProtoNames: true, EmitUnpopulated: true}.Marshal(value)
}

func run() error {
	input, err := os.Open(os.Args[1])
	if err != nil {
		return err
	}
	defer input.Close()
	var data map[string]map[string]json.RawMessage
	if err := json.NewDecoder(input).Decode(&data); err != nil {
		return errors.New("invalid LiveKit SIP declaration")
	}
	for kind, group := range data {
		for name, raw := range group {
			value, err := prepare(kind, raw)
			if err != nil {
				// A runtime parser error can contain a secret.
				if len(os.Args) == 2 {
					return fmt.Errorf("%s.%s: %w", kind, name, err)
				}
				return fmt.Errorf("invalid LiveKit SIP settings for %s.%s", kind, name)
			}
			group[name] = value
		}
	}
	if len(os.Args) == 2 {
		return nil
	}
	output, err := os.OpenFile(os.Args[2], os.O_CREATE|os.O_TRUNC|os.O_WRONLY, 0600)
	if err != nil {
		return err
	}
	defer output.Close()
	return json.NewEncoder(output).Encode(data)
}

func main() {
	if err := run(); err != nil {
		fmt.Fprintln(os.Stderr, err)
		os.Exit(1)
	}
}
