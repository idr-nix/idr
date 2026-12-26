package main

import (
	"bytes"

	"github.com/livekit/ingress/pkg/config"
	"gopkg.in/yaml.v3"
)

func validate(body []byte) error {
	var settings config.Config
	decoder := yaml.NewDecoder(bytes.NewReader(body))
	decoder.KnownFields(true)
	if err := decoder.Decode(&settings); err != nil {
		return err
	}
	conf, err := config.NewConfig(string(body))
	if err != nil {
		return err
	}
	// Address discovery belongs to startup in the service's namespace.
	conf.RTCConfig.UseExternalIP = false
	if conf.RTCConfig.NodeIP.IsEmpty() {
		conf.RTCConfig.NodeIP.V6 = "fd00::1"
	}
	return conf.InitDefaults()
}
