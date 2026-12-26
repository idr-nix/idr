package main

import (
	"bytes"

	"github.com/livekit/egress/pkg/config"
	"gopkg.in/yaml.v3"
)

func validate(body []byte) error {
	// The server's parser silently ignores unknown settings.
	var conf config.ServiceConfig
	decoder := yaml.NewDecoder(bytes.NewReader(body))
	decoder.KnownFields(true)
	if err := decoder.Decode(&conf); err != nil {
		return err
	}
	_, err := config.NewServiceConfig(string(body))
	return err
}
