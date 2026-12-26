// LiveKit SIP has no configuration check command. Decode the same type,
// rejecting unknown fields that the bridge would silently ignore.
package main

import (
	"bytes"

	"github.com/livekit/sip/pkg/config"
	"gopkg.in/yaml.v3"
)

func validate(body []byte) error {
	var conf config.Config
	decoder := yaml.NewDecoder(bytes.NewReader(body))
	decoder.KnownFields(true)
	if err := decoder.Decode(&conf); err != nil {
		return err
	}
	return conf.Init()
}
